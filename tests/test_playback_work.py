from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import http.client
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

from app.playback_work import PlaybackWork, PlaybackWorkBusy, request_work
from app.manifest_timings import ManifestTimings


class WorkAdmissionTests(unittest.TestCase):
    def hold(self, work, kind, account, entered, release):
        with work.admit(kind, account):
            entered.set()
            release.wait(10)

    def test_one_account_cannot_exhaust_other_accounts_media_capacity(self):
        work = PlaybackWork(media_limit=6, background_limit=3, account_limit=2, account_media_limit=3)
        release = threading.Event()
        with ThreadPoolExecutor(5) as pool:
            gates = [threading.Event() for _ in range(3)]
            futures = [pool.submit(self.hold, work, 'media', 1, gate, release) for gate in gates]
            try:
                for gate in gates: self.assertTrue(gate.wait(3))
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('media', 1): self.fail('Exhausted account admitted')
                with work.admit('media', 2):
                    self.assertEqual(work.media, 4)
                self.assertEqual(work.accounts, {1: 3})
            finally:
                release.set()
                for future in futures: future.result(3)
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_background_limit_reserves_media_and_nested_errors_drain(self):
        work = PlaybackWork(media_limit=6, background_limit=3, account_limit=2, account_media_limit=3)
        release = threading.Event()
        with ThreadPoolExecutor(3) as pool:
            gates = [threading.Event() for _ in range(3)]
            futures = [pool.submit(self.hold, work, 'background', index + 1, gate, release) for index, gate in enumerate(gates)]
            try:
                for gate in gates: self.assertTrue(gate.wait(3))
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('background', 4): self.fail('Bulk budget exceeded')
                with work.admit('media', 4):
                    with self.assertRaises(PlaybackWorkBusy):
                        with work.admit('background', 4): self.fail('Nested work exceeded bulk budget')
                    self.assertEqual(work.accounts[4], 1)
                self.assertNotIn(4, work.accounts)
            finally:
                release.set()
                for future in futures: future.result(3)
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_bind_and_nested_leases_count_once_and_release_on_exception(self):
        work = PlaybackWork()
        with self.assertRaisesRegex(RuntimeError, 'test failure'):
            with work.admit('media'):
                work.bind(1)
                with work.admit('background', 1):
                    work.bind(1)
                    with work.admit('background', 1):
                        self.assertEqual((work.media, work.background), (1, 1))
                        self.assertEqual((work.accounts, work.background_accounts), ({1: 1}, {1: 1}))
                        raise RuntimeError('test failure')
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))
        with self.assertRaises(ValueError):
            with work.admit('background', -1): pass
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_rejected_nested_account_change_cannot_leak_any_quota(self):
        work = PlaybackWork()
        with work.admit('media', 1):
            with self.assertRaisesRegex(ValueError, 'account changed'):
                with work.admit('background', 2): pass
            self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (1, 0, {1: 1}, {}))
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_four_live_listeners_do_not_exhaust_same_account_catalog_or_download_quota(self):
        work = PlaybackWork()
        release = threading.Event()
        entered = [threading.Event() for _ in range(8)]
        def hold(index):
            kind = request_work('GET', '/api/v1/listening/events') if index < 4 else 'background'
            with work.admit(kind):
                work.bind(1); entered[index].set()
                if not release.wait(10): raise AssertionError('Held admission not released')
        with ThreadPoolExecutor(8) as pool:
            futures = [pool.submit(hold, index) for index in range(8)]
            try:
                for gate in entered: self.assertTrue(gate.wait(3))
                self.assertEqual((work.media, work.background), (8, 8))
                self.assertEqual((work.accounts, work.background_accounts), ({1: 4}, {1: 4}))
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('background', 1): self.fail('Ordinary supporting quota exceeded')
                with work.admit('media', 1): self.assertEqual(work.accounts[1], 5)
                with work.admit('background', 2): self.assertEqual(work.background_accounts[2], 1)
            finally:
                release.set()
                for future in futures: future.result(3)
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_event_admission_retains_global_background_reserve_and_cannot_change_class(self):
        work = PlaybackWork(media_limit=6, background_limit=3, account_limit=2, account_media_limit=3)
        release = threading.Event(); entered = [threading.Event() for _ in range(3)]
        def hold(index):
            with work.admit('events', index + 1):
                entered[index].set(); release.wait(10)
        with ThreadPoolExecutor(3) as pool:
            futures = [pool.submit(hold, index) for index in range(3)]
            try:
                for gate in entered: self.assertTrue(gate.wait(3))
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('background', 4): self.fail('Listeners cannot consume the media reserve')
                with work.admit('media', 4): self.assertEqual((work.media, work.background), (4, 3))
            finally:
                release.set()
                for future in futures: future.result(3)
        for outer, inner in [('events', 'media'), ('events', 'background'), ('media', 'events')]:
            with work.admit(outer, 1):
                before = work.media, work.background, dict(work.accounts), dict(work.background_accounts)
                with self.assertRaisesRegex(ValueError, 'Work class changed'):
                    with work.admit(inner, 1): self.fail('Nested listener classification changed')
                self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), before)
                with self.assertRaisesRegex(ValueError, 'Work account changed'): work.bind(2)
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))

    def test_mixed_live_bulk_and_metadata_work_preserves_current_capacity(self):
        work = PlaybackWork(); release = threading.Event()
        entered = [threading.Event() for _ in range(10)]
        def hold(index):
            kind = 'events' if index < 4 else 'background' if index < 8 else 'metadata'
            with work.admit(kind):
                work.bind(1); entered[index].set(); release.wait(10)
        with ThreadPoolExecutor(10) as pool:
            jobs = [pool.submit(hold, index) for index in range(10)]
            try:
                for gate in entered: self.assertTrue(gate.wait(3))
                self.assertEqual((work.media, work.background, work.metadata), (10, 8, 2))
                self.assertEqual((work.accounts, work.background_accounts, work.metadata_accounts), ({1: 6}, {1: 4}, {1: 2}))
                for kind in ('background', 'metadata'):
                    with self.assertRaises(PlaybackWorkBusy):
                        with work.admit(kind, 1): self.fail('Combined account support reserve exceeded')
                with work.admit('media', 1): self.assertEqual(work.accounts[1], 7)
                with work.admit('metadata', 2): self.assertEqual(work.metadata_accounts[2], 1)
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual((work.media, work.background, work.metadata, work.accounts, work.background_accounts, work.metadata_accounts), (0, 0, 0, {}, {}, {}))

    def test_metadata_lane_global_bounds_nested_guards_and_small_legacy_configuration(self):
        work = PlaybackWork(); release = threading.Event()
        entered = [threading.Event() for _ in range(16)]
        def hold(index):
            uid = index // 4 + 1 if index < 12 else (index - 12) // 2 + 1
            with work.admit('background' if index < 12 else 'metadata', uid):
                entered[index].set(); release.wait(10)
        with ThreadPoolExecutor(16) as pool:
            jobs = [pool.submit(hold, index) for index in range(16)]
            try:
                for gate in entered: self.assertTrue(gate.wait(3))
                self.assertEqual((work.media, work.background, work.metadata), (16, 12, 4))
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('metadata', 4): self.fail('Metadata global cap exceeded')
                with work.admit('media', 4): self.assertEqual(work.media, 17)
            finally:
                release.set()
                for job in jobs: job.result(3)
        for outer, inner in [('metadata', 'background'), ('media', 'metadata'), ('events', 'metadata')]:
            with work.admit(outer, 1):
                with self.assertRaisesRegex(ValueError, 'Work class changed'):
                    with work.admit(inner, 1): self.fail('Nested class changed')
        small = PlaybackWork(media_limit=3, background_limit=2, account_limit=1, account_media_limit=2)
        with small.admit('metadata', 1): self.assertEqual((small.media, small.background, small.metadata), (1, 1, 0))
        self.assertEqual((work.media, work.background, work.metadata, work.accounts, work.background_accounts, work.metadata_accounts), (0, 0, 0, {}, {}, {}))

    def test_only_fixed_server_routes_are_control_and_prefetch_cannot_promote(self):
        self.assertIsNone(request_work('POST', '/api/v1/native/playback'))
        self.assertIsNone(request_work('POST', '/api/v1/native/playback/manifest'))
        self.assertEqual(request_work('GET', '/api/v1/listening/events'), 'events')
        self.assertEqual(request_work('POST', '/api/v1/listening/events'), 'background')
        self.assertEqual(request_work('GET', '/api/v1/listening/events/other'), 'background')
        self.assertEqual(request_work('GET', '/api/v1/native/catalog'), 'metadata')
        self.assertEqual(request_work('GET', '/api/v1/tracks/12'), 'metadata')
        self.assertEqual(request_work('GET', '/api/v1/tracks/12/stream'), 'background')
        self.assertEqual(request_work('GET', '/api/v1/tracks/private'), 'background')
        self.assertEqual(request_work('POST', '/api/v1/native/catalog'), 'background')
        self.assertEqual(request_work('GET', '/api/v1/discover/charts'), 'background')
        self.assertEqual(request_work('GET', '/api/v1/stream/1'), 'media')


class ManifestTimingTests(unittest.TestCase):
    def test_live_blocked_stage_and_completed_snapshot_are_bounded_and_sanitized(self):
        clock = [10.0]
        timings = ManifestTimings(clock=lambda: clock[0], wall=lambda: 1000, capacity=2)
        with timings.request(True, queue_ms=50) as trace:
            clock[0] = 10.25
            trace.mark('lookup')
            clock[0] = 13
            active = timings.snapshot()['active'][0]
            self.assertEqual((active['stage'], active['elapsed_ms'], active['queue_ms']), ('lookup', 3000, 50))
            self.assertEqual(active['stages_ms']['lookup'], 2750)
            with self.assertRaises(ValueError): trace.mark('private-path-token')
        for _ in range(5):
            with timings.request(False): pass
        report = timings.snapshot()
        self.assertEqual((len(report['active']), len(report['recent'])), (0, 2))
        self.assertNotIn('private', json.dumps(report))
        self.assertNotIn('account', json.dumps(report))
        self.assertNotIn('request', json.dumps(report))
        self.assertNotIn('at', timings.health())
        self.assertNotIn('stages_ms', json.dumps(timings.health()))

    def test_failed_trace_does_not_disappear_or_mask_original_error(self):
        timings = ManifestTimings()
        with self.assertRaisesRegex(OSError, 'unexported sensitive text'):
            with timings.request(True) as trace:
                trace.mark('mime')
                raise OSError('unexported sensitive text')
        report = timings.snapshot()
        self.assertEqual(report['recent'][-1]['outcome'], 'failed')
        self.assertNotIn('sensitive', json.dumps(report))

    def test_private_persistence_failure_preserves_last_valid_file(self):
        with tempfile.TemporaryDirectory() as directory:
            timings = ManifestTimings()
            timings.directory = Path(directory)
            with timings.request(True): pass
            timings._persist_once()
            file = Path(directory) / 'native-manifests.json'
            original = file.read_bytes()
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)
            with timings.request(False): pass
            with patch('app.manifest_timings.os.replace', side_effect=OSError('private path omitted')):
                timings._persist_once()
            self.assertEqual(file.read_bytes(), original)
            self.assertEqual(timings.health()['storage'], 'failed')
            self.assertEqual(list(Path(directory).glob('*.tmp')), [])

    def test_blocked_private_writer_cannot_block_new_manifest_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            timings = ManifestTimings()
            timings.directory = Path(directory)
            with timings.request(True): pass
            entered, release = threading.Event(), threading.Event()
            import os
            replace = os.replace
            def held(*args):
                entered.set()
                if not release.wait(5): raise AssertionError('Writer gate not released')
                return replace(*args)
            with patch('app.manifest_timings.os.replace', side_effect=held), ThreadPoolExecutor(1) as pool:
                writer = pool.submit(timings._persist_once)
                try:
                    self.assertTrue(entered.wait(3))
                    with timings.request(True) as trace: trace.mark('lookup')
                    self.assertEqual(len(timings.snapshot()['recent']), 2)
                    self.assertFalse(release.is_set())
                finally:
                    release.set(); writer.result(3)


class PriorityHTTPTests(unittest.TestCase):
    def setUp(self):
        from app.server import ArrifyHTTPServer
        import test_native_media as fixture
        self.fixture = fixture.NativeMediaHTTPTests
        # Use the actual deployed admission/executor class, rather than the
        # fixture's otherwise unbounded ThreadingHTTPServer.
        with patch('test_party_http.ThreadingHTTPServer', ArrifyHTTPServer):
            self.fixture.setUp(self)

    def tearDown(self): self.fixture.tearDown(self)

    def cmd(self, *args, **kwargs):
        from test_stream_grants_http import StreamGrantHTTPTests
        return StreamGrantHTTPTests.cmd(self, *args, **kwargs)

    def call(self, *args, **kwargs):
        from test_party_http import PartyHTTPTests
        return PartyHTTPTests.call(self, *args, **kwargs)

    def request(self, path, token=None, data=None, **headers):
        connection = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        if token: headers['Authorization'] = 'Bearer ' + token
        if data is not None: headers['Content-Type'] = 'application/json'
        try:
            connection.request('POST' if data is not None else 'GET', path,
                               body=json.dumps(data) if data is not None else None, headers=headers)
            response = connection.getresponse()
            return response.status, response.read(), dict(response.getheaders())
        finally:
            connection.close()

    def test_prefetch_limit_logs_exact_endpoint_but_keeps_current_playback_available(self):
        from app.work_deferrals import WorkDeferralLog
        status, raw, _ = self.request('/api/v1/native/playback/manifest', self.pair['access_token'],
            {'device_id': 'a' * 32, 'owner_epoch': self.state['listening']['epoch'], 'current_only': True})
        self.assertEqual(status, 200)
        url = json.loads(raw)['items'][0]['url']
        work, release, messages = self.s.playback_work, threading.Event(), []
        gates = [threading.Event() for _ in range(work.background_limit)]
        def hold(gate):
            with work.admit('background', 1):
                gate.set()
                if not release.wait(10): raise AssertionError('Background test not released')
        logger = WorkDeferralLog(emit=lambda fmt, *args: messages.append(fmt % args))
        with patch('app.server.work_deferrals', logger), patch('app.native_media.work_deferrals', logger), ThreadPoolExecutor(work.background_limit) as pool:
            jobs = [pool.submit(hold, gate) for gate in gates]
            try:
                for gate in gates: self.assertTrue(gate.wait(3))
                status, _, headers = self.request(url, **{'X-Arrify-Work': 'prefetch'})
                self.assertEqual(status, 503)
                self.assertEqual(headers['Retry-After'], '1')
                self.assertEqual(headers['X-Arrify-Deferred'], 'playback-priority')
                self.assertEqual(len(messages), 1)
                self.assertIn('endpoint=/api/v1/stream/:id', messages[0])
                self.assertIn('reason=global_background active=20 limit=20', messages[0])
                self.assertNotIn('grant=', messages[0])
                media = self.s.native_media
                self.assertEqual(media.prepare(str(self.audio), 'aac', account=1), 'preparing')
                job = media.jobs[str(self.s.render_cache.target(str(self.audio), 'aac', 0))]
                with self.assertRaises(PlaybackWorkBusy): job['future'].result(3)
                self.assertEqual(len(messages), 2)
                self.assertIn('operation=rendition reason=global_background active=20 limit=20', messages[-1])
                self.assertIn('status=deferred', messages[-1])
                with patch.object(logger, 'emit', side_effect=OSError('sink unavailable')):
                    self.assertEqual(self.request(url, **{'X-Arrify-Work': 'prefetch'})[0], 503)
                self.assertEqual(self.request(url)[0], 200)
                self.assertEqual(self.request('/api/v1/native/playback', self.pair['access_token'])[0], 200)
                self.assertFalse(release.is_set())
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual(self.request(url, **{'X-Arrify-Work': 'prefetch'})[0], 200)

    def test_held_speculative_manifests_leave_authenticated_play_and_current_stream_capacity(self):
        from app.search import Search
        self.s.library.index_lock = threading.RLock()
        self.s.library.search = Search(list(self.s.library.tracks.values()), [], [])
        accounts = [(self.pair, 'a' * 32, self.state['listening']['epoch'])]
        for index in range(2):
            name = 'listener' + str(index)
            self.a.register(name, 'a-strong-password', email=name + '@example.invalid')
            self.a.approve(name)
            uid = self.a.db.execute('SELECT id FROM users WHERE username=?', (name,)).fetchone()[0]
            device = chr(ord('b') + index) * 32
            state = self.s.listening.command(uid, {'action': 'play', 'ids': [1, 2, 3],
                'device_id': device, 'owner_epoch': 0, 'expected_revision': 0})
            pair = self.auth.login({'username': name, 'password': 'a-strong-password', 'device_name': 'fixture'})
            accounts.append((pair, device, state['listening']['epoch']))
        release, entered = threading.Event(), threading.Event()
        counter, lock = [0], threading.Lock()
        budget=self.s.playback_work.background_limit
        offered=budget*2
        original = self.s.library.music._track_file

        def held(track):
            if track == 2:
                with lock:
                    counter[0] += 1
                    if counter[0] == budget: entered.set()
                if not release.wait(12): raise AssertionError('Held background work not released')
            return original(track)

        def speculative(index):
            pair, device, epoch = accounts[index % len(accounts)]
            return self.request('/api/v1/native/playback/manifest', pair['access_token'],
                                {'device_id': device, 'owner_epoch': epoch})

        with patch.object(self.s.library.music, '_track_file', side_effect=held), ThreadPoolExecutor(offered) as pool:
            futures = [pool.submit(speculative, index) for index in range(offered)]
            try:
                self.assertTrue(entered.wait(5), 'Fill the complete supporting-work allowance')
                self.assertEqual(self.request('/api/v1/native/catalog', self.pair['access_token'])[0], 200)
                self.assertEqual(self.request('/api/v1/native/favorites', self.pair['access_token'])[0], 200)
                status, _, _ = self.request('/api/v1/native/playback', self.pair['access_token'])
                self.assertEqual(status, 200)
                status, raw, _ = self.request('/api/v1/native/playback/manifest', self.pair['access_token'],
                    {'device_id': 'a' * 32, 'owner_epoch': self.state['listening']['epoch'], 'current_only': True})
                self.assertEqual(status, 200)
                current = json.loads(raw)
                self.assertEqual(current['queue_track_ids'], [1])
                status, body, _ = self.request(current['items'][0]['url'])
                self.assertEqual((status, body), (200, self.audio.read_bytes()))
                self.assertFalse(release.is_set(), 'Playback must finish before future-file work is released')
                self.assertEqual(self.request('/api/v1/native/playback')[0], 401)
                self.assertEqual(self.request('/api/v1/native/playback/manifest', self.pair['access_token'],
                    {'device_id': 'wrong', 'owner_epoch': self.state['listening']['epoch'], 'current_only': True})[0], 409)
            finally:
                release.set()
                results = [future.result(8) for future in futures]
        self.assertEqual(sum(result[0] == 200 for result in results), budget)
        self.assertEqual(sum(result[0] == 503 for result in results), offered-budget)
        for status, _, headers in results:
            if status == 503: self.assertEqual(headers['X-Arrify-Deferred'], 'playback-priority')
        self.assertEqual((self.s.playback_work.media, self.s.playback_work.background), (0, 0))

    def test_current_native_render_does_not_wait_for_another_future_render(self):
        from app.render_cache import RenderBusy
        background = Path(self.tmp.name) / 'future.wav'
        current = Path(self.tmp.name) / 'current.wav'
        background.write_bytes(b'future fixture')
        current.write_bytes(b'current fixture')
        release, entered, current_done = threading.Event(), threading.Event(), threading.Event()
        counters, lock = [0, 0], threading.Lock()
        calls = []
        def render(filename, profile, gain, slots):
            if not slots.acquire(blocking=False): raise RenderBusy()
            try:
                with lock:
                    counters[0] += 1; counters[1] = max(counters[1], counters[0]); calls.append(filename)
                if filename == str(background):
                    entered.set()
                    if not release.wait(8): raise AssertionError('Render gate not released')
                self.s.render_cache.target(filename, profile, gain).write_bytes(b'ready rendition')
                if filename == str(current): current_done.set()
            finally:
                with lock: counters[0] -= 1
                slots.release()
        media = self.s.native_media
        with patch.object(self.s.render_cache, 'render', side_effect=render):
            try:
                self.assertEqual(media.prepare(str(background), 'aac', account=1), 'preparing')
                self.assertTrue(entered.wait(3))
                self.assertEqual(media.prepare(str(background), 'aac', current=True, account=1), 'preparing')
                self.assertEqual(media.prepare(str(current), 'aac', current=True, account=2), 'preparing')
                self.assertTrue(current_done.wait(3), 'The current rendition needs its reserved lane')
                self.assertFalse(release.is_set())
                self.assertEqual(media.prepare(str(current), 'aac', current=True, account=2), 'ready')
                self.assertEqual(calls.count(str(background)), 1, 'The same in-flight rendition must remain coalesced')
                self.assertLessEqual(counters[1], 2, 'Both lanes still share the existing transcode budget')
            finally:
                release.set()
                media.pool.shutdown(wait=True)
                media.current_pool.shutdown(wait=True)

    def test_worker_queue_timing_and_public_health_omit_detailed_activity(self):
        status, raw, _ = self.request('/api/v1/native/playback/manifest', self.pair['access_token'],
            {'device_id': 'a' * 32, 'owner_epoch': self.state['listening']['epoch'], 'current_only': True})
        self.assertEqual(status, 200)
        record = self.s.native_media.timings.snapshot()['recent'][-1]
        self.assertGreaterEqual(record['queue_ms'], 0)
        self.assertIn('lookup', record['stages_ms'])
        public = self.s.native_media.timings.health()
        self.assertEqual(public['recent'], 1)
        self.assertTrue(set(public).isdisjoint({'at', 'current_only', 'stages_ms', 'request'}))

class AudiobookPriorityHTTPTests(unittest.TestCase):
    def setUp(self):
        from test_audiobooks import AudiobookHTTPTests
        from app.server import ArrifyHTTPServer
        self.http_fixture = AudiobookHTTPTests
        with patch('test_audiobooks.ThreadingHTTPServer', ArrifyHTTPServer):
            self.http_fixture.setUp(self)
        self.server.playback_work = PlaybackWork(media_limit=4, background_limit=1,
                                                 account_limit=1, account_media_limit=2)

    def tearDown(self): self.http_fixture.tearDown(self)

    def call(self, *args, **kwargs): return self.http_fixture.call(self, *args, **kwargs)
    def play(self, *args, **kwargs): return self.http_fixture.play(self, *args, **kwargs)

    def test_verified_book_download_yields_without_blocking_current_book_or_extending_authority(self):
        download = self.books.download(1, {'book_id': 'book-one'}, self.token, 'web')
        current = self.play()
        download_url = download['book']['parts'][0]['url']
        current_url = current['book']['parts'][0]['url']
        entered, release = threading.Event(), threading.Event()
        work = self.server.playback_work
        def background():
            with work.admit('background', 1):
                entered.set()
                if not release.wait(8): raise AssertionError('Held download admission not released')
        with ThreadPoolExecutor(1) as pool:
            held = pool.submit(background)
            try:
                self.assertTrue(entered.wait(3))
                status, _, headers = self.call(download_url, authenticated=False)
                self.assertEqual(status, 503)
                self.assertEqual(headers['X-Arrify-Deferred'], 'playback-priority')
                status, body, _ = self.call(current_url, authenticated=False, headers={'Range': 'bytes=0-1'})
                self.assertEqual((status, body), (206, self.fixture.audio[:2]))
                self.assertEqual(self.call('/api/v1/audiobooks/stream/' + 'z' * 43 + '/0', authenticated=False)[0], 403)
            finally:
                release.set(); held.result(3)
        self.assertEqual((work.media, work.background, work.accounts, work.background_accounts), (0, 0, {}, {}))
        self.a.db.execute('DELETE FROM sessions WHERE digest=?', (self.a.digest(self.token),))
        self.assertEqual(self.call(current_url, authenticated=False)[0], 403)
        self.assertEqual(self.call(download_url, authenticated=False)[0], 403)
