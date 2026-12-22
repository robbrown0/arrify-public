"""Retryable context preparation binds duration readiness to the exact load."""
from concurrent.futures import ThreadPoolExecutor
import threading
import time
from unittest.mock import Mock, patch

from app.native_auth import NativeSessions
from app.sonos_radio import DurationPending, SonosRadio
from app.sonos_media import MAX_DURATION_TRACKS
from test_sonos_duration_cache import SonosDurationFixture


class ContextReadinessFixture(SonosDurationFixture):
    def setUp(self):
        super().setUp()
        self.picks = []
        def pick(slug, history, candidates):
            self.picks.append((slug, list(history)))
            return history[-1] % 3 + 1 if history else 1
        self.library.music.radio_pick = pick
        self.library.music.playlist_definitions.append(
            {'slug': 'sirius-thebridge', 'name': 'The Bridge', 'section': 'channels'})
        bridge = self.radio.program(self.user, {'slug': 'sirius-thebridge', 'name': 'The Bridge'})['id']
        self.bridge = self.radio.session(self.user, bridge, 'duration-cache-session')
        self.media.warm_durations = Mock(return_value={})

    def context(self, queue=None):
        return self.radio.context(self.user, queue or self.queue, {'contextVersion': '', 'queueVersion': ''})

    def latest(self, queue=None):
        return dict(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=? ORDER BY sequence DESC LIMIT 1',
                                     (queue or self.queue,)).fetchone())

    def prepared(self, queue=None):
        return dict(self.a.db.execute('''SELECT p.* FROM sonos_radio_prepared p
                                     JOIN sonos_radio_loads l ON l.queue=p.queue AND l.ticket=p.ticket
                                     WHERE p.queue=? ORDER BY l.sequence DESC LIMIT 1''',
                                     (queue or self.queue,)).fetchone())

    def items(self, queue=None):
        return [tuple(row) for row in self.a.db.execute(
            'SELECT ordinal,occurrence,track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal',
            (queue or self.queue,))]

    def active(self):
        row = self.a.db.execute('SELECT queue FROM sonos_radio_active WHERE family=? AND playback=?',
                               (self.user['family'], self.a.digest('duration-cache-session'))).fetchone()
        return row[0] if row else None

    def load(self, queue=None, context=None, *, upcoming=1):
        queue = queue or self.queue
        context = context or self.context(queue)
        return self.radio.window(self.user, queue, {'reason': 'load', 'isExplicit': 'true', 'itemId': '',
            'contextVersion': context['contextVersion'], 'upcomingWindowSize': str(upcoming)})

    def fresh_return(self):
        for tid in (1, 2, 3):
            self.cache(tid, 200 + tid)
        self.load(self.queue)
        self.load(self.bridge)
        self.catalog.execute('DELETE FROM arrify_audio_details WHERE track_id=3')


class SonosContextReadinessTests(ContextReadinessFixture):
    def test_cold_initial_context_retries_without_consuming_or_reselecting(self):
        before, picks = self.items(), list(self.picks)
        with self.assertRaises(DurationPending) as caught:
            self.context()
        self.assertEqual(caught.exception.retry_after, 5)
        prepared, receipt = self.prepared(), self.latest()
        self.assertEqual(prepared['occurrence'], before[0][1])
        self.assertIsNone(receipt['start'])
        self.assertIsNone(self.active())
        for _ in range(3):
            with self.assertRaises(DurationPending):
                self.context()
        self.radio = SonosRadio(self.service)
        with self.assertRaises(DurationPending):
            self.context()
        self.assertEqual(self.prepared(), prepared)
        self.assertEqual(self.latest(), receipt)
        self.assertEqual(self.items(), before)
        self.assertEqual(self.picks, picks)
        self.cache(1, 201); self.cache(2, 202)
        context = self.context()
        self.assertIsNone(self.latest()['start'])
        self.assertIsNone(self.active())
        result = self.load(context=context)
        self.assertEqual(result['items'][0]['id'], prepared['occurrence'])
        self.assertEqual(result['items'][0]['track']['durationMillis'], 201000)
        self.assertEqual(self.latest()['start'], prepared['occurrence'])
        self.assertEqual(self.active(), self.queue)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_fresh_return_prepares_and_warms_the_new_start_without_advancing_active(self):
        self.fresh_return()
        before, old_active, picks = self.items(), self.active(), len(self.picks)
        with self.assertRaises(DurationPending):
            self.context()
        pending, prepared = self.latest(), self.prepared()
        after = self.items()
        self.assertTrue(pending['fresh'])
        self.assertIsNone(pending['start'])
        self.assertEqual(after[:-1], before)
        self.assertEqual(after[-1][2], 3)
        self.assertEqual(after[-1][1], prepared['occurrence'])
        self.media.warm_durations.assert_called_with([3], wait_seconds=.75)
        self.assertEqual(self.active(), old_active)
        self.assertEqual(len(self.picks), picks + 1)
        self.radio = SonosRadio(self.service)
        for _ in range(3):
            with self.assertRaises(DurationPending):
                self.context()
        self.assertEqual(self.items(), after)
        self.assertEqual(self.prepared(), prepared)
        self.assertEqual(len(self.picks), picks + 1)
        self.cache(3, 203)
        context = self.context()
        self.assertEqual(self.active(), old_active)
        result = self.load(context=context, upcoming=0)
        self.assertEqual(result['items'][0]['id'], prepared['occurrence'])
        self.assertEqual(result['items'][0]['track']['durationMillis'], 203000)
        self.assertEqual(self.items(), after)
        self.assertEqual(self.active(), self.queue)
        self.assertEqual(len(self.picks), picks + 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_concurrent_context_and_load_retries_reserve_and_consume_once(self):
        self.fresh_return()
        before, picks, old_active = self.items(), len(self.picks), self.active()
        def pending(_):
            try:
                self.context()
            except DurationPending:
                return True
            return False
        with ThreadPoolExecutor(max_workers=4) as pool:
            self.assertTrue(all(pool.map(pending, range(8))))
        self.assertEqual(len(self.items()), len(before) + 1)
        self.assertEqual(len(self.picks), picks + 1)
        self.assertEqual(self.active(), old_active)
        self.cache(3, 203)
        context = self.context()
        prepared = self.prepared()
        with ThreadPoolExecutor(max_workers=4) as pool:
            result = list(pool.map(lambda _: self.load(context=context, upcoming=0), range(8)))
        self.assertTrue(all(value == result[0] for value in result))
        self.assertEqual(result[0]['items'][0]['id'], prepared['occurrence'])
        self.assertEqual(len(self.items()), len(before) + 1)
        self.assertEqual(len(self.picks), picks + 1)

    def test_direct_versioned_context_and_version_reads_never_prepare_or_gate(self):
        before, picks = self.items(), len(self.picks)
        self.radio.context(self.user, self.queue)
        self.radio.context(self.user, self.queue, {'contextVersion': 'old', 'queueVersion': 'old'})
        self.radio.versions(self.user, self.queue)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads').fetchone()[0], 0)
        self.assertEqual(self.items(), before)
        self.assertEqual(len(self.picks), picks)
        self.assertIsNone(self.active())

    def test_missing_prepared_occurrence_fails_closed_without_another_selection(self):
        self.fresh_return()
        with self.assertRaises(DurationPending):
            self.context()
        prepared, receipt, picks = self.prepared(), self.latest(), len(self.picks)
        self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND occurrence=?',
                          (self.queue, prepared['occurrence']))
        before = self.items()
        with self.assertRaises(ValueError):
            self.context()
        with self.assertRaises(ValueError):
            self.load(context={'contextVersion': self.radio.context_version(self.queue, receipt['ticket'])}, upcoming=0)
        self.assertEqual(self.items(), before)
        self.assertEqual(self.prepared(), prepared)
        self.assertEqual(len(self.picks), picks)
        self.assertIsNone(self.latest()['start'])

    def test_auth_is_rechecked_after_warming_before_context_success(self):
        def revoke(*args, **kwargs):
            self.cache(1, 201)
            NativeSessions(self.a).revoke(self.uid, self.user['family'])
            return {1: 201}
        self.media.warm_durations.side_effect = revoke
        with self.assertRaises(PermissionError):
            self.context()
        self.assertIsNone(self.active())
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=?',
                                         (self.queue,)).fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared WHERE queue=?',
                                         (self.queue,)).fetchone()[0], 0)

    def test_reserved_item_is_rechecked_after_warming(self):
        def change_item(*args, **kwargs):
            self.a.db.execute('UPDATE speaker_queue_items SET track=2 WHERE queue=? AND ordinal=0', (self.queue,))
            return {1: 201}
        self.media.warm_durations.side_effect = change_item
        with self.assertRaises(ValueError):
            self.context()
        self.assertIsNone(self.latest()['start'])
        self.assertIsNone(self.active())

    def test_closed_queue_cannot_prepare_another_occurrence_or_receipt(self):
        self.fresh_return()
        self.radio.queues.close(self.user, self.queue)
        before, receipt, picks, active = self.items(), self.latest(), len(self.picks), self.active()
        with self.assertRaises(ValueError):
            self.context()
        self.assertEqual(self.items(), before)
        self.assertEqual(self.latest(), receipt)
        self.assertEqual(len(self.picks), picks)
        self.assertEqual(self.active(), active)

    def test_close_during_warming_is_rechecked_without_consuming_the_receipt(self):
        def close(*args, **kwargs):
            self.radio.queues.close(self.user, self.queue)
            return {1: 201}
        self.media.warm_durations.side_effect = close
        with self.assertRaises(ValueError):
            self.context()
        self.assertIsNone(self.latest()['start'])
        self.assertIsNone(self.active())

    def test_removed_prepared_recording_remains_a_tombstone(self):
        removed = self.library.tracks.pop(1)
        try:
            context = self.context()
            self.cache(2, 202)
            result = self.load(context=context)
            self.assertEqual(result['items'][0], {'id': self.prepared()['occurrence'], 'deleted': True})
            self.assertEqual(self.item_tid(result['items'][1]), 2)
        finally:
            self.library.tracks[1] = removed

    def test_legacy_pending_receipt_without_preparation_keeps_its_existing_load_path(self):
        for tid in (1, 2, 3):
            self.cache(tid, 200 + tid)
        with self.a.transaction():
            self.radio.load(self.user, self.queue)
            receipt = self.radio.prepare_load(self.user, self.queue, {})
        context = {'contextVersion': self.radio.context_version(self.queue, receipt['ticket'])}
        result = self.load(context=context)
        self.assertEqual(self.item_tid(result['items'][0]), 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared').fetchone()[0], 0)

    def test_legacy_fresh_pending_receipt_still_selects_once_on_the_actual_load(self):
        self.fresh_return()
        before, picks = self.items(), len(self.picks)
        with self.a.transaction():
            self.radio.load(self.user, self.queue)
            receipt = self.radio.prepare_load(self.user, self.queue, {})
        self.assertTrue(receipt['fresh'])
        self.assertEqual(self.items(), before)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared WHERE queue=? AND ticket=?',
                                         (self.queue, receipt['ticket'])).fetchone()[0], 0)
        self.cache(3, 203)
        result = self.load(context={'contextVersion': self.radio.context_version(self.queue, receipt['ticket'])}, upcoming=0)
        self.assertEqual(self.item_tid(result['items'][0]), 3)
        self.assertEqual(len(self.items()), len(before) + 1)
        self.assertEqual(len(self.picks), picks + 1)

    def test_prepared_rows_follow_receipt_pruning_and_queue_deletion(self):
        self.cache(1, 201)
        context = self.context()
        self.load(context=context, upcoming=0)
        prepared, receipt = self.prepared(), self.latest()
        self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND occurrence=?',
                          (self.queue, prepared['occurrence']))
        self.a.db.execute('INSERT INTO sonos_radio_loads VALUES(?,?,?,?,NULL)',
                          (self.queue, 'f' * 32, receipt['sequence'] + 1, 0))
        self.radio.prune_loads(self.queue)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared').fetchone()[0], 0)
        self.a.db.execute('DELETE FROM speaker_queues WHERE id=?', (self.queue,))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=?',
                                         (self.queue,)).fetchone()[0], 0)

    def test_full_history_gets_only_one_verified_extra_without_pruning_or_unbounded_reads(self):
        self.fresh_return()
        self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=?', (self.queue,))
        for tid in range(1, MAX_DURATION_TRACKS + 2):
            self.library.tracks[tid] = {'id': tid, 'title': 'Track ' + str(tid), 'artist': 'Artist', 'album': 'Album'}
            self.catalog.execute('INSERT OR IGNORE INTO tracks VALUES(?,1,1)', (tid,))
            self.cache(tid, 200 + tid)
            if tid <= MAX_DURATION_TRACKS:
                self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                                  (self.queue, tid - 1, format(tid, '032x'), tid))
        before = self.items()
        self.radio.queues.channel_track = Mock(return_value=MAX_DURATION_TRACKS + 1)
        with patch.object(self.media, 'cached_durations', wraps=self.media.cached_durations) as reads:
            context = self.context()
        self.assertEqual([len(call.args[0]) for call in reads.call_args_list], [MAX_DURATION_TRACKS, 1])
        self.assertEqual(self.items()[:-1], before)
        self.assertEqual(len(self.items()), MAX_DURATION_TRACKS + 1)
        self.assertIsNone(self.latest()['start'])
        self.assertEqual(self.active(), self.bridge)
        self.context()
        self.radio.queues.channel_track.assert_called_once()
        prepared = self.prepared()
        self.a.db.execute('DELETE FROM sonos_radio_prepared WHERE queue=? AND ticket=?',
                          (self.queue, prepared['ticket']))
        with self.assertRaises(ValueError):
            self.radio.versions(self.user, self.queue)
        self.a.db.execute('INSERT INTO sonos_radio_prepared VALUES(?,?,?)',
                          (self.queue, prepared['ticket'], prepared['occurrence']))
        self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                          (self.queue, MAX_DURATION_TRACKS + 1, 'f' * 32, 1))
        with self.assertRaises(ValueError):
            self.radio.versions(self.user, self.queue)
        self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND occurrence=?', (self.queue, 'f' * 32))
        result = self.load(context=context, upcoming=0)
        self.assertEqual(self.item_tid(result['items'][0]), MAX_DURATION_TRACKS + 1)
        self.assertLessEqual(len(self.items()), MAX_DURATION_TRACKS)


class SonosContextWorkerTests(ContextReadinessFixture):
    def test_context_wait_is_bounded_and_worker_does_no_file_work_under_global_locks(self):
        del self.media.warm_durations
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            entered.set(); release.wait(5)
            self.cache(tid, 201)
            return {'duration': 201}
        self.library.technical = Mock(side_effect=technical)
        started = time.monotonic()
        with self.assertRaises(DurationPending) as caught:
            self.context()
        self.assertLess(time.monotonic() - started, 1.3)
        self.assertEqual(caught.exception.retry_after, 5)
        self.assertTrue(entered.is_set())
        prepared = self.prepared()
        self.assertIsNone(self.latest()['start'])
        release.set()
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 201})
        result = self.load(context=self.context(), upcoming=0)
        self.assertEqual(result['items'][0]['id'], prepared['occurrence'])
        self.assertEqual(result['items'][0]['track']['durationMillis'], 201000)
        self.library.technical.assert_called_once_with(1)
