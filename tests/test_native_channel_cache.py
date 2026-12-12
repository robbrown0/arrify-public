"""Exercise channel rotation through the real owner-scoped manifest endpoint."""
from concurrent.futures import ThreadPoolExecutor
import copy
from pathlib import Path
import random
import sqlite3
import threading
import unittest
from unittest.mock import patch

from app.catalog_engine import Catalog
from app.errors import CatalogError
from app.library import PlaybackConflict
import test_native_media as media_fixtures


class NativeChannelCacheTests(unittest.TestCase):
    cmd = media_fixtures.NativeMediaHTTPTests.cmd
    call = media_fixtures.NativeMediaHTTPTests.call
    raw = media_fixtures.NativeMediaHTTPTests.raw
    manifest = media_fixtures.NativeMediaHTTPTests.manifest

    def setUp(self):
        media_fixtures.NativeMediaHTTPTests.setUp(self)
        # Retain the real Catalog channel query and weighted/artist-spaced picker;
        # only media-file access and randomness are controlled by this fixture.
        self.music = Catalog.__new__(Catalog)
        self.music.lock = threading.RLock()
        self.music.database_path = str(Path(self.tmp.name) / 'channel-catalog.db')
        self.music.db = sqlite3.connect(self.music.database_path, check_same_thread=False,
                                       isolation_level=None)
        self.music.db.execute('PRAGMA journal_mode=WAL')
        self.music.db.executescript('''
            CREATE TABLE tracks (id INTEGER PRIMARY KEY, available INTEGER);
            CREATE TABLE playlist_tracks (playlist_slug TEXT, track_id INTEGER, position INTEGER);
        ''')
        self.music.db.executemany('INSERT INTO tracks VALUES (?,1)', [(i,) for i in range(1, 81)])
        self.music.db.executemany('INSERT INTO playlist_tracks VALUES (?,?,?)',
                                 [('fixture-channel', i, i) for i in range(1, 81)])
        self.music.playlist_definitions = [{'slug': 'fixture-channel', 'name': 'Fixture channel', 'section': 'channels'}]
        self.music.radio_artists = {i: 'artist-' + str(i % 20) for i in range(1, 81)}
        self.music.channel_weights = {'fixture-channel': {i: 2 if i < 40 else 1 for i in range(1, 81)}}
        self.music._track_file = lambda tid: ({'mime_type': 'audio/mpeg'}, str(self.audio))
        self.lib.music = self.music
        self.lib.collection_ids = self.music.channel_tracks
        self.lib.tracks.update({i: {'id': i, 'title': 'Fixture', 'artist': '', 'album': ''}
                                for i in range(30, 81)})
        self.random = patch('app.catalog_engine.secrets.SystemRandom', return_value=random.Random(17))
        self.random_generator = self.random.start()
        self.addCleanup(self.random.stop)
        picker = patch.object(self.music, 'radio_pick', wraps=self.music.radio_pick)
        self.pick = picker.start()
        self.addCleanup(picker.stop)
        self.cmd('play', channel='fixture-channel', track_id=1)

    def tearDown(self):
        media_fixtures.NativeMediaHTTPTests.tearDown(self)
        self.music.db.close()

    def saved(self):
        with self.a.lock:
            return copy.deepcopy(self.p.load(1))

    def test_deferred_channel_preview_does_not_invalidate_a_prepared_next(self):
        # A command can consume a reservation while the catalog lock defers
        # optional lookahead. A later read must not invalidate its unchanged
        # successor merely by appending the missing tail.
        with patch.object(self.p, 'extend_channel', return_value=False):
            self.cmd('next', expected_next=self.state['upcoming'][0],
                     transition_id='consume-during-catalog-contention')
        before = self.saved()
        self.assertEqual(len(before['upcoming']), 2)
        fresh = self.s.listening.state(1)
        self.assertEqual(len(fresh['upcoming']), 3)
        self.assertEqual(fresh['upcoming'][:2], before['upcoming'])
        after = self.saved()
        self.assertEqual({k: v for k, v in after.items() if k != 'upcoming'},
                         {k: v for k, v in before.items() if k != 'upcoming'})
        expected = before['upcoming'][0]
        advanced = self.cmd('next', expected_revision=before['listening']['revision'],
                            expected_current=before['current'], expected_next=expected,
                            transition_id='prepared-before-read-refill')
        self.assertEqual(advanced['current'], expected)
        self.assertEqual(advanced['listening']['revision'], before['listening']['revision'] + 1)
        repeated = self.cmd('next', expected_revision=before['listening']['revision'],
                            expected_current=before['current'], expected_next=expected,
                            transition_id='prepared-before-read-refill')
        self.assertEqual(repeated['current'], advanced['current'])
        self.assertEqual(repeated['listening'], advanced['listening'])

    def test_preview_removal_or_reorder_still_invalidates_prepared_commands(self):
        for change in ('remove', 'reorder'):
            with self.subTest(change=change):
                self.cmd('play', channel='fixture-channel', track_id=1,
                         expected_revision=self.saved()['listening']['revision'])
                before = self.saved()
                previewed = False
                def changed_preview(state):
                    nonlocal previewed
                    if previewed: return
                    previewed = True
                    if change == 'remove':
                        state['upcoming'] = state['upcoming'][1:]
                    else:
                        state['upcoming'] = list(reversed(state['upcoming']))
                with patch.object(self.p, 'preview', side_effect=changed_preview):
                    fresh = self.s.listening.state(1)
                self.assertEqual(fresh['listening']['revision'], before['listening']['revision'] + 1)
                with self.assertRaises(PlaybackConflict):
                    self.s.listening.command(1, dict(action='next', device_id='a'*32,
                        expected_revision=before['listening']['revision'],
                        expected_current=before['current'], expected_next=before['upcoming'][0],
                        transition_id='stale-after-' + change))
                self.assertEqual(self.saved()['current'], before['current'])

    def test_current_only_startup_skips_channel_extension_and_future_files(self):
        before = self.saved()
        original = self.music._track_file
        inspected = []

        def current_file_only(track_id):
            inspected.append(track_id)
            self.assertEqual(track_id, before['current'])
            return original(track_id)

        with patch.object(self.p, 'extend_channel', side_effect=AssertionError('Optional lookahead must not block startup')), \
             patch.object(self.music, '_track_file', side_effect=current_file_only):
            code, manifest = self.manifest(current_only=True, window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(inspected, [before['current']])
        self.assertEqual(manifest['queue_track_ids'], [before['current']])
        self.assertEqual(manifest['window_count'], 4)
        self.assertEqual(self.saved(), before)

    def test_owner_manifest_extends_real_channel_without_changing_playback_or_existing_prefix(self):
        before = self.saved()
        prefix = [before['current']] + before['upcoming']
        self.assertEqual(len(prefix), 4)
        calls = self.pick.call_count
        with patch.object(self.music, 'channel_tracks', wraps=self.music.channel_tracks) as candidates:
            code, manifest = self.manifest(window_count=64)
            self.assertEqual(candidates.call_count, 1)
        self.assertEqual(code, 200)
        self.assertEqual(len(manifest['queue_track_ids']), 64)
        self.assertEqual(manifest['queue_track_ids'][:4], prefix)
        after = self.saved()
        self.assertEqual([after['current']] + after['upcoming'], manifest['queue_track_ids'])
        self.assertEqual({k: v for k, v in after.items() if k != 'upcoming'},
                         {k: v for k, v in before.items() if k != 'upcoming'})
        self.assertEqual(manifest['queue_revision'], before['listening']['revision'])
        self.assertEqual(self.pick.call_count - calls, 60)
        self.assertEqual([x['track_id'] for x in manifest['items']],
                         list(dict.fromkeys(manifest['queue_track_ids'])))
        ordered = manifest['queue_track_ids']
        for index in range(1, len(ordered)):
            self.assertNotIn(ordered[index], ordered[max(0, index - 12):index])
            recent_artists = {self.music.radio_artists[i] for i in ordered[max(0, index - 3):index]}
            self.assertNotIn(self.music.radio_artists[ordered[index]], recent_artists)
        calls = self.pick.call_count
        for _ in range(3):
            self.assertEqual(self.manifest(window_count=64)[1]['queue_track_ids'], ordered)
        self.assertEqual(self.pick.call_count, calls)
        self.assertEqual(self.saved(), after)

    def test_next_prepared_before_extension_stays_valid_and_refill_only_appends(self):
        before = self.saved()
        expected = before['upcoming'][0]
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        first = self.cmd('next', expected_current=before['current'], expected_next=expected,
                         transition_id='prepared-before-extension', automatic=True)
        self.assertEqual(first['current'], expected)
        self.assertEqual(first['listening']['revision'], before['listening']['revision'] + 1)
        self.assertEqual(first['upcoming'], manifest['queue_track_ids'][2:])
        current = self.saved()
        calls = self.pick.call_count
        # Stream authorization is read-only, even when consuming the queue has
        # left an extended grant's window with fewer than 64 positions.
        current_url = next(item['url'] for item in manifest['items'] if item['track_id'] == expected)
        self.assertEqual(self.raw(current_url)[0], 200)
        self.assertEqual(self.raw(current_url, 'HEAD')[0], 200)
        self.assertEqual(self.saved(), current)
        self.assertEqual(self.pick.call_count, calls)
        code, refill = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(refill['queue_track_ids'][:63], manifest['queue_track_ids'][1:])
        self.assertEqual(self.pick.call_count - calls, 1)
        self.assertEqual(self.saved()['listening'], current['listening'])
        retried = self.cmd('next', expected_revision=before['listening']['revision'],
                           expected_current=before['current'], expected_next=expected,
                           transition_id='prepared-before-extension', automatic=True)
        self.assertEqual(retried['current'], expected)
        self.assertEqual(retried['upcoming'], refill['queue_track_ids'][1:])
        self.assertEqual(retried['listening'], first['listening'])

    def test_concurrent_manifests_share_one_stable_reservation(self):
        before = self.saved()
        calls = self.pick.call_count
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(lambda _: self.manifest(window_count=64), range(4)))
        self.assertTrue(all(code == 200 for code, _ in results))
        queues = [manifest['queue_track_ids'] for _, manifest in results]
        self.assertEqual(len(queues[0]), 64)
        self.assertTrue(all(queue == queues[0] for queue in queues))
        self.assertEqual(self.pick.call_count - calls, 60)
        self.assertEqual(self.saved()['listening'], before['listening'])

    def test_legacy_window_remains_three_ahead_and_smaller_request_does_not_discard_reserved_tail(self):
        before = self.saved()
        code, legacy = self.manifest()
        self.assertEqual(code, 200)
        self.assertEqual(len(legacy['queue_track_ids']), 4)
        self.assertEqual(self.saved(), before)
        for index in range(4):
            nxt = self.state['upcoming'][0]
            self.cmd('next', expected_next=nxt, transition_id='legacy-' + str(index))
            self.assertEqual(len(self.saved()['upcoming']), 3)
        self.assertEqual(len(self.manifest(window_count=8)[1]['queue_track_ids']), 8)
        reserved = self.saved()
        self.assertEqual(len(self.manifest()[1]['queue_track_ids']), 4)
        self.assertEqual(self.saved(), reserved)

    def test_invalid_owner_account_window_and_revoked_session_cannot_extend_channel(self):
        before = self.saved()
        calls = self.pick.call_count
        for bad in [0, 3, 65, -1, True, 4.0, '64', None]:
            with self.subTest(window=bad):
                self.assertEqual(self.manifest(window_count=bad)[0], 400)
                self.assertEqual(self.saved(), before)
        for args in [{'device_id': 'b' * 32}, {'owner_epoch': 999}]:
            self.assertEqual(self.manifest(window_count=64, **args)[0], 409)
            self.assertEqual(self.saved(), before)
        self.a.register('otherlistener', 'a-strong-password', email='other@example.invalid')
        self.a.approve('otherlistener')
        other = self.auth.login({'username': 'otherlistener', 'password': 'a-strong-password', 'device_name': 'Other'})
        self.assertEqual(self.manifest(window_count=64, token=other['access_token'])[0], 409)
        self.assertEqual(self.saved(), before)
        with self.a.transaction():
            self.a.db.execute('DELETE FROM sessions WHERE digest=?', (self.a.digest(self.session),))
        # Revoke the native family through its own session anchor too.
        with self.a.transaction():
            self.a.db.execute('DELETE FROM sessions WHERE digest IN (SELECT anchor FROM native_families WHERE user_id=1)')
        self.assertEqual(self.manifest(window_count=64)[0], 401)
        self.assertEqual(self.saved(), before)
        self.assertEqual(self.pick.call_count, calls)

    def test_nonchannel_queue_is_not_extended(self):
        self.cmd('play', ids=[1, 2, 3, 4, 5])
        before = self.saved()
        calls = self.pick.call_count
        self.assertEqual(self.manifest(window_count=64)[1]['queue_track_ids'], [1, 2, 3, 4, 5])
        self.assertEqual(self.saved(), before)
        self.assertEqual(self.pick.call_count, calls)

    def test_small_channel_catalog_is_bounded_and_reuses_assets_without_looping_for_unique_songs(self):
        with self.music.lock:
            self.music.db.execute('DELETE FROM playlist_tracks WHERE track_id>2')
        self.cmd('play', channel='fixture-channel', track_id=1)
        calls = self.pick.call_count
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(len(manifest['queue_track_ids']), 64)
        self.assertEqual(set(manifest['queue_track_ids']), {1, 2})
        self.assertTrue(all(a != b for a, b in zip(manifest['queue_track_ids'], manifest['queue_track_ids'][1:])))
        self.assertEqual(len(manifest['items']), 2)
        self.assertEqual(self.pick.call_count - calls, 60)

    def test_unavailable_channel_does_not_lose_or_partially_replace_existing_queue(self):
        before = self.saved()
        original = self.music.radio_pick
        count = 0

        def interrupted(slug, history, **kwargs):
            nonlocal count
            count += 1
            if count == 3:
                raise CatalogError('Fixture catalog unavailable')
            return original(slug, history, **kwargs)

        with patch.object(self.music, 'radio_pick', side_effect=interrupted):
            code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(manifest['queue_track_ids'], [before['current']] + before['upcoming'])
        self.assertEqual(self.saved(), before)

    def test_empty_channel_catalog_serves_existing_reservation_without_a_retry_loop(self):
        before = self.saved()
        with self.music.lock:
            self.music.db.execute('DELETE FROM playlist_tracks')
        calls = self.pick.call_count
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(manifest['queue_track_ids'], [before['current']] + before['upcoming'])
        self.assertEqual(self.saved(), before)
        self.assertEqual(self.pick.call_count - calls, 1)

    def test_channel_snapshot_does_not_outlive_its_locked_reservation(self):
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.cmd('next', transition_id='fresh-catalog')
        before = self.saved()
        with self.music.lock:
            self.music.db.execute('UPDATE tracks SET available=0 WHERE id<>75')
        with patch.object(self.music, 'channel_tracks', wraps=self.music.channel_tracks) as candidates:
            code, refill = self.manifest(window_count=64)
            self.assertEqual(candidates.call_count, 1)
        self.assertEqual(code, 200)
        self.assertEqual(refill['queue_track_ids'][:63], manifest['queue_track_ids'][1:])
        self.assertEqual(refill['queue_track_ids'][-1], 75)
        self.assertEqual(self.saved()['listening'], before['listening'])

    def test_batch_candidates_preserve_weighted_spacing_and_small_catalog_fallbacks(self):
        for size in [1, 2, 5, 80]:
            with self.subTest(catalog_size=size):
                with self.music.lock:
                    self.music.db.execute('UPDATE tracks SET available=(id<=?)', (size,))
                    candidates = self.music.channel_tracks('fixture-channel')
                    sequences = []
                    for batched in [False, True]:
                        self.random_generator.return_value = random.Random(912)
                        history = [1, 2, 3]
                        kwargs = {'candidates': candidates} if batched else {}
                        for _ in range(64):
                            history.append(self.music.radio_pick('fixture-channel', history, **kwargs))
                        sequences.append(history)
                    self.assertEqual(sequences[0], sequences[1])

    def test_old_owner_grants_remain_revocable_after_reservation(self):
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(len(manifest['queue_track_ids']), 64)
        granted = manifest['items'][-1]['url']
        self.assertEqual(self.raw(granted)[0], 200)
        reserved = self.saved()
        self.cmd('takeover', device_id='b' * 32)
        self.assertEqual(self.raw(granted)[0], 403)
        self.assertEqual(self.manifest(window_count=64)[0], 409)
        self.assertEqual(self.saved()['upcoming'], reserved['upcoming'])

