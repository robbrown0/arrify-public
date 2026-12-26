"""Real mislabeled audio must not strand a prepared Sonos radio load."""
import json
import os
from pathlib import Path
import subprocess
import threading
from types import SimpleNamespace
from unittest.mock import Mock, patch

from tinytag import TinyTag

from app import sonos_http
from app.sonos_duration import recover
from test_sonos_duration_cache import SonosDurationFixture


class SonosDurationRecoveryTests(SonosDurationFixture):
    def setUp(self):
        super().setUp()
        self.file = Path(self.directory.name) / 'mislabeled.m4a'
        subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
                        'sine=frequency=440:duration=2', '-c:a', 'libmp3lame',
                        '-f', 'mp3', str(self.file)], check=True, capture_output=True, timeout=10)
        self.revision = self.file.stat().st_mtime_ns
        self.catalog.execute('UPDATE tracks SET modified_ns=? WHERE id=1', (self.revision,))
        self.cache(1, 0, modified=self.revision, custom='preserved')
        self.library.music.db = self.catalog
        self.library.music._track_file = Mock(return_value=({'modified_ns': self.revision}, str(self.file)))
        self.library.technical = Mock(return_value={'duration': 0})

    def repair(self):
        return recover(self.library, 1, self.revision, self.media.duration)

    def saved(self):
        return json.loads(self.catalog.execute('SELECT payload FROM arrify_audio_details WHERE track_id=1').fetchone()[0])

    def test_real_mp3_with_m4a_suffix_repairs_existing_zero_and_survives_new_reader(self):
        self.assertIsNone(TinyTag.get(str(self.file), image=False, duration=True).duration)
        first = self.media.warm_durations([1], wait_seconds=.75)
        self.assertEqual(first, {1: 2})
        self.assertGreater(self.saved()['duration'], 1)
        self.assertEqual(self.saved()['sample_rate'], 44100)
        self.assertEqual(self.saved()['custom'], 'preserved')
        from app.sonos_media import SonosMedia
        reopened = SonosMedia(self.s, self.sonos)
        self.addCleanup(reopened.close)
        self.assertEqual(reopened.cached_durations([1]), first)
        self.assertEqual(reopened.warm_durations([1]), first)
        self.library.technical.assert_not_called()

    def test_context_503_recovers_to_same_load_and_item_window_without_skipping(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        original = self.library.music._track_file
        def waiting(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            entered.set()
            if not release.wait(5):
                raise TimeoutError('Test did not release duration reader')
            return original(tid)
        self.library.music._track_file = waiting
        responses = []
        handler = SimpleNamespace(headers={'Authorization': 'Bearer ' + self.credentials['authToken'],
            'X-Sonos-Playback-Id': 'duration-cache-session'},
            json=lambda data, status=200, headers=None: responses.append((status, data, headers)))
        match = sonos_http.radio_route('/api/v1/sonos/radio/v2.1/' + self.container + '/context')
        params = {'contextVersion': [''], 'queueVersion': ['']}
        sonos_http.radio(handler, self.service, match, params)
        self.assertTrue(entered.is_set())
        self.assertEqual(responses[-1][0], 503)
        self.assertEqual(responses[-1][2], {'Retry-After': '5'})
        pending = tuple(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (self.queue,)).fetchone())
        occurrence = self.a.db.execute('SELECT occurrence FROM sonos_radio_prepared WHERE queue=?', (self.queue,)).fetchone()[0]
        release.set()
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 2})
        sonos_http.radio(handler, self.service, match, params)
        self.assertEqual(responses[-1][0], 200)
        context = responses[-1][1]
        self.assertEqual(tuple(self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=?', (self.queue,)).fetchone()), pending)
        match = sonos_http.radio_route('/api/v1/sonos/radio/v2.1/' + self.container + '/itemWindow')
        params = {k: [v] for k, v in {'reason': 'load', 'isExplicit': 'true', 'itemId': '',
            'contextVersion': context['contextVersion'], 'upcomingWindowSize': '0'}.items()}
        sonos_http.radio(handler, self.service, match, params)
        first = responses[-1]
        self.assertEqual(first[0], 200)
        self.assertEqual(first[1]['items'][0]['id'], occurrence)
        self.assertEqual(first[1]['items'][0]['track']['durationMillis'], 2000)
        sonos_http.radio(handler, self.service, match, params)
        self.assertEqual(responses[-1], first)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_reader_exception_can_recover_by_content(self):
        self.library.technical = Mock(side_effect=ValueError('Invalid old cache'))
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 2})
        self.library.technical.assert_not_called()

    def test_selected_song_does_not_wait_for_an_active_background_read(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        original = self.library.music._track_file
        def track_file(tid):
            if tid != 1:
                raise ValueError('Fixture has no second local audio file')
            return original(tid)
        self.library.music._track_file = track_file
        def slow(tid):
            self.assertEqual(tid, 2)
            entered.set()
            if not release.wait(5):
                raise TimeoutError('Background test reader was not released')
            self.cache(2, 202)
            return {'duration': 202}
        self.library.technical = Mock(side_effect=slow)
        self.media.warm_durations([2], wait_seconds=0)
        self.assertTrue(entered.wait(1))
        context = self.radio.context(self.user, self.queue, {'contextVersion': '', 'queueVersion': ''})
        self.assertFalse(release.is_set())
        self.assertEqual(self.media.cached_durations([1]), {1: 2})
        self.library.technical.assert_called_once_with(2)
        window = self.radio.window(self.user, self.queue, {'reason': 'load', 'isExplicit': 'true',
            'itemId': '', 'contextVersion': context['contextVersion'], 'upcomingWindowSize': '0'})
        self.assertEqual(self.item_tid(window['items'][0]), 1)
        release.set()

    def test_valid_cache_is_not_reparsed_or_overwritten(self):
        self.cache(1, 220, modified=self.revision, custom='valid')
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {1: 220})
        self.library.technical.assert_not_called()
        self.library.music._track_file.assert_not_called()
        self.assertEqual(self.saved()['custom'], 'valid')

    def test_priority_reader_is_deduplicated_and_close_drains_both_readers(self):
        entered = {tid: threading.Event() for tid in (1, 2)}
        release, closed = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        self.library.music._track_file = Mock(side_effect=ValueError('Library adapter fixture'))
        def slow(tid):
            entered[tid].set()
            if not release.wait(5):
                raise TimeoutError('Test reader was not released')
            self.cache(tid, 200 + tid, modified=self.revision if tid == 1 else 1)
            return {'duration': 200 + tid}
        self.library.technical = Mock(side_effect=slow)
        self.media.warm_durations([2, 3], wait_seconds=0)
        self.assertTrue(entered[2].wait(1))
        for _ in range(3):
            self.assertEqual(self.media.warm_durations([1], wait_seconds=.01), {})
        self.assertTrue(entered[1].wait(1))
        self.assertEqual([call.args[0] for call in self.library.technical.call_args_list], [2, 1])
        def close():
            self.media.close()
            closed.set()
        closer = threading.Thread(target=close)
        closer.start()
        self.assertFalse(closed.wait(.03))
        release.set()
        closer.join(2)
        self.assertTrue(closed.is_set())
        self.assertFalse(self.media.duration_thread.is_alive())
        self.assertFalse(self.media.duration_priority_thread.is_alive())
        self.assertFalse(self.media.duration_reads)
        self.assertFalse(self.media.duration_queue)
        self.assertEqual(self.library.technical.call_count, 2)

    def test_catalog_revision_change_or_removal_prevents_commit(self):
        original = TinyTag.get
        for clause in ('modified_ns=modified_ns+1', 'available=0'):
            self.catalog.execute('UPDATE tracks SET modified_ns=?,available=1 WHERE id=1', (self.revision,))
            def changed(*args, **kwargs):
                result = original(*args, **kwargs)
                self.catalog.execute('UPDATE tracks SET ' + clause + ' WHERE id=1')
                return result
            with patch('app.sonos_duration.TinyTag.get', side_effect=changed):
                self.assertEqual(self.repair(), {})
            self.assertEqual(self.saved()['duration'], 0)

    def test_file_change_during_read_prevents_commit(self):
        original = TinyTag.get
        def changed(*args, **kwargs):
            result = original(*args, **kwargs)
            os.utime(self.file, ns=(self.revision + 1, self.revision + 1))
            return result
        with patch('app.sonos_duration.TinyTag.get', side_effect=changed):
            self.assertEqual(self.repair(), {})
        self.assertEqual(self.saved()['duration'], 0)

    def test_concurrent_valid_cache_wins_and_pending_transaction_is_not_committed(self):
        original = TinyTag.get
        def saved(*args, **kwargs):
            result = original(*args, **kwargs)
            self.cache(1, 233, modified=self.revision)
            return result
        with patch('app.sonos_duration.TinyTag.get', side_effect=saved):
            self.assertEqual(self.repair()['duration'], 233)
        self.cache(1, 0, modified=self.revision)
        self.catalog.execute('BEGIN')
        try:
            self.assertEqual(self.repair(), {})
            self.assertTrue(self.catalog.in_transaction)
            self.assertEqual(self.saved()['duration'], 0)
        finally:
            self.catalog.rollback()

    def test_invalid_audio_stays_unknown_and_uses_existing_failure_backoff(self):
        self.file.write_bytes(b'not audio')
        os.utime(self.file, ns=(self.revision, self.revision))
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {})
        self.assertEqual(self.media.warm_durations([1], wait_seconds=.75), {})
        self.library.technical.assert_called_once_with(1)
        self.assertEqual(self.saved()['duration'], 0)
