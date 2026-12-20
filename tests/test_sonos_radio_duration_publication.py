"""Radio never publishes unknown duration and never skips a reserved song."""
import threading
import time
from unittest.mock import Mock

from app import sonos_radio
from app.native_auth import NativeSessions
from test_sonos_duration_cache import SonosDurationFixture


class SonosRadioDurationPublicationTests(SonosDurationFixture):
    def setUp(self):
        super().setUp()
        self.library.tracks[4] = {'id': 4, 'title': 'Fourth song', 'artist': 'Artist', 'album': 'Album'}
        self.radio.queues.channel_track = lambda slug, history: history[-1] % 4 + 1 if history else 1
        self.media.warm_durations = Mock(return_value={})

    def rows(self):
        return [tuple(row) for row in self.a.db.execute(
            'SELECT ordinal,occurrence,track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal', (self.queue,))]

    def test_only_contiguous_ready_prefix_is_published_without_skipping_a_cold_song(self):
        for tid in (1, 2, 4):
            self.cache(tid, 200 + tid)
        result = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '3'})
        self.assertEqual([self.item_tid(item) for item in result['items']], [1, 2])
        self.assertTrue(all(item['track']['durationMillis'] > 0 for item in result['items']))
        self.assertFalse(result['includesEndOfQueue'])
        self.assertEqual([row[2] for row in self.rows()], [1, 2, 3, 4])
        self.assertFalse(any(item.get('deleted') for item in result['items']))

    def test_removed_current_or_future_is_a_stable_tombstone_without_a_duration(self):
        reserved = self.radio.queues.window(self.user, self.queue, upcoming=2)['items']
        for removed in (1, 2):
            with self.subTest(removed=removed):
                for tid in (1, 2, 3):
                    self.cache(tid, 200 + tid)
                self.catalog.execute('DELETE FROM arrify_audio_details WHERE track_id=?', (removed,))
                metadata = self.library.tracks.pop(removed)
                try:
                    result = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '2'})
                    self.assertEqual([item['id'] for item in result['items']], [row['occurrence'] for row in reserved])
                    self.assertEqual(result['items'][removed - 1], {'id': reserved[removed - 1]['occurrence'], 'deleted': True})
                    self.assertTrue(all(item.get('deleted') or item['track']['durationMillis'] > 0
                                        for item in result['items']))
                    self.assertEqual([row[1] for row in self.rows()], [row['occurrence'] for row in reserved])
                    self.assertFalse(result['includesEndOfQueue'])
                finally:
                    self.library.tracks[removed] = metadata

    def test_cold_current_is_retryable_and_retry_reuses_the_load_receipt_and_occurrences(self):
        pending = sonos_radio.DurationPending
        self.cache(2, 202)
        with self.assertRaises(pending):
            self.radio.context(self.user, self.queue, {'contextVersion': '', 'queueVersion': ''})
        # An older client may obtain the receipt from /version and reach
        # itemWindow before the retryable context gate has become ready.
        context = self.radio.context(self.user, self.queue)
        params = {'reason': 'load', 'isExplicit': 'true', 'itemId': '',
                  'contextVersion': context['contextVersion'], 'upcomingWindowSize': '1'}
        with self.assertRaises(pending) as caught:
            self.radio.window(self.user, self.queue, params)
        self.assertEqual(caught.exception.retry_after, 2)
        reserved = self.rows()
        receipt = dict(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (self.queue,)).fetchone())
        for _ in range(3):
            with self.assertRaises(pending):
                self.radio.window(self.user, self.queue, params)
        self.assertEqual(self.rows(), reserved)
        self.assertEqual(dict(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (self.queue,)).fetchone()), receipt)
        self.radio = sonos_radio.SonosRadio(self.service)
        self.cache(1, 201)
        result = self.radio.window(self.user, self.queue, params)
        self.assertEqual([item['id'] for item in result['items']], [row[1] for row in reserved])
        self.assertEqual(result, self.radio.window(self.user, self.queue, params))
        self.assertEqual(result['contextVersion'], context['contextVersion'])
        self.assertLessEqual(len(result['queueVersion']), 64)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_edge_with_no_ready_future_defers_then_returns_the_same_next_occurrence(self):
        self.cache(1, 201)
        params = {'upcomingWindowSize': '1'}
        with self.assertRaises(sonos_radio.DurationPending) as caught:
            self.radio.window(self.user, self.queue, params)
        self.assertEqual(caught.exception.retry_after, 5)
        reserved = self.rows()
        self.assertEqual([row[2] for row in reserved], [1, 2])
        self.media.warm_durations.assert_any_call([2], wait_seconds=0)
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, params)
        self.assertEqual(self.rows(), reserved)
        self.cache(2, 202)
        result = self.radio.window(self.user, self.queue, params)
        self.assertEqual([item['id'] for item in result['items']], [row[1] for row in reserved])
        self.assertFalse(result['includesEndOfQueue'])

    def test_explicit_initial_singleton_plays_then_background_retry_grows_the_same_prefix(self):
        self.cache(1, 201)
        context = self.radio.context(self.user, self.queue, {'contextVersion': '', 'queueVersion': ''})
        load = {'reason': 'load', 'isExplicit': 'true', 'itemId': '',
                'contextVersion': context['contextVersion'], 'upcomingWindowSize': '2'}
        first = self.radio.window(self.user, self.queue, load)
        self.assertEqual([self.item_tid(item) for item in first['items']], [1])
        self.assertFalse(first['includesEndOfQueue'])
        self.assertEqual(first, self.radio.window(self.user, self.queue, load))
        reserved = self.rows()
        background = {'reason': 'refresh', 'isExplicit': 'false', 'itemId': first['items'][0]['id'],
                      'upcomingWindowSize': '2'}
        for _ in range(3):
            with self.assertRaises(sonos_radio.DurationPending) as caught:
                self.radio.window(self.user, self.queue, background)
            self.assertEqual(caught.exception.retry_after, 5)
        self.assertEqual(self.rows(), reserved)
        self.cache(2, 202)
        grown = self.radio.window(self.user, self.queue, background)
        self.assertEqual([item['id'] for item in grown['items']], [row[1] for row in reserved[:2]])
        self.assertEqual(grown['items'][0], first['items'][0])
        self.assertFalse(grown['includesEndOfQueue'])
        self.assertNotEqual(grown['queueVersion'], first['queueVersion'])
        self.assertEqual(grown['contextVersion'], first['contextVersion'])
        self.assertEqual(self.rows(), reserved)
        replay = self.radio.window(self.user, self.queue, load)
        self.assertEqual(replay['items'], grown['items'])

    def test_current_only_request_can_succeed_and_later_prefetch_cannot_silently_stall(self):
        self.cache(1, 201)
        current = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '0'})
        self.assertEqual(len(current['items']), 1)
        self.assertFalse(current['includesEndOfQueue'])
        occurrence = current['items'][0]['id']
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, {'itemId': occurrence, 'upcomingWindowSize': '1'})
        reserved = self.rows()
        self.cache(2, 202)
        later = self.radio.window(self.user, self.queue, {'itemId': occurrence, 'upcomingWindowSize': '1'})
        self.assertEqual(later['items'][0], current['items'][0])
        self.assertEqual([item['id'] for item in later['items']], [row[1] for row in reserved])

    def test_unknown_previous_item_trims_only_the_old_side_of_the_contiguous_window(self):
        for tid in (1, 2, 3, 4):
            self.cache(tid, 200 + tid)
        first = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '3'})
        self.catalog.execute('DELETE FROM arrify_audio_details WHERE track_id=1')
        center = first['items'][2]['id']
        result = self.radio.window(self.user, self.queue,
            {'itemId': center, 'previousWindowSize': '2', 'upcomingWindowSize': '1'})
        self.assertEqual([self.item_tid(item) for item in result['items']], [2, 3, 4])
        self.assertFalse(result['includesBeginningOfQueue'])
        self.assertEqual([row[1] for row in self.rows()], [item['id'] for item in first['items']])

    def test_ready_prefix_growth_changes_version_without_allocating_or_resetting(self):
        self.cache(1, 201); self.cache(2, 202); self.cache(4, 204)
        params = {'upcomingWindowSize': '3'}
        first = self.radio.window(self.user, self.queue, params)
        reserved = self.rows()
        self.cache(3, 203)
        full = self.radio.window(self.user, self.queue, params)
        self.assertEqual([item['id'] for item in full['items']], [row[1] for row in reserved])
        self.assertEqual(full['items'][:2], first['items'])
        self.assertNotEqual(full['queueVersion'], first['queueVersion'])
        self.assertEqual(full['contextVersion'], first['contextVersion'])
        self.assertEqual(self.rows(), reserved)

    def test_family_revocation_precedes_duration_work_even_for_reserved_pending_items(self):
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, {'upcomingWindowSize': '1'})
        self.media.warm_durations.reset_mock()
        NativeSessions(self.a).revoke(self.uid, self.user['family'])
        with self.assertRaises(PermissionError):
            self.radio.window(self.user, self.queue, {'upcomingWindowSize': '1'})
        self.media.warm_durations.assert_not_called()

    def test_invalid_stale_or_unavailable_current_duration_is_never_published(self):
        self.cache(2, 202)
        params = {'upcomingWindowSize': '1'}
        for value in (None, True, 0, -1, float('nan'), float('inf'), 86401, '201'):
            with self.subTest(value=value):
                self.cache(1, value)
                with self.assertRaises(sonos_radio.DurationPending):
                    self.radio.window(self.user, self.queue, params)
        self.cache(1, 201, modified=0)
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, params)
        self.cache(1, 201)
        self.catalog.execute('UPDATE tracks SET available=0 WHERE id=1')
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, params)


class SonosRadioDurationWorkerTests(SonosDurationFixture):
    def test_slow_current_defers_within_budget_then_reuses_the_reserved_window(self):
        self.cache(2, 202)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        calls = []
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            calls.append(tid)
            entered.set(); release.wait(5)
            self.cache(tid, 200 + tid)
            return {'duration': 200 + tid}
        self.library.technical = Mock(side_effect=technical)
        params = {'upcomingWindowSize': '1'}
        started = time.monotonic()
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, params)
        self.assertLess(time.monotonic() - started, 1.3)
        self.assertTrue(entered.is_set())
        reserved = [tuple(row) for row in self.a.db.execute(
            'SELECT ordinal,occurrence,track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal', (self.queue,))]
        release.set()
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 201})
        result = self.radio.window(self.user, self.queue, params)
        self.assertEqual([item['id'] for item in result['items']], [row[1] for row in reserved])
        self.assertEqual([item['track']['durationMillis'] for item in result['items']], [201000, 202000])
        self.assertEqual(calls, [1])

    def test_partial_prefetch_then_cold_edge_retry_preserves_exact_order_and_recovers(self):
        self.library.tracks[4] = {'id': 4, 'title': 'Fourth song', 'artist': 'Artist', 'album': 'Album'}
        self.radio.queues.channel_track = lambda slug, history: history[-1] % 4 + 1 if history else 1
        for tid in (1, 2, 4):
            self.cache(tid, 200 + tid)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertEqual(tid, 3)
            entered.set(); release.wait(5)
            self.cache(tid, 203)
            return {'duration': 203}
        self.library.technical = Mock(side_effect=technical)
        initial = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '3'})
        self.assertEqual([self.item_tid(item) for item in initial['items']], [1, 2])
        self.assertTrue(entered.wait(1))
        reserved = [tuple(row) for row in self.a.db.execute(
            'SELECT ordinal,occurrence,track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal', (self.queue,))]
        params = {'itemId': initial['items'][1]['id'], 'upcomingWindowSize': '2'}
        with self.assertRaises(sonos_radio.DurationPending):
            self.radio.window(self.user, self.queue, params)
        release.set()
        self.assertEqual(self.media.warm_durations([3], wait_seconds=.75), {3: 203})
        result = self.radio.window(self.user, self.queue, params)
        self.assertEqual([item['id'] for item in result['items']], [row[1] for row in reserved[1:]])
        self.assertEqual([self.item_tid(item) for item in result['items']], [2, 3, 4])
        self.assertTrue(all('durationMillis' in item['track'] for item in result['items']))
        self.library.technical.assert_called_once_with(3)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
