import http.client
import base64
import json
import os
from pathlib import Path
import threading
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import parse_qs, urlparse
import test_stream_grants_http as fixtures
import test_native_http as contract_test
from app.search import Search

CONTRACT = json.loads((Path(__file__).resolve().parents[1] / 'contracts/native-playback.openapi.json').read_text())
from app.native_auth import NativeSessions
from app.native_media import NativeMedia
from app.render_cache import RenderCache, RenderBusy


class NativeMediaHTTPTests(unittest.TestCase):
    cmd = fixtures.StreamGrantHTTPTests.cmd
    call = fixtures.StreamGrantHTTPTests.call
    raw = fixtures.StreamGrantHTTPTests.raw

    def test_stable_revision_opt_in_preserves_legacy_contract_and_survives_inode_churn(self):
        _, legacy = self.manifest()
        status, stable = self.manifest(stable_source_revisions=True)
        self.assertEqual(status, 200)
        old, new = legacy['items'][0], stable['items'][0]
        self.assertEqual(new['legacy_source_revision'], old['source_revision'])
        self.assertNotEqual(new['source_revision'], old['source_revision'])
        # The source file has unchanged version metadata, but a network share
        # now reports a different legacy inode fingerprint.
        with patch('app.native_media.source_revision', return_value='0'*64):
            self.assertEqual(self.raw(new['url'])[0], 200)
            self.assertEqual(self.raw(old['url'])[0], 403)

    def test_stable_revision_still_rejects_source_replacement_and_owner_change(self):
        _, manifest = self.manifest(stable_source_revisions=True)
        old = manifest['items'][0]
        stat = self.audio.stat()
        replacement = self.audio.with_suffix('.new'); replacement.write_bytes(b'x'*stat.st_size)
        os.utime(replacement, ns=(stat.st_atime_ns, stat.st_mtime_ns)); replacement.replace(self.audio)
        self.assertEqual(self.raw(old['url'])[0], 403)
        _, fresh = self.manifest(stable_source_revisions=True)
        self.assertNotEqual(old['source_revision'], fresh['items'][0]['source_revision'])
        self.assertEqual(self.raw(fresh['items'][0]['url'])[0], 200)
        self.cmd('takeover', device_id='b'*32)
        self.assertEqual(self.raw(fresh['items'][0]['url'])[0], 403)

    def test_stable_revision_hint_requires_boolean(self):
        for value in (None, 1, 'true'):
            with self.subTest(value=value):
                self.assertEqual(self.manifest(stable_source_revisions=value)[0], 400)

    def setUp(self):
        fixtures.StreamGrantHTTPTests.setUp(self)
        self.s.render_cache = RenderCache(self.tmp.name)
        self.s.transcodes = threading.BoundedSemaphore(2)
        self.s.native_media = NativeMedia(self.s)
        self.auth = NativeSessions(self.a)
        self.pair = self.auth.login({'username':'partyhost','password':'a-strong-password','device_name':'iPhone'})

    def tearDown(self):
        self.s.native_media.close()
        fixtures.StreamGrantHTTPTests.tearDown(self)

    def test_cached_play_http_contract_and_duplicate_do_not_renew_remote_presence(self):
        import uuid
        before = self.s.listening.load(self.uid); d = self.s.listening.session(before)
        data = dict(action='play', device_id='a'*32, cached_transition_id=str(uuid.uuid4()),
                    ids=[3,2,1], cached_prefix_ids=[3,2,1], owner_epoch=d['epoch'],
                    expected_revision=d['revision'], expected_current=before['current'],
                    expected_intent=d['intent'], expected_play_id=d['play_id'])
        acquired = []
        self.s.live_activities = SimpleNamespace(local_presence=SimpleNamespace(acquired=lambda *args: acquired.append(args)))
        replies = []
        for _ in range(2):
            c = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
            try:
                c.request('POST', '/api/v1/native/playback', json.dumps(data),
                          {'Content-Type':'application/json', 'Authorization':'Bearer '+self.pair['access_token']})
                r = c.getresponse(); body = json.loads(r.read())
                self.assertEqual(r.status, 200)
                with patch.object(contract_test, 'CONTRACT', CONTRACT):
                    contract_test.validate(self, body, {'$ref':'#/components/schemas/Playback'})
                self.assertNotIn('fingerprint', json.dumps(body)); replies.append(body)
            finally: c.close()
        self.assertEqual(replies[0]['cached_playback_receipt'], replies[1]['cached_playback_receipt'])
        self.assertEqual(replies[0]['queue_revision'], d['revision']+1)
        self.assertFalse(acquired, 'Selecting cached music must not acquire or renew extension grants')

    def test_cached_play_expiry_during_source_work_returns_refreshable_401_without_commit(self):
        import uuid
        from app.native_playback import _prepare_cached_selection
        before = self.s.listening.load(self.uid); d = self.s.listening.session(before)
        data = dict(action='play', device_id='a'*32, cached_transition_id=str(uuid.uuid4()),
                    ids=[3,2,1], cached_prefix_ids=[3,2,1], owner_epoch=d['epoch'],
                    expected_revision=d['revision'], expected_current=before['current'],
                    expected_intent=d['intent'], expected_play_id=d['play_id'])
        def expire(*args):
            result = _prepare_cached_selection(*args)
            self.a.db.execute('UPDATE sessions SET expires=0 WHERE digest=?',
                              (self.a.digest(self.pair['access_token']),))
            return result
        with patch('app.native_playback._prepare_cached_selection', side_effect=expire):
            c = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
            try:
                c.request('POST', '/api/v1/native/playback', json.dumps(data),
                          {'Content-Type':'application/json', 'Authorization':'Bearer '+self.pair['access_token']})
                r = c.getresponse(); body = json.loads(r.read())
                self.assertEqual(r.status, 401); self.assertEqual(body['error']['code'], 'unauthenticated')
            finally: c.close()
        self.assertEqual(self.s.listening.load(self.uid), before)
        self.assertTrue(self.auth.refresh(self.pair['refresh_token'])['access_token'])

    def test_manifest_records_lookup_substages_without_changing_lookup_contract(self):
        from app.catalog_lookup import mark_lookup_stage
        self.cmd('play', ids=[1])
        original = self.s.library.music._track_file

        def observed_lookup(track_id):
            for stage in ('lookup-lock', 'lookup-query', 'lookup-sources',
                          'lookup-path', 'lookup-stat', 'lookup-exclusions'):
                mark_lookup_stage(stage)
            return original(track_id)

        with patch.object(self.s.library.music, '_track_file', side_effect=observed_lookup):
            status, manifest = self.manifest(current_only=True)
        self.assertEqual(status, 200)
        self.assertEqual(manifest['items'][0]['state'], 'ready')
        result = self.s.native_media.timings.snapshot()['recent'][-1]
        for stage in ('lookup-lock', 'lookup-query', 'lookup-sources',
                      'lookup-path', 'lookup-stat', 'lookup-exclusions'):
            self.assertIn(stage, result['lookup_stages_ms'])
        self.assertIn('lookup', result['stages_ms'])
        self.assertNotIn('stages_ms', self.s.native_media.timings.health())

    def test_current_only_manifest_does_not_inspect_upcoming_files(self):
        self.cmd('play', ids=[1, 2, 3, 4])
        original = self.s.library.music._track_file
        inspected = []

        def current_file_only(track_id):
            inspected.append(track_id)
            if track_id != 1:
                raise AssertionError('An unavailable future file must not gate the current song')
            return original(track_id)

        with patch.object(self.s.library.music, '_track_file', side_effect=current_file_only):
            status, manifest = self.manifest(current_only=True)
        self.assertEqual(status, 200)
        self.assertEqual(inspected, [1])
        self.assertEqual([item['track_id'] for item in manifest['items']], [1])
        self.assertEqual(manifest['queue_track_ids'], [1])
        url = manifest['items'][0]['url']
        self.assertEqual(self.raw(url)[0], 200)
        self.assertEqual(self.raw(url.replace('/stream/1?', '/stream/2?'))[0], 403)
        self.cmd('takeover', device_id='b' * 32)
        self.assertEqual(self.raw(url)[0], 403)

    def test_held_future_file_does_not_block_current_start_for_either_account(self):
        self.cmd('play', ids=[1, 2, 3, 4])
        self.a.register('secondlistener', 'a-strong-password', email='second@example.invalid')
        self.a.approve('secondlistener')
        other_uid = self.a.db.execute("SELECT id FROM users WHERE username='secondlistener'").fetchone()[0]
        other = self.s.listening.command(other_uid, {'action': 'play', 'ids': [3, 4],
            'device_id': 'b' * 32, 'device_name': 'iPad', 'owner_epoch': 0, 'expected_revision': 0})
        other_pair = self.auth.login({'username': 'secondlistener', 'password': 'a-strong-password', 'device_name': 'iPad'})
        entered, release = threading.Event(), threading.Event()
        original = self.s.library.music._track_file
        results, errors = [], []

        def held_future(track_id):
            if track_id == 2:
                entered.set()
                if not release.wait(15):
                    raise AssertionError('Test future-file gate was never released')
            return original(track_id)

        def request_future():
            try:
                results.append(self.manifest())
            except BaseException as error:
                errors.append(error)

        with patch.object(self.s.library.music, '_track_file', side_effect=held_future):
            worker = threading.Thread(target=request_future)
            worker.start()
            try:
                self.assertTrue(entered.wait(3), 'Ordinary lookahead must reach the held future file')
                code, current = self.manifest(current_only=True)
                self.assertEqual((code, current['queue_track_ids']), (200, [1]))
                code, second = self.manifest(current_only=True, token=other_pair['access_token'],
                    device_id='b' * 32, owner_epoch=other['listening']['epoch'])
                self.assertEqual((code, second['queue_track_ids']), (200, [3]))
                self.assertFalse(release.is_set(), 'Both starts must complete before future work is released')
                self.assertTrue(worker.is_alive())
                # The signed links remain account/output scoped while the other
                # account and a slow speculative request share the same server.
                self.assertEqual(self.raw(current['items'][0]['url'])[0], 200)
                self.assertEqual(self.raw(second['items'][0]['url'])[0], 200)
                self.assertEqual(self.raw(current['items'][0]['url'].replace('device_id='+'a'*32, 'device_id='+'b'*32))[0], 403)
            finally:
                release.set()
                worker.join(6)
        self.assertFalse(worker.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(results[0][0], 200)

    def test_current_only_hint_preserves_default_window_and_rejects_invalid_types(self):
        self.cmd('play', ids=[1, 2, 3, 4])
        for value in [1, 'true', None]:
            with self.subTest(value=value):
                self.assertEqual(self.manifest(current_only=value)[0], 400)
        for data in [{}, {'current_only': False}]:
            status, manifest = self.manifest(**data)
            self.assertEqual(status, 200)
            self.assertEqual(manifest['queue_track_ids'], [1, 2, 3, 4])
            self.assertEqual([item['track_id'] for item in manifest['items']], [1, 2, 3, 4])

    def test_manifest_includes_current_and_three_upcoming_and_revokes_removed(self):
        self.cmd('play',ids=[1,2,3,4])
        status, manifest=self.manifest()
        self.assertEqual(status,200)
        self.assertEqual([i['track_id'] for i in manifest['items']],[1,2,3,4])
        self.assertEqual([i['track']['id'] for i in manifest['items']], [1,2,3,4])
        self.assertTrue(all('title' in i['track'] for i in manifest['items']))
        fourth=manifest['items'][3]['url']
        self.assertEqual(self.raw(fourth)[0],200)
        self.cmd('remove',index=2)
        self.assertEqual(self.raw(fourth)[0],403)

    def test_expanded_window_is_bounded_queue_scoped_and_revoked_when_removed(self):
        self.lib.tracks.update({i: {'id': i, 'title': 'Fixture', 'artist': '', 'album': ''} for i in range(30, 71)})
        self.cmd('play', ids=list(range(1, 71)))
        code, manifest = self.manifest(window_count=64)
        self.assertEqual(code, 200)
        self.assertEqual(manifest['window_count'], 64)
        self.assertEqual([x['track_id'] for x in manifest['items']], list(range(1, 65)))
        self.assertEqual(manifest['queue_track_ids'], list(range(1, 65)))
        last = manifest['items'][-1]['url']
        self.assertEqual(self.raw(last)[0], 200)
        self.assertEqual(self.raw(last.replace('/stream/64', '/stream/65'))[0], 403)
        self.cmd('remove', index=62)
        self.assertEqual(self.raw(last)[0], 403)
        # Expanding a preparation window never changes what is currently playing.
        self.assertEqual(self.state['current'], 1)

    def test_legacy_grant_cannot_be_widened_by_request_parameters(self):
        self.cmd('play', ids=[1, 2, 3, 4, 5, 6, 7])
        _, legacy = self.manifest()
        _, expanded = self.manifest(window_count=7)
        old = legacy['items'][3]['url']
        new = expanded['items'][3]['url']
        token = parse_qs(urlparse(old).query)['native_grant'][0]
        body = token.split('.')[0]
        self.assertNotIn('w', json.loads(base64.urlsafe_b64decode(body + '=' * (-len(body) % 4))))
        self.cmd('reorder', **{'from': 2, 'to': 4})
        self.assertEqual(self.raw(old + '&window_count=64')[0], 403)
        self.assertEqual(self.raw(new)[0], 200)
        # The extended grant remains bound to this owner and existing family.
        self.cmd('takeover', device_id='b' * 32)
        self.assertEqual(self.raw(new)[0], 403)

    def test_expanded_window_rejects_invalid_bounds_and_deduplicates_assets(self):
        for value in [0, 3, 65, -1, True, 4.0, '64', None]:
            with self.subTest(window_count=value):
                self.assertEqual(self.manifest(window_count=value)[0], 400)
        self.cmd('play', ids=[1, 2, 2, 3, 4, 5])
        _, legacy = self.manifest()
        self.assertEqual(legacy['window_count'], 4)
        self.assertEqual([x['track_id'] for x in legacy['items']], [1, 2, 3])
        self.assertEqual(legacy['queue_track_ids'], [1, 2, 2, 3])
        _, expanded = self.manifest(window_count=6)
        self.assertEqual([x['track_id'] for x in expanded['items']], [1, 2, 3, 4, 5])
        self.assertEqual(expanded['queue_track_ids'], [1, 2, 2, 3, 4, 5])

    def test_expanded_grant_scope_is_signed_and_rechecks_account_and_source(self):
        from urllib.parse import urlencode
        self.cmd('play', ids=[1, 2, 3, 4, 5])
        _, manifest = self.manifest(window_count=5)
        url = manifest['items'][-1]['url']
        query = parse_qs(urlparse(url).query)
        body, signature = query['native_grant'][0].split('.')
        claims = json.loads(base64.urlsafe_b64decode(body + '=' * (-len(body) % 4)))
        self.assertEqual(claims['w'], 5)
        claims['w'] = 64
        query['native_grant'] = [NativeMedia.encode(json.dumps(claims).encode()) + '.' + signature]
        tampered = urlparse(url).path + '?' + urlencode({k: v[0] for k, v in query.items()})
        self.assertEqual(self.raw(tampered)[0], 403)
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=1')
        self.assertEqual(self.raw(url)[0], 403)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=1')
        self.assertEqual(self.raw(url)[0], 200)
        self.audio.write_bytes(b'replaced-media')
        self.assertEqual(self.raw(url)[0], 403)

    def manifest(self, profile='original', token=None, **data):
        c = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        body = {'device_id':'a'*32,'owner_epoch':self.state['listening']['epoch'],'profile':profile, **data}
        c.request('POST', '/api/v1/native/playback/manifest', json.dumps(body),
                  {'Content-Type':'application/json','Authorization':'Bearer '+(token or self.pair['access_token'])})
        r = c.getresponse(); result = r.status, json.loads(r.read()); c.close()
        with patch.object(contract_test, 'CONTRACT', CONTRACT):
            contract_test.validate(self, result[1], {'$ref':'#/components/schemas/'+('Manifest' if result[0] == 200 else 'Error')})
        return result

    def test_manifest_and_queue_keep_release_year_separate_from_title(self):
        from app.native_playback import queue_page
        self.lib.tracks[1]['release_year'] = 1985
        self.lib.tracks[2]['release_year'] = 1986
        self.lib.music._track_file = lambda tid: ({'mime_type': 'audio/mpeg', 'year': '2020',
                                                   'title': f'Song {tid}'}, str(self.audio))
        status, manifest = self.manifest()
        self.assertEqual(status, 200)
        current, _, unknown = [item['track'] for item in manifest['items']]
        self.assertEqual((current['title'], current['release_year']), ('Song 1', 1985))
        self.assertNotIn('release_year', unknown)
        queued = queue_page(self.s.listening, self.uid, '/queue')['items']
        self.assertEqual(queued[0]['track']['release_year'], 1986)
        self.assertNotIn('release_year', queued[1]['track'])
        self.assertEqual(self.s.parties.track(1)['release_year'], 1985)
        self.assertEqual(self.s.parties.track(1)['title'], 'Song 1')

    def test_native_window_get_head_range_and_no_broader_privilege(self):
        status, manifest = self.manifest()
        self.assertEqual(status, 200)
        self.assertEqual([i['track_id'] for i in manifest['items']], [1,2,3])
        for item in manifest['items']:
            self.assertEqual(self.raw(item['url'])[0], 200)
            self.assertEqual(self.raw(item['url'], 'HEAD')[0], 200)
        url = manifest['items'][0]['url']
        status, body, headers = self.raw(url, Range='bytes=3-8')
        self.assertEqual((status, body), (206, self.audio.read_bytes()[3:9]))
        self.assertEqual(self.raw(url, Range='bytes=999-')[0], 416)
        self.assertEqual(self.raw(url, Range='bytes=3-', **{'If-Range':'"old"'})[0], 200)
        self.assertEqual(self.raw(url.replace('/stream/1','/stream/4'))[0], 403)
        self.assertEqual(self.raw(url.replace('profile=original','profile=mp3'))[0], 403)
        self.assertEqual(self.raw(url.replace('level=off','level=track'))[0], 403)
        self.assertEqual(self.raw(url+'&profile=original')[0], 403)
        grant = parse_qs(urlparse(url).query)['native_grant'][0]
        self.assertEqual(self.raw('/api/v1/me', Authorization='Bearer '+grant)[0], 403)
        self.assertEqual(self.raw(url.replace('/stream/1','/artwork/1'))[0], 403)

    def test_mislabeled_mp3_manifest_stream_and_cache_metadata_agree(self):
        # Actual playable MP3, deliberately imported under an MP4 filename/type.
        sample = Path(__file__).resolve().parents[1] / 'tools/media-probe/silence.mp3.base64'
        self.audio = Path(self.tmp.name) / 'incorrect.m4a'
        self.audio.write_bytes(base64.b64decode(sample.read_text()))
        self.lib.music = SimpleNamespace(_track_file=lambda tid: ({'mime_type':'audio/mp4'}, str(self.audio)))
        status, manifest = self.manifest()
        self.assertEqual(status, 200)
        item = manifest['items'][0]
        self.assertEqual(item['mime_type'], 'audio/mpeg')
        self.assertEqual(item['size_bytes'], self.audio.stat().st_size)
        for method, headers, expected in [('GET', {}, 200), ('HEAD', {}, 200), ('GET', {'Range':'bytes=0-1'}, 206)]:
            status, body, response = self.raw(item['url'], method, **headers)
            self.assertEqual(status, expected)
            self.assertEqual(response['Content-Type'], 'audio/mpeg')
            if headers: self.assertEqual(body, self.audio.read_bytes()[:2])
        # Existing manifest links keep their authorization and also get the corrected header.
        self.assertEqual(self.raw(item['url'].replace('/stream/1','/stream/99'))[0], 403)

    def test_access_expiry_and_rotation_keep_url_but_revoke_and_takeover_do_not(self):
        _, manifest = self.manifest(); url = manifest['items'][0]['url']
        self.a.db.execute('UPDATE sessions SET expires=0 WHERE digest=?', (self.a.digest(self.pair['access_token']),))
        self.assertEqual(self.raw(url)[0], 200)
        renewed = self.auth.refresh(self.pair['refresh_token'])
        self.assertEqual(self.raw(url)[0], 200)
        self.auth.revoke(1, renewed['session_id'])
        self.assertEqual(self.raw(url)[0], 403)

    def test_next_two_follow_queue_and_owner_epoch(self):
        _, manifest = self.manifest()
        old, next_url = manifest['items'][0]['url'], manifest['items'][1]['url']
        self.cmd('next')
        self.assertEqual(self.raw(next_url)[0], 200)
        self.assertEqual(self.raw(old)[0], 403)
        self.cmd('takeover', device_id='b'*32)
        self.assertEqual(self.raw(next_url)[0], 403)
        self.assertEqual(self.manifest()[0], 409)

    def test_source_replacement_invalidates_url_and_cache_key_even_same_mtime_size(self):
        _, manifest = self.manifest(); item = manifest['items'][0]
        before = self.s.render_cache.target(str(self.audio), 'aac', 0)
        stat = self.audio.stat()
        replacement = self.audio.with_suffix('.new'); replacement.write_bytes(b'x'*stat.st_size)
        os.utime(replacement, ns=(stat.st_atime_ns, stat.st_mtime_ns)); replacement.replace(self.audio)
        self.assertNotEqual(before, self.s.render_cache.target(str(self.audio), 'aac', 0))
        self.assertEqual(self.raw(item['url'])[0], 403)
        _, fresh = self.manifest()
        self.assertNotEqual(item['source_revision'], fresh['items'][0]['source_revision'])
        self.assertEqual(self.raw(fresh['items'][0]['url'])[0], 200)

    def test_preparation_is_bounded_and_evicted_rendition_does_not_block_stream(self):
        gate = threading.Event(); started = threading.Event()
        def render(filename, profile, gain, slots):
            started.set(); gate.wait(4)
            target = self.s.render_cache.target(filename, profile, gain)
            target.write_bytes(b'rendered-audio'); return target
        with patch.object(self.s.render_cache, 'render', side_effect=render) as mocked:
            try:
                status, pending = self.manifest('aac')
                self.assertEqual(status, 200); self.assertTrue(started.wait(1))
                self.assertTrue(all(i['url'] is None for i in pending['items']))
                self.assertEqual(mocked.call_count, 1)
            finally: gate.set()
            for job in self.s.native_media.jobs.values(): job['future'].result(timeout=3)
            _, ready = self.manifest('aac'); url = ready['items'][0]['url']
            self.assertIsNotNone(url)
            self.assertEqual(self.raw(url, Range='bytes=0-2')[:2], (206, b'ren'))
            self.s.render_cache.target(str(self.audio),'aac',0).unlink()
            self.assertEqual(self.raw(url)[0], 503)
            self.assertEqual(mocked.call_count, 1)

    def test_expiry_profile_validation_and_legacy_session_not_accepted(self):
        _, manifest = self.manifest(); item = manifest['items'][0]
        self.s.native_media.now = lambda: item['url_expires']
        self.assertEqual(self.raw(item['url'])[0], 403)
        q = parse_qs(urlparse(item['url']).query)
        self.assertEqual(self.s.native_media.identity(1,q,False), {'id':1})
        self.assertEqual(self.manifest('pcm')[0], 400)
        self.assertEqual(self.manifest(level='track')[0], 400)
        legacy = self.a.login('partyhost','a-strong-password','native')
        self.assertEqual(self.manifest(token=legacy)[0], 401)

    def api(self, path, data=None):
        c = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        method = 'POST' if data is not None else 'GET'
        c.request(method, '/api/v1/native/'+path, json.dumps(data) if data is not None else None,
                  {'Content-Type':'application/json','Authorization':'Bearer '+self.pair['access_token']})
        r = c.getresponse(); result = r.status, json.loads(r.read()); c.close()
        name = 'Error' if result[0] != 200 else 'QueuePage' if path.startswith('playback/queue') else 'CatalogPage' if path.startswith('catalog') else 'LibraryDetail' if path.startswith('library/detail') else 'LibraryOverview' if path == 'library' else 'LibraryEntry' if path == 'playlists' else 'Playback'
        with patch.object(contract_test, 'CONTRACT', CONTRACT):
            contract_test.validate(self, result[1], {'$ref':'#/components/schemas/'+name})
        return result

    def test_native_catalog_paging_aliases_and_stale_revision(self):
        tracks = [{'id':i, 'title':'Song '+str(i), 'artist':'P!nk','album':'Album'} for i in range(1,4)]
        self.lib.index_lock = threading.RLock()
        self.lib.search = Search(tracks, [], [])
        status, first = self.api('catalog?q=Pink&limit=1')
        self.assertEqual(status, 200); self.assertEqual(first['total'], 3)
        self.assertEqual(len(first['items']), 1)
        _, second = self.api('catalog?q=Pink&limit=1&offset=1&revision='+first['revision'])
        self.assertNotEqual(first['items'][0]['id'], second['items'][0]['id'])
        self.assertEqual(self.api('catalog?q=Pink&offset=1')[0], 409)
        self.lib.search = Search(tracks[:1], [], [])
        self.assertEqual(self.api('catalog?q=Pink&offset=1&revision='+first['revision'])[0], 409)
        self.assertEqual(self.api('catalog?limit=101')[0], 400)

    def test_native_library_http_auth_context_and_private_access(self):
        from app.playlists import Playlists
        self.lib.index_lock = threading.RLock()
        self.lib.search = Search(list(self.lib.tracks.values()), [], [])
        self.lib.albums = {}; self.lib.artists = {}; self.lib.collections = lambda: []; self.lib.suggestions = lambda: []
        playlists = Playlists(self.a, self.lib)
        code, created = self.api('playlists', {'name':'Native mix','visibility':'private','add_track_id':1})
        self.assertEqual(code,200)
        pid = int(created['id'])
        self.assertEqual(self.api('playlists', {'id':pid,'add_track_id':2})[0],200)
        self.assertEqual(self.api('playlists', {'id':pid,'add_track_id':3})[0],200)
        code, library = self.api('library')
        self.assertEqual(code,200); self.assertEqual(library['items'][0]['kind'],'playlists')
        self.assertEqual(self.raw('/api/v1/native/library')[0],401)
        path = 'library/detail?kind=playlists&id='+str(pid)
        code, detail = self.api(path+'&limit=1')
        self.assertEqual(code,200); self.assertEqual(detail['next_offset'],1)
        _, state = self.api('playback')
        code, started = self.api('playback', {'action':'play','source':{'kind':'playlists','id':str(pid)},
            'device_id':'a'*32,'expected_revision':state['queue_revision'],'track_id':2})
        self.assertEqual(code,200); self.assertEqual(started['current_track_id'],2)
        self.assertEqual(started['upcoming_track_ids'],[3])
        self.a.db.execute("INSERT INTO users(username,password,approved,created) VALUES('other','fixture',1,1)")
        other = self.a.db.execute("SELECT id FROM users WHERE username='other'").fetchone()[0]
        private = playlists.edit(other, {'name':'Private','track_ids':[1]})['id']
        self.assertEqual(self.api('library/detail?kind=playlists&id='+str(private))[0],404)
        self.assertEqual(self.api('playlists', {'id':private,'add_track_id':2})[0],404)
        self.assertEqual(self.api('playback', {'action':'play','source':{'kind':'playlists','id':str(private)},
            'device_id':'a'*32,'expected_revision':started['queue_revision']})[0],404)

    def test_native_cache_report_reaches_server_listening_status(self):
        _,state=self.api('playback')
        report={'state':'active','storage':'disk','worker_version':'ios-cache-v1','limit_bytes':512*1024*1024,
                'player_seconds':12,'sample_age_seconds':0,
                'items':[{'id':1,'loaded_bytes':19,'total_bytes':19,'state':'ready'}]}
        code,_=self.api('playback',{'action':'heartbeat','device_id':'a'*32,
            'owner_epoch':state['owner_epoch'],'expected_current':1,'intent':state['intent'],
            'position':1,'duration':100,'observed':'playing','report_seq':1,'buffer':report})
        self.assertEqual(code,200)
        status=json.loads(self.a.db.execute('SELECT status FROM listening_status WHERE user_id=?',(self.uid,)).fetchone()[0])
        self.assertEqual(status['buffer']['downloaded_bytes'],19)
        self.assertEqual(status['buffer']['storage'],'disk')
        self.assertEqual(status['buffer']['worker_version'],'ios-cache-v1')

    def test_adaptive_native_cache_report_reaches_listening_status_for_all_sizes(self):
        from pathlib import Path
        report=json.loads((Path(__file__).resolve().parents[1]/'contracts/fixtures/native-buffer-v2.json').read_text())
        _,state=self.api('playback')
        for sequence,limit in enumerate((0,256<<20,512<<20,1024<<20),start=1):
            report['limit_bytes']=limit
            code,_=self.api('playback',{'action':'heartbeat','device_id':'a'*32,
                'owner_epoch':state['owner_epoch'],'expected_current':1,'intent':state['intent'],
                'position':sequence,'duration':100,'observed':'playing','report_seq':sequence,'buffer':report})
            self.assertEqual(code,200)
            status=json.loads(self.a.db.execute('SELECT status FROM listening_status WHERE user_id=?',(self.uid,)).fetchone()[0])
            self.assertEqual(status['buffer']['worker_version'],'ios-cache-v2')
            self.assertEqual(status['buffer']['limit_bytes'],limit)
            self.assertEqual(status['buffer']['downloaded_bytes'],260)
            self.assertEqual(len(status['buffer']['items']),64)

    def test_native_events_and_remote_commands_share_web_owner(self):
        from app.listening_events import ListeningEvents
        self.s.listening_events = ListeningEvents()
        self.s.event_slots = threading.BoundedSemaphore(8)
        self.s.listening.events = self.s.listening_events
        c = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        c.request('GET', '/api/v1/listening/events', headers={'Authorization':'Bearer '+self.pair['access_token']})
        response = c.getresponse()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.getheader('Content-Type'), 'text/event-stream')
        def event():
            for _ in range(12):
                line = response.readline()
                if line.startswith(b'data: '): return int(line[6:])
            self.fail('No session event')
        first = event()
        _, state = self.api('playback')
        code, advanced = self.api('playback', {'action':'next','device_id':'b'*32,
            'expected_revision':state['queue_revision'],'transition_id':'remote-next',
            'expected_current':1,'expected_next':2})
        self.assertEqual(code, 200)
        self.assertEqual(advanced['owner_device_id'], 'a'*32)
        self.assertEqual(advanced['current_track_id'], 2)
        self.assertGreater(event(), first)
        response.close(); c.close()
        for _ in range(30):
            if not self.s.listening_events.clients: break
            # Wake the fixture's account without waiting for the production keepalive.
            for uid in list(self.s.listening_events.clients): self.s.listening_events.publish(uid)
            time.sleep(0.05)
        self.assertFalse(self.s.listening_events.clients)

    def test_native_queue_paging_duplicate_occurrences_and_stale_edits(self):
        _, state = self.api('playback')
        code, state = self.api('playback', {'action':'play','ids':[1,2,3,2,1], 'device_id':'a'*32, 'expected_revision':state['queue_revision']})
        self.assertEqual(code,200)
        code,page=self.api('playback/queue?limit=2')
        self.assertEqual(code,200);self.assertEqual(page['total'],4)
        self.assertEqual([x['track']['id'] for x in page['items']],[2,3])
        self.assertEqual(self.api('playback/queue?offset=2')[0],409)
        code,tail=self.api('playback/queue?offset=2&revision='+str(page['revision']))
        self.assertEqual([x['index'] for x in tail['items']],[2,3])
        code,moved=self.api('playback',{'action':'reorder','from':2,'to':0,'device_id':'a'*32,'expected_revision':page['revision']})
        self.assertEqual(code,200)
        self.assertEqual(self.api('playback',{'action':'remove','index':0,'device_id':'a'*32,'expected_revision':page['revision']})[0],409)
        self.assertEqual(self.api('playback/queue?offset=2&revision='+str(page['revision']))[0],409)
        code,jumped=self.api('playback',{'action':'queue_jump','index':2,'device_id':'a'*32,'expected_revision':moved['queue_revision']})
        self.assertEqual(code,200);self.assertEqual(jumped['current_track_id'],3)
        self.assertEqual(jumped['upcoming_track_ids'],[1]);self.assertTrue(jumped['playing'])

    def test_native_playback_snapshot_conflict_and_duplicate_next(self):
        status, state = self.api('playback')
        self.assertEqual(status, 200); self.assertEqual(state['upcoming_track_ids'], [2,3])
        body = {'action':'next','device_id':'a'*32,'expected_revision':state['queue_revision'],
                'transition_id':'native-next-1','expected_current':1,'expected_next':2}
        status, advanced = self.api('playback', body)
        self.assertEqual(status, 200); self.assertEqual(advanced['current_track_id'], 2)
        self.assertEqual(advanced['last_transition_id'], 'native-next-1')
        status, refreshed = self.api('playback')
        self.assertEqual(status, 200)
        self.assertEqual(refreshed['last_transition_id'], 'native-next-1')
        self.assertEqual(refreshed['play_id'], advanced['play_id'])
        self.assertEqual(self.api('playback', body)[1]['current_track_id'], 2)
        self.assertEqual(self.api('playback', {'action':'pause','device_id':'a'*32,'expected_revision':0})[0], 409)
        _, heartbeat = self.api('playback', {'action':'heartbeat','device_id':'a'*32,
            'owner_epoch':advanced['owner_epoch'],'expected_current':2,'intent':advanced['intent'],
            'position':1,'duration':100,'observed':'playing','report_seq':1})
        self.assertTrue(heartbeat['partial']); self.assertIsNone(heartbeat['upcoming_track_ids'])
        self.assertIsNone(heartbeat['last_transition_id'])

    def test_rejected_next_has_no_receipt_when_remote_play_selects_same_optimistic_target(self):
        _, state = self.api('playback')
        self.assertIsNone(state['last_transition_id'])
        pending = {'action':'next','device_id':'a'*32,'owner_epoch':state['owner_epoch'],
                   'expected_revision':state['queue_revision'],'automatic':True,
                   'transition_id':'uncommitted-local-next','expected_current':1,'expected_next':2}
        code, selected = self.api('playback', {'action':'play','ids':[2,3],'device_id':'b'*32,
                                              'expected_revision':state['queue_revision']})
        self.assertEqual(code, 200)
        # A remote Play can have the same owner, track and numeric play ID as
        # the cached transition projected on-device, without committing it.
        self.assertEqual(selected['owner_device_id'], state['owner_device_id'])
        self.assertEqual(selected['current_track_id'], 2)
        self.assertEqual(selected['play_id'], state['play_id'] + 1)
        self.assertEqual(self.api('playback', pending)[0], 409)
        code, current = self.api('playback')
        self.assertEqual(code, 200)
        self.assertEqual(current['current_track_id'], 2)
        self.assertEqual(current['play_id'], selected['play_id'])
        self.assertIsNone(current['last_transition_id'])
        self.assertNotIn('last_transition', self.p.load(self.uid))

    def test_newer_remote_next_replaces_lost_ack_receipt_without_duplicate_advancement(self):
        _, state = self.api('playback')
        pending = {'action':'next','device_id':'a'*32,'owner_epoch':state['owner_epoch'],
                   'expected_revision':state['queue_revision'],'automatic':True,
                   'transition_id':'local-ack-lost','expected_current':1,'expected_next':2}
        code, committed = self.api('playback', pending)
        self.assertEqual(code, 200)
        self.assertEqual(committed['last_transition_id'], pending['transition_id'])
        # Model a lost response: before the original client can reconcile, a
        # remote controller advances the same playback owner once more.
        code, advanced = self.api('playback', {'action':'next','device_id':'b'*32,
            'expected_revision':committed['queue_revision'],'expected_current':2,'expected_next':3,
            'transition_id':'newer-remote-next'})
        self.assertEqual(code, 200)
        self.assertEqual(advanced['current_track_id'], 3)
        self.assertEqual(advanced['last_transition_id'], 'newer-remote-next')
        self.assertEqual(advanced['play_id'], committed['play_id'] + 1)
        before = self.p.load(self.uid)
        self.assertEqual(self.api('playback', pending)[0], 409)
        self.assertEqual(self.p.load(self.uid), before)
        code, current = self.api('playback')
        self.assertEqual(code, 200)
        self.assertEqual(current['last_transition_id'], 'newer-remote-next')
        self.assertEqual(current['current_track_id'], 3)
        self.assertEqual(current['queue_revision'], advanced['queue_revision'])

    def test_native_queue_controls_preserve_current_song_and_validate_repeat(self):
        _, state = self.api('playback')
        self.assertTrue(state['queue_controls_available'])
        for mode in ('all','one','off'):
            code, updated = self.api('playback', {'action':'repeat','mode':mode,'device_id':'a'*32,
                'expected_revision':state['queue_revision']})
            self.assertEqual(code,200);self.assertEqual(updated['repeat_mode'],mode)
            self.assertEqual(updated['current_track_id'],state['current_track_id'])
            state=updated
        code, shuffled=self.api('playback',{'action':'shuffle','device_id':'a'*32,'expected_revision':state['queue_revision']})
        self.assertEqual(code,200);self.assertEqual(shuffled['current_track_id'],state['current_track_id'])
        self.assertCountEqual(shuffled['upcoming_track_ids'],state['upcoming_track_ids'])
        self.assertEqual(self.api('playback',{'action':'repeat','mode':'invalid','device_id':'a'*32,'expected_revision':shuffled['queue_revision']})[0],400)

    def test_relaunched_client_heartbeat_advances_without_new_owner_epoch(self):
        _, state = self.api('playback')
        body={'action':'heartbeat','device_id':'a'*32,'owner_epoch':state['owner_epoch'],
              'expected_current':state['current_track_id'],'intent':state['intent'],
              'position':12,'duration':100,'observed':'playing','report_seq':245,'output':'native'}
        self.assertEqual(self.api('playback',body)[0],200)
        # Old clients restarted at 1: the server correctly ignores that stale report.
        self.assertEqual(self.api('playback',{**body,'report_seq':1,'position':15})[1]['position_seconds'],12)
        result=self.api('playback',{**body,'report_seq':1800000000000,'position':20,'output':'AirPlay · Apple TV'})[1]
        self.assertEqual(result['position_seconds'],20)
        self.assertEqual(result['owner_epoch'],state['owner_epoch'])

    def test_failed_preparation_stops_retrying_until_explicit_retry(self):
        now = [time.time()]
        self.s.native_media.now = lambda:now[0]
        with patch.object(self.s.render_cache, 'render', side_effect=ValueError('bad file')) as render:
            for attempt in range(3):
                self.s.native_media.prepare(str(self.audio), 'aac')
                for job in self.s.native_media.jobs.values():
                    with self.assertRaises(ValueError): job['future'].result(timeout=2)
                now[0] += 31
            self.assertEqual(self.s.native_media.prepare(str(self.audio), 'aac'), 'failed')
            self.assertEqual(render.call_count, 3)
            self.assertEqual(self.s.native_media.prepare(str(self.audio), 'aac', retry=True), 'preparing')
            for job in self.s.native_media.jobs.values():
                with self.assertRaises(ValueError): job['future'].result(timeout=2)
            self.assertEqual(render.call_count, 4)

    def test_actual_aac_preparation_streams_decodable_audio(self):
        import subprocess
        subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=duration=1',
                        '-f','wav',str(self.audio)], check=True)
        deadline = time.monotonic() + 10
        url = None
        while time.monotonic() < deadline:
            _, manifest = self.manifest('aac')
            url = manifest['items'][0]['url']
            if url: break
            time.sleep(.1)
        self.assertIsNotNone(url)
        status, audio, headers = self.raw(url)
        self.assertEqual(status, 200); self.assertEqual(headers['Content-Type'], 'audio/mp4')
        self.assertLess(audio.index(b'moov'), audio.index(b'mdat'))
        subprocess.run(['ffmpeg','-v','error','-i','pipe:0','-f','null','-'], input=audio, check=True)

    def test_different_preparations_do_not_form_an_executor_backlog(self):
        second = Path(self.tmp.name)/'second.mp3'; second.write_bytes(b'other')
        gate = threading.Event()
        with patch.object(self.s.render_cache, 'render', side_effect=lambda *args:gate.wait(3)):
            try:
                self.assertEqual(self.s.native_media.prepare(str(self.audio), 'aac'), 'preparing')
                self.assertEqual(self.s.native_media.prepare(str(second), 'aac'), 'queued')
                self.assertEqual(len(self.s.native_media.jobs), 1)
            finally: gate.set()
            for job in self.s.native_media.jobs.values(): job['future'].result(timeout=2)

    def test_missing_source_marks_only_that_item_unavailable(self):
        from app.errors import CatalogError
        _, initial = self.manifest(); url = initial['items'][0]['url']
        original = self.lib.music._track_file
        def missing(tid):
            if tid == 1: raise CatalogError('track unavailable')
            return original(tid)
        self.lib.music._track_file = missing
        status, manifest = self.manifest()
        self.assertEqual(status, 200)
        self.assertEqual([i['state'] for i in manifest['items']], ['unavailable','ready','ready'])
        self.assertEqual(self.raw(url)[0], 403)

    def test_native_owner_session_binding_and_local_challenge_http(self):
        from types import SimpleNamespace
        from app.live_activity import LiveActivities
        self.s.live_activities=LiveActivities(self.a,self.s.listening,self.tmp.name,sender=SimpleNamespace(send=lambda *a:(200,'')),start_worker=False)
        self.addCleanup(self.s.live_activities.close)
        def request(path, data, token=None):
            c=http.client.HTTPConnection('127.0.0.1',self.s.server_port,timeout=5)
            c.request('POST','/api/v1/native/'+path,json.dumps(data),{'Content-Type':'application/json','Authorization':'Bearer '+(token or self.pair['access_token'])})
            r=c.getresponse();result=r.status,json.loads(r.read());c.close();return result
        before=self.s.listening.state(self.a.identity(self.pair['access_token'],'native')['id'])['listening']
        code,state=request('playback',dict(action='takeover',device_id='b'*32,device_name='Native',expected_revision=before['revision']))
        self.assertEqual(code,200,state)
        epoch=state['owner_epoch']
        data=dict(action='publish',owner_device_id='b'*32,owner_epoch=epoch,service='12'*16,secret='ab'*32)
        self.assertEqual(request('local-presence',data)[0],200)
        remote=self.auth.login({'username':'partyhost','password':'a-strong-password','device_name':'Controller'})
        self.assertEqual(request('local-presence',data,remote['access_token'])[0],403)
        code,challenge=request('local-presence',dict(action='challenge',owner_device_id='b'*32,owner_epoch=epoch,purpose='status'),remote['access_token'])
        self.assertEqual(code,200,challenge)
        import hashlib,hmac
        proof=hmac.new(bytes.fromhex('ab'*32),challenge['nonce'].encode(),hashlib.sha256).hexdigest()
        verify=dict(action='verify',activity_id='local-check',owner_device_id='b'*32,owner_epoch=epoch,nonce=challenge['nonce'],proof=proof)
        self.assertEqual(request('live-activity',verify,remote['access_token']), (200,{'controls_available':True}))
        self.assertEqual(request('live-activity',verify,remote['access_token']), (200,{'controls_available':False}))


class NativeDurationTests(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.media = NativeMedia(SimpleNamespace(accounts=None))
        self.addCleanup(self.media.close)

    def wait_reads(self):
        with self.media.lock:
            pending = list(self.media.duration_jobs.values())
        for job in pending:
            job.result(timeout=3)

    def test_confirmed_duration_coalesces_reads_and_source_replacement_remeasures(self):
        import wave
        from app.media_identity import source_revision
        from tinytag import TinyTag
        path = Path(self.tmp.name) / 'audio.wav'
        def write(seconds):
            with wave.open(str(path), 'wb') as out:
                out.setnchannels(1); out.setsampwidth(2); out.setframerate(8000)
                out.writeframes(b'\x00\x00' * (8000 * seconds))
        write(1)
        revision = source_revision(path)
        with patch('app.native_media.TinyTag.get', wraps=TinyTag.get) as read:
            for _ in range(20):
                self.media.duration(str(path), revision)
            self.wait_reads()
            self.assertAlmostEqual(self.media.duration(str(path), revision), 1.0, places=3)
            self.assertEqual(read.call_count, 1)
            write(2)
            changed = source_revision(path)
            self.assertNotEqual(changed, revision)
            self.assertIsNone(self.media.duration(str(path), changed))
            self.wait_reads()
            self.assertAlmostEqual(self.media.duration(str(path), changed), 2.0, places=3)
            self.assertEqual(read.call_count, 2)

    def test_large_window_cannot_queue_unbounded_metadata_work(self):
        gate = threading.Event()
        with patch('app.native_media.TinyTag.get', side_effect=lambda *a, **k: (gate.wait(3), SimpleNamespace(duration=None))[1]) as read:
            try:
                for index in range(64):
                    self.assertIsNone(self.media.duration('/unused', str(index)))
                with self.media.lock:
                    self.assertEqual(len(self.media.duration_jobs), 4)
                self.assertLessEqual(read.call_count, 1)
            finally:
                gate.set()
                self.wait_reads()
            self.assertEqual(read.call_count, 4)

    def test_bad_duration_is_not_reported_as_coverage_or_retried(self):
        from app.media_identity import source_revision
        path = Path(self.tmp.name) / 'audio.mp3'
        path.write_bytes(b'not audio')
        for value in [None, 0, -10, float('nan'), float('inf'), True, 86401]:
            with self.subTest(value=value):
                path.write_bytes(path.read_bytes() + b'x')
                revision = source_revision(path)
                with patch('app.native_media.TinyTag.get', return_value=SimpleNamespace(duration=value)) as read:
                    self.assertIsNone(self.media.duration(str(path), revision))
                    self.wait_reads()
                    self.assertIsNone(self.media.duration(str(path), revision))
                    self.assertEqual(read.call_count, 1)

    def test_replaced_source_cannot_publish_stale_duration(self):
        from app.media_identity import source_revision
        path = Path(self.tmp.name) / 'audio.mp3'
        path.write_bytes(b'initial')
        revision = source_revision(path)
        entered = threading.Event(); gate = threading.Event()
        def delayed(*args, **kwargs):
            entered.set(); gate.wait(3)
            return SimpleNamespace(duration=120)
        with patch('app.native_media.TinyTag.get', side_effect=delayed) as read:
            try:
                self.assertIsNone(self.media.duration(str(path), revision))
                self.assertTrue(entered.wait(2))
                path.write_bytes(b'replaced')
            finally:
                gate.set()
                self.wait_reads()
            self.assertIsNone(self.media.duration(str(path), revision))
            self.assertEqual(read.call_count, 1)

    def test_duration_history_is_bounded_and_shutdown_does_not_submit_more_work(self):
        with patch('app.native_media.TinyTag.get', return_value=SimpleNamespace(duration=None)):
            for index in range(self.media.MAX_DURATIONS + 3):
                self.media.duration('/unused', str(index))
                self.wait_reads()
        self.assertEqual(len(self.media.durations), self.media.MAX_DURATIONS)
        self.assertNotIn('0', self.media.durations)
        self.media.close()
        self.assertIsNone(self.media.duration('/unused', 'after-close'))
        self.assertFalse(self.media.duration_jobs)
