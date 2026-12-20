"""Committed duration-cache snapshots; no media scans or live receiver calls."""
import json
from pathlib import Path
import sqlite3
import threading
import time
from types import SimpleNamespace
from unittest.mock import Mock, patch

from app.sonos_media import MAX_DURATION_TRACKS, MAX_DURATION_READS, MAX_DURATION_FAILURES
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture


class SonosDurationFixture(SonosFixture):
    def setUp(self):
        super().setUp()
        self.credentials = self.connect()
        self.user = self.sonos.identity(self.credentials['authToken'], self.household)
        path = Path(self.directory.name) / 'duration-catalog.db'
        self.catalog = sqlite3.connect(path, isolation_level=None, check_same_thread=False)
        self.addCleanup(self.catalog.close)
        self.catalog.executescript('''PRAGMA journal_mode=WAL;
            CREATE TABLE tracks(id INTEGER PRIMARY KEY,modified_ns INTEGER,available INTEGER);
            CREATE TABLE arrify_audio_details(track_id INTEGER PRIMARY KEY,modified_ns INTEGER,payload TEXT);''')
        self.catalog.executemany('INSERT INTO tracks VALUES(?,1,1)', [(i,) for i in range(1, 5)])
        self.library.music = SimpleNamespace(database_path=str(path), lock=threading.RLock(),
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1,
            _track_file=Mock(side_effect=AssertionError('Duration cache must not open media files.')),
            track_quality=Mock(side_effect=AssertionError('Duration cache must not infer stream quality.')))
        self.library.technical = Mock(side_effect=AssertionError('A window must not scan audio tags.'))
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        self.media, self.radio = self.service.playback, self.service.radio
        self.addCleanup(self.media.close)
        self.container = self.radio.program(self.user, self.radio.channels(self.user)[0])['id']
        self.queue = self.radio.session(self.user, self.container, 'duration-cache-session')

    def cache(self, tid, duration=None, *, modified=1, raw=None, **details):
        payload = raw if raw is not None else json.dumps({'duration': duration, **details})
        self.catalog.execute('INSERT OR REPLACE INTO arrify_audio_details VALUES(?,?,?)', (tid, modified, payload))

    def item_tid(self, item):
        kind, tid = self.service.unpack(item['track']['id']['objectId'])
        self.assertEqual(kind, 'track')
        return int(tid)


class SonosDurationCacheTests(SonosDurationFixture):
    def setUp(self):
        super().setUp()
        # These cases isolate committed snapshot/version behavior. Background
        # reads are exercised separately below, including Radio integration.
        self.media.warm_durations = Mock(return_value={})

    def test_warmed_cache_is_used_without_media_files_or_quality_labels(self):
        self.cache(1, 209.3, sample_rate=96000, bit_depth=24, quality='Lossless')
        metadata = self.media.metadata(1)
        self.assertEqual(metadata['duration'], 209)
        self.assertNotIn('quality', metadata)
        window = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '0'})
        for item in window['items']:
            track = item['track']
            if self.item_tid(item) == 1:
                self.assertEqual(track['durationMillis'], 209000)
            else:
                self.assertNotIn('durationMillis', track)
            self.assertEqual(track['contentType'], 'audio/mpeg')
            self.assertNotIn('quality', track)
        self.library.technical.assert_not_called()
        self.library.music._track_file.assert_not_called()
        self.library.music.track_quality.assert_not_called()

    def test_normal_single_track_technical_read_warms_later_windows(self):
        def technical(tid):
            self.cache(tid, 214.7)
            return {'duration': 214.7}
        self.library.technical = Mock(side_effect=technical)
        self.assertEqual(self.service.track(self.user, 1, technical=True)['trackMetadata']['duration'], 215)
        window = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '0'})
        self.assertTrue(all(item['track']['durationMillis'] == 215000
            for item in window['items'] if self.item_tid(item) == 1))
        self.library.technical.assert_called_once_with(1)

    def test_stale_file_revision_and_unavailable_tracks_do_not_use_cached_duration(self):
        self.cache(1, 209.3, modified=0)
        self.assertNotIn('duration', self.media.metadata(1))
        self.cache(1, 209.3)
        self.catalog.execute('UPDATE tracks SET modified_ns=2 WHERE id=1')
        self.assertNotIn('duration', self.media.metadata(1))
        self.catalog.execute('UPDATE tracks SET modified_ns=1,available=0 WHERE id=1')
        self.assertNotIn('duration', self.media.metadata(1))
        self.library.technical.assert_not_called()

    def test_malformed_or_invalid_cached_duration_remains_unknown(self):
        for payload in ('', '{', '[]', '{"duration":true}', '{"duration":0}', '{"duration":-1}',
                        '{"duration":NaN}', '{"duration":Infinity}', '{"duration":86401}',
                        '{"duration":"209"}', '{"duration":null}', 'x' * 16385,
                        '{"duration":' + '9' * 350 + '}',
                        '[' * 2000 + '1' + ']' * 2000):
            with self.subTest(payload=payload[:80]):
                self.cache(1, raw=payload)
                self.assertNotIn('duration', self.media.metadata(1))
        self.library.technical.assert_not_called()

    def test_duration_warming_changes_only_the_relevant_queue_metadata_version(self):
        self.radio.queues.window(self.user, self.queue, upcoming=9)
        before = self.radio.versions(self.user, self.queue)
        self.cache(4, 37)
        self.assertEqual(self.radio.versions(self.user, self.queue), before)
        self.cache(1, 209.3)
        warmed = self.radio.versions(self.user, self.queue)
        self.assertNotEqual(warmed['queueVersion'], before['queueVersion'])
        self.assertEqual(warmed['contextVersion'], before['contextVersion'])
        self.cache(1, 209.4, sample_rate=192000, bit_depth=32)
        self.assertEqual(self.radio.versions(self.user, self.queue), warmed)

    def test_cache_warming_during_window_serialization_does_not_mislabel_its_version(self):
        self.cache(1, 201)
        self.cache(2, 202)
        params = {'upcomingWindowSize': '2'}
        before = self.radio.window(self.user, self.queue, params)
        original = self.media.metadata
        warmed = False
        def metadata(tid, **kwargs):
            nonlocal warmed
            result = original(tid, **kwargs)
            if not warmed:
                self.cache(3, 209.3)
                warmed = True
            return result
        with patch.object(self.media, 'metadata', side_effect=metadata):
            during = self.radio.window(self.user, self.queue, params)
        self.assertEqual(during['queueVersion'], before['queueVersion'])
        self.assertEqual(during['items'], before['items'])
        self.assertEqual([self.item_tid(item) for item in during['items']], [1, 2])
        next_version = self.radio.versions(self.user, self.queue)
        self.assertNotEqual(next_version['queueVersion'], during['queueVersion'])
        after = self.radio.window(self.user, self.queue, params)
        self.assertEqual(after['queueVersion'], next_version['queueVersion'])
        self.assertEqual(after['items'][:2], before['items'])
        self.assertEqual([self.item_tid(item) for item in after['items']], [1, 2, 3])
        self.assertTrue(all(row['track']['durationMillis'] == 209000
            for row in after['items'] if self.item_tid(row) == 3))
        self.library.technical.assert_not_called()

    def test_busy_catalog_lock_does_not_wait_or_read_files(self):
        self.cache(1, 209.3)
        acquired, release = threading.Event(), threading.Event()
        def hold():
            with self.library.music.lock:
                acquired.set(); release.wait(5)
        worker = threading.Thread(target=hold)
        worker.start()
        self.assertTrue(acquired.wait(1))
        try:
            start = time.monotonic()
            self.assertEqual(self.media.cached_durations([1]), {1: 209})
            self.assertLess(time.monotonic() - start, .5)
        finally:
            release.set(); worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.media.cached_durations([1]), {1: 209})
        self.library.technical.assert_not_called()

    def test_busy_index_lock_does_not_hide_committed_cached_duration(self):
        self.cache(1, 209.3)
        acquired, release = threading.Event(), threading.Event()
        def hold():
            with self.library.index_lock:
                acquired.set(); release.wait(5)
        worker = threading.Thread(target=hold)
        worker.start()
        self.assertTrue(acquired.wait(1))
        try:
            start = time.monotonic()
            self.assertEqual(self.media.cached_durations([1]), {1: 209})
            self.assertLess(time.monotonic() - start, .5)
        finally:
            release.set(); worker.join(1)
        self.assertFalse(worker.is_alive())
        self.library.technical.assert_not_called()

    def test_exclusive_sqlite_writer_does_not_make_cache_reads_wait(self):
        self.cache(1, 209.3)
        self.catalog.execute('PRAGMA journal_mode=DELETE')
        self.catalog.execute('BEGIN EXCLUSIVE')
        try:
            start = time.monotonic()
            self.assertEqual(self.media.cached_durations([1]), {})
            self.assertLess(time.monotonic() - start, .5)
        finally:
            self.catalog.execute('ROLLBACK')
        self.assertEqual(self.media.cached_durations([1]), {1: 209})

    def test_cache_reader_does_not_borrow_uncommitted_writer_values(self):
        self.cache(1, 100)
        self.catalog.execute('BEGIN IMMEDIATE')
        self.cache(1, 200)
        try:
            self.assertEqual(self.media.cached_durations([1]), {1: 100})
        finally:
            self.catalog.execute('COMMIT')
        self.assertEqual(self.media.cached_durations([1]), {1: 200})

    def test_full_retained_window_uses_one_bounded_duration_snapshot(self):
        self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=?', (self.queue,))
        self.catalog.execute('DELETE FROM tracks')
        for ordinal in range(MAX_DURATION_TRACKS):
            tid = ordinal + 1
            self.library.tracks[tid] = {'id': tid, 'title': 'Track ' + str(tid), 'artist': 'Artist', 'album': 'Album'}
            self.catalog.execute('INSERT INTO tracks VALUES(?,1,1)', (tid,))
            self.cache(tid, tid + 20)
            self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                (self.queue, ordinal, format(tid, '032x'), tid))
        with patch('app.sonos_media.sqlite3.connect', wraps=sqlite3.connect) as connect:
            result = self.radio.window(self.user, self.queue, {'itemId': format(129, '032x'),
                'previousWindowSize': '32', 'upcomingWindowSize': '32'})
        self.assertEqual(connect.call_count, 1)
        self.assertEqual(len(result['items']), 65)
        self.assertEqual([self.item_tid(item) for item in result['items']], list(range(97, 162)))
        self.assertTrue(all(item['track']['durationMillis'] == (self.item_tid(item) + 20) * 1000
                            for item in result['items']))
        self.library.technical.assert_not_called()

    def test_oversized_duration_watch_is_rejected_before_catalog_io(self):
        with patch('app.sonos_media.sqlite3.connect', side_effect=AssertionError('Unbounded cache I/O.')):
            with self.assertRaises(ValueError):
                self.media.cached_durations([1] * (MAX_DURATION_TRACKS + 1))


class SonosDurationWarmupTests(SonosDurationFixture):
    def add_tracks(self, count):
        for tid in range(4, count + 1):
            self.library.tracks[tid] = {'id': tid, 'title': 'Track ' + str(tid), 'artist': 'Artist', 'album': 'Album'}
            self.catalog.execute('INSERT OR IGNORE INTO tracks VALUES(?,1,1)', (tid,))

    def test_fast_first_recording_is_committed_before_the_coherent_window_snapshot(self):
        before = self.radio.versions(self.user, self.queue)
        calls = []
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            calls.append(tid)
            self.cache(tid, 200 + tid)
            return {'duration': 200 + tid}
        self.library.technical = Mock(side_effect=technical)
        result = self.media.warm_durations([1, 2, 3], wait_seconds=.75)
        self.assertEqual(result[1], 201)
        self.assertEqual(calls[0], 1)
        after = self.radio.versions(self.user, self.queue)
        self.assertNotEqual(before['queueVersion'], after['queueVersion'])
        window = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '0'})
        self.assertEqual(window['items'][0]['track']['durationMillis'], 201000)
        self.assertEqual(window['queueVersion'], self.radio.versions(self.user, self.queue)['queueVersion'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_radio_handoff_warms_a_cold_current_before_serializing_its_duration(self):
        self.library.tracks[1]['title'] = 'Shower The People'
        self.library.tracks[2]['title'] = 'Little Lies'
        self.library.tracks[3]['title'] = 'Someone Saved My Life Tonight'
        self.cache(2, 218.0702)
        durations = {1: 271.9086, 3: 407.458}
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.cache(tid, durations[tid])
            return {'duration': durations[tid]}
        self.library.technical = Mock(side_effect=technical)
        first = self.radio.window(self.user, self.queue, {'upcomingWindowSize': '2'})
        self.assertEqual(first['items'][0]['track']['durationMillis'], 272000)
        self.assertEqual(first['items'][1]['track']['durationMillis'], 218000)
        next_current = self.a.db.execute('SELECT occurrence FROM speaker_queue_items WHERE queue=? AND ordinal=2',
                                       (self.queue,)).fetchone()[0]
        advanced = self.radio.window(self.user, self.queue,
            {'itemId': next_current, 'previousWindowSize': '1', 'upcomingWindowSize': '0'})
        current = next(row for row in advanced['items'] if row['id'] == next_current)
        self.assertEqual(current['track']['durationMillis'], 407000)
        self.assertEqual(advanced['queueVersion'], self.radio.versions(self.user, self.queue)['queueVersion'])

    def test_slow_current_read_has_a_bounded_wait_and_is_coalesced(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def technical(tid):
            entered.set(); release.wait(5)
            self.cache(tid, 217)
            return {'duration': 217}
        self.library.technical = Mock(side_effect=technical)
        start = time.monotonic()
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.03), {})
        self.assertLess(time.monotonic() - start, .4)
        self.assertTrue(entered.wait(1))
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.01), {})
        start = time.monotonic()
        self.assertEqual(self.media.warm_durations([1], wait_seconds=10), {})
        self.assertLess(time.monotonic() - start, 1.25)  # Caller cannot widen the .75s wait budget.
        self.library.technical.assert_called_once_with(1)
        release.set()
        self.media.close()
        self.assertEqual(self.media.cached_durations([1]), {1: 217})

    def test_new_current_moves_ahead_of_queued_lookahead_without_unbounded_jobs(self):
        self.add_tracks(40)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        calls = []
        def technical(tid):
            calls.append(tid)
            if tid == 1:
                entered.set(); release.wait(5)
            self.cache(tid, 100 + tid)
            return {'duration': 100 + tid}
        self.library.technical = Mock(side_effect=technical)
        self.media.warm_durations(list(range(1, 31)), wait_seconds=0)
        self.assertTrue(entered.wait(1))
        for _ in range(50):
            self.media.warm_durations(list(range(30, 41)), wait_seconds=0)
            with self.media.duration_lock:
                self.assertLessEqual(len(self.media.duration_reads), MAX_DURATION_READS)
                self.assertLessEqual(len(self.media.duration_queue), MAX_DURATION_READS - 1)
        release.set()
        self.assertEqual(self.media.warm_durations([30], wait_seconds=.75), {30: 130})
        self.assertEqual(calls[:2], [1, 30])

    def test_global_lock_owners_cannot_start_background_file_reads(self):
        self.library.technical = Mock(return_value={'duration': 200})
        for lock in (self.a.lock, self.library.index_lock, self.library.music.lock):
            with lock:
                self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {})
        self.library.technical.assert_not_called()
        self.assertIsNone(self.media.duration_thread)

    def test_failed_read_is_cooled_down_but_a_new_file_revision_can_retry(self):
        self.library.technical = Mock(side_effect=ValueError('private source path'))
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {})
        for _ in range(5):
            self.assertEqual(self.media.warm_durations([1], wait_seconds=.01), {})
        self.library.technical.assert_called_once_with(1)
        self.catalog.execute('UPDATE tracks SET modified_ns=2 WHERE id=1')
        def technical(tid):
            self.cache(tid, 230, modified=2)
            return {'duration': 230}
        self.library.technical = Mock(side_effect=technical)
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 230})
        self.library.technical.assert_called_once_with(1)

    def test_file_revision_change_during_read_never_publishes_the_old_duration(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def technical(tid):
            entered.set(); release.wait(5)
            self.cache(tid, 180, modified=1)
            return {'duration': 180}
        self.library.technical = Mock(side_effect=technical)
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.01), {})
        self.assertTrue(entered.wait(1))
        self.catalog.execute('UPDATE tracks SET modified_ns=2 WHERE id=1')
        release.set()
        self.media.close()
        self.assertEqual(self.media.cached_durations([1]), {})

    def test_close_drains_the_active_reader_and_cancels_queued_reads_before_database_close(self):
        entered, release, closed = threading.Event(), threading.Event(), threading.Event()
        self.addCleanup(release.set)
        calls = []
        def technical(tid):
            calls.append(tid); entered.set(); release.wait(5)
            self.cache(tid, 180)
            return {'duration': 180}
        self.library.technical = Mock(side_effect=technical)
        self.media.warm_durations([1, 2, 3], wait_seconds=0)
        self.assertTrue(entered.wait(1))
        def close():
            self.media.close(); closed.set()
        closer = threading.Thread(target=close)
        closer.start()
        self.assertFalse(closed.wait(.03))
        release.set(); closer.join(1)
        self.assertTrue(closed.is_set())
        self.assertEqual(calls, [1])
        self.assertFalse(self.media.duration_reads)
        self.assertFalse(self.media.duration_queue)
        self.assertFalse(self.media.duration_thread.is_alive())
        self.assertEqual(self.media.warm_durations([2], wait_seconds=.75), {})
        self.assertEqual(calls, [1])

    def test_unavailable_tracks_and_invalid_waits_do_not_schedule_or_guess(self):
        self.catalog.execute('UPDATE tracks SET available=0 WHERE id=1')
        self.library.technical = Mock(return_value={'duration': 200})
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {})
        self.library.technical.assert_not_called()
        for value in (-1, True, None, float('nan'), float('inf')):
            with self.assertRaises(ValueError):
                self.media.warm_durations([2], wait_seconds=value)
        with self.assertRaises(ValueError):
            self.media.warm_durations([2] * (MAX_DURATION_TRACKS + 1))

    def test_worker_start_failure_leaves_no_queued_work_or_lifecycle_hazard(self):
        with patch('app.sonos_media.threading.Thread.start', side_effect=RuntimeError('no worker available')):
            self.assertEqual(self.media.warm_durations([1, 2], wait_seconds=.75), {})
        self.assertFalse(self.media.duration_reads)
        self.assertFalse(self.media.duration_queue)
        self.assertTrue(self.media.duration_closed)
        self.assertIsNone(self.media.duration_thread)
        self.library.technical.assert_not_called()
        self.media.close()

    def test_negative_cache_remains_bounded_and_never_returns_invalid_duration(self):
        self.add_tracks(MAX_DURATION_FAILURES + 5)
        self.library.technical = Mock(return_value={'duration': None})
        for tid in range(1, MAX_DURATION_FAILURES + 6):
            self.assertEqual(self.media.warm_durations([tid], wait_seconds=.75), {})
        self.assertLessEqual(len(self.media.duration_failures), MAX_DURATION_FAILURES)
        self.assertFalse(self.media.duration_reads)

    def test_real_library_technical_read_warms_cache_without_global_lock_file_work(self):
        import wave
        from app.library import Library
        from types import MethodType
        filename = Path(self.directory.name) / 'one-second.wav'
        with wave.open(str(filename), 'wb') as audio:
            audio.setnchannels(1); audio.setsampwidth(2); audio.setframerate(8000)
            audio.writeframes(b'\0\0' * 8000)
        self.library.music.db = self.catalog
        self.library.music._track_file = Mock(return_value=({'modified_ns': 1}, str(filename)))
        self.library.music.track_quality = Mock(return_value={})
        self.library.technical = MethodType(Library.technical, self.library)
        from app.library import TinyTag
        original = TinyTag.get
        def read(*args, **kwargs):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            return original(*args, **kwargs)
        with patch('app.library.TinyTag.get', side_effect=read) as scan:
            self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 1})
        self.assertEqual(scan.call_count, 1)
        self.assertEqual(self.media.cached_durations([1]), {1: 1})
