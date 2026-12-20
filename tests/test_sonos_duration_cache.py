"""Committed duration-cache snapshots; no media scans or live receiver calls."""
import json
from pathlib import Path
import sqlite3
import threading
import time
from types import SimpleNamespace
from unittest.mock import Mock, patch

from app.sonos_media import MAX_DURATION_TRACKS
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture


class SonosDurationCacheTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.credentials = self.connect()
        self.user = self.sonos.identity(self.credentials['authToken'], self.household)
        path = Path(self.directory.name) / 'duration-catalog.db'
        self.catalog = sqlite3.connect(path, isolation_level=None)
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
        self.container = self.radio.program(self.user, self.radio.channels(self.user)[0])['id']
        self.queue = self.radio.session(self.user, self.container, 'duration-cache-session')

    def cache(self, tid, duration=None, *, modified=1, raw=None, **details):
        payload = raw if raw is not None else json.dumps({'duration': duration, **details})
        self.catalog.execute('INSERT OR REPLACE INTO arrify_audio_details VALUES(?,?,?)', (tid, modified, payload))

    def item_tid(self, item):
        kind, tid = self.service.unpack(item['track']['id']['objectId'])
        self.assertEqual(kind, 'track')
        return int(tid)

    def test_warmed_cache_is_used_without_media_files_or_quality_labels(self):
        self.cache(1, 209.3, sample_rate=96000, bit_depth=24, quality='Lossless')
        metadata = self.media.metadata(1)
        self.assertEqual(metadata['duration'], 209)
        self.assertNotIn('quality', metadata)
        window = self.radio.window(self.user, self.queue, {})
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
        window = self.radio.window(self.user, self.queue, {})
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
        self.radio.window(self.user, self.queue, {})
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
        before = self.radio.window(self.user, self.queue, {})
        original = self.media.metadata
        warmed = False
        def metadata(tid, **kwargs):
            nonlocal warmed
            result = original(tid, **kwargs)
            if not warmed:
                self.cache(1, 209.3)
                warmed = True
            return result
        with patch.object(self.media, 'metadata', side_effect=metadata):
            during = self.radio.window(self.user, self.queue, {})
        self.assertEqual(during['queueVersion'], before['queueVersion'])
        self.assertTrue(all('durationMillis' not in item['track'] for item in during['items']))
        next_version = self.radio.versions(self.user, self.queue)
        self.assertNotEqual(next_version['queueVersion'], during['queueVersion'])
        after = self.radio.window(self.user, self.queue, {})
        self.assertEqual(after['queueVersion'], next_version['queueVersion'])
        self.assertEqual([row['id'] for row in after['items']], [row['id'] for row in before['items']])
        self.assertTrue(all(row['track']['durationMillis'] == 209000
            for row in after['items'] if self.item_tid(row) == 1))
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
            self.assertEqual(self.media.cached_durations([1]), {})
            self.assertLess(time.monotonic() - start, .5)
        finally:
            release.set(); worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.media.cached_durations([1]), {1: 209})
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
