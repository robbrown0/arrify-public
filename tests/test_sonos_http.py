"""Real HTTPS-proxy HTTP linking, SOAP, byte ranges and immediate revocation."""
import http.client
from email.message import Message
from io import BytesIO
import json
import struct
import sqlite3
import threading
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import quote, urlencode, urlsplit
from xml.etree import ElementTree as E
from zipfile import ZipFile
import test_alexa
from app import sonos_http
from app.native_auth import NativeSessions
from app.sonos_service import SonosService, NS
from app.sonos_radio import DurationPending
from test_sonos_service import request
from test_sonos_artwork import WEBP


class SonosHTTPTests(test_alexa.AlexaHTTPTests):
    def setUp(self):
        super().setUp()
        for row in self.library.tracks.values():
            row['duration'] = 120
        self.http.sonos = SonosService(self.http, test_alexa.CONFIG['origin'], now=lambda: self.clock)
        self.home = 'Sonos_test-home'

    def soap(self, action, args=None, login=None, headers=None):
        connection = http.client.HTTPConnection(*self.http.server_address, timeout=5)
        try:
            connection.request('POST', '/api/v1/sonos/smapi', request(action, args, login),
                {'Host': 'music.example.com', 'X-Forwarded-Proto': 'https', 'Content-Type': 'text/xml',
                 'SOAPAction': '"' + NS + '#' + action + '"', **(headers or {})})
            response = connection.getresponse()
            self.last_headers = dict(response.getheaders())
            raw = response.read()
            return response.status, E.fromstring(raw) if response.getheader('Content-Type', '').startswith('text/xml') else E.Element('http-error')
        finally:
            connection.close()

    def linked_sonos(self):
        status, root = self.soap('getAppLink', {'householdId': self.home})
        self.assertEqual(status, 200)
        link = {key: root.findtext('.//{' + NS + '}' + key) for key in ('linkCode', 'linkDeviceId', 'regUrl')}
        parsed = urlsplit(link['regUrl'])
        self.assertEqual(self.request('GET', parsed.path + '?' + parsed.query)[0], 200)
        headers = {'Cookie': 'arrify_session=' + self.web, 'Origin': test_alexa.CONFIG['origin'],
                   'X-CSRF-Token': self.a.csrf(self.web)}
        self.assertEqual(self.request('POST', '/api/v1/sonos/authorize', {'code': link['linkCode']}, headers)[0], 200)
        status, root = self.soap('getDeviceAuthToken', {**link, 'householdId': self.home})
        self.assertEqual(status, 200)
        return {'token': root.findtext('.//{' + NS + '}authToken'),
                'key': root.findtext('.//{' + NS + '}privateKey'), 'householdId': self.home}

    def test_finite_alexa_selection_http_metadata_expiry_refresh_and_end(self):
        from test_sonos_finite_handoffs import FiniteQueueTests
        self.service = self.http.sonos
        self.addCleanup(self.service.close)
        self.radio = self.service.radio
        self.s, self.playback, self.auth = self.http, self.http.alexa.playback, self.http.alexa.auth
        self.playback.now = self.auth.now = lambda: self.clock
        login = self.linked_sonos()
        self.user = self.service.auth.identity(login['token'], self.home)
        for kind in ('song', 'album', 'artist', 'playlist'):
            with self.subTest(kind=kind):
                ids = [1] if kind == 'song' else [2, 1, 2, 3]
                queue = FiniteQueueTests.reserve(self, ids, kind)
                status, metadata = self.soap('getMediaMetadata', {'id': self.container}, login)
                self.assertEqual(status, 200)
                result = metadata.find('.//{' + NS + '}getMediaMetadataResult')
                # The SMAPI XSD requires title before MIME type, even though
                # these fields are otherwise equivalent as a Python mapping.
                self.assertEqual([node.tag.rsplit('}', 1)[-1] for node in result],
                                 ['id', 'itemType', 'title', 'mimeType', 'streamMetadata'])
                base = '/api/v1/sonos/radio/v2.1/' + quote(self.container, safe='')
                headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'finite-playback'}
                status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
                self.assertEqual(status, 200)
                context = json.loads(raw)
                self.assertEqual(context['container']['type'], 'playlist')
                load = base + '/itemWindow?' + urlencode({'reason': 'load', 'isExplicit': 'true',
                    'contextVersion': context['contextVersion']})
                status, raw = self.request('GET', load, headers=headers)
                self.assertEqual(status, 200)
                window = json.loads(raw)
                self.assertEqual([int(self.service.unpack(item['track']['id']['objectId'])[1])
                                  for item in window['items']], ids)
                self.assertTrue(window['includesEndOfQueue'])
                self.assertEqual(len({item['id'] for item in window['items']}), len(ids))
                for item in window['items']:
                    track = item['track']
                    self.assertGreater(track['durationMillis'], 0)
                    self.assertTrue(track['name'] and track['artist']['name'] and track['album']['name'] and track['imageUrl'])
                self.assertEqual(self.request('GET', load, headers=headers), (200, raw))
                report = {'reportId': kind + '-final', 'items': [{'id': window['items'][-1]['id'],
                    'type': 'final', 'durationPlayedMillis': 120000}]}
                for _ in range(2):
                    self.assertEqual(self.request('POST', base + '/timePlayed', report, headers)[0], 204)
                self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_usage_reports WHERE queue=?', (queue,)).fetchone()[0], 1)
                self.clock += 3601
                self.assertEqual(self.request('GET', base + '/version', headers=headers)[0], 401)
                status, renewed = self.soap('refreshAuthToken', login=login)
                self.assertEqual(status, 200)
                login['token'] = renewed.findtext('.//{' + NS + '}authToken')
                headers['Authorization'] = 'Bearer ' + login['token']
                self.assertEqual(self.request('GET', load, headers=headers)[0], 200)
        self.a.manage_user(self.other, {'id': self.uid, 'action': 'freeze'})
        self.assertEqual(self.request('GET', base + '/version', headers=headers)[0], 401)

    def cold_start_fixture(self, read):
        """Real HTTP and worker/cache wiring, with a controlled slow file reader."""
        path = Path(self.directory.name) / 'cold-sonos-catalog.db'
        catalog = sqlite3.connect(path, isolation_level=None, check_same_thread=False)
        self.addCleanup(catalog.close)
        catalog.executescript('''PRAGMA journal_mode=WAL;
            CREATE TABLE tracks(id INTEGER PRIMARY KEY,modified_ns INTEGER,available INTEGER);
            CREATE TABLE arrify_audio_details(track_id INTEGER PRIMARY KEY,modified_ns INTEGER,payload TEXT);''')
        catalog.executemany('INSERT INTO tracks VALUES(?,1,1)', [(tid,) for tid in self.library.tracks])
        for row in self.library.tracks.values():
            row.pop('duration', None)
        self.library.music = SimpleNamespace(database_path=str(path), lock=threading.RLock(),
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        def technical(tid):
            self.assertFalse(self.a.lock._is_owned())
            self.assertFalse(self.library.index_lock._is_owned())
            self.assertFalse(self.library.music.lock._is_owned())
            read(tid)
            with self.library.music.lock:
                catalog.execute('INSERT OR REPLACE INTO arrify_audio_details VALUES(?,1,?)',
                                (tid, json.dumps({'duration': 200 + tid})))
            return {'duration': 200 + tid}
        self.library.technical = technical
        self.addCleanup(self.http.sonos.playback.close)
        login = self.linked_sonos()
        user = self.http.sonos.auth.identity(login['token'], self.home)
        radio = self.http.sonos.radio
        container = radio.program(user, radio.channels(user)[0])['id']
        base = '/api/v1/sonos/radio/v2.1/' + quote(container, safe='')
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'cold-initial-start'}
        return base, headers, user

    def test_initial_http_start_waits_for_two_second_read_without_retrying_or_skipping(self):
        calls = []
        def read(tid):
            calls.append(tid)
            threading.Event().wait(2)
        base, headers, user = self.cold_start_fixture(read)
        started = time.monotonic()
        status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
        elapsed = time.monotonic() - started
        self.assertEqual(status, 200)
        self.assertGreaterEqual(elapsed, 2)
        self.assertLess(elapsed, 4.5)
        context = json.loads(raw)
        prepared = self.a.db.execute('SELECT occurrence FROM sonos_radio_prepared').fetchone()[0]
        self.assertIsNone(self.a.db.execute('SELECT start FROM sonos_radio_loads').fetchone()[0])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_active').fetchone()[0], 0)
        load = base + '/itemWindow?' + urlencode({'reason': 'load', 'isExplicit': 'true', 'itemId': '',
            'contextVersion': context['contextVersion'], 'upcomingWindowSize': 0})
        status, raw = self.request('GET', load, headers=headers)
        self.assertEqual(status, 200)
        window = json.loads(raw)
        self.assertEqual(window['items'][0]['id'], prepared)
        self.assertEqual(window['items'][0]['track']['durationMillis'], 201000)
        status, raw = self.request('GET', load, headers=headers)
        self.assertEqual((status, json.loads(raw)), (200, window))
        self.assertEqual(calls, [1])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_initial_http_start_deadline_preserves_pending_occurrence_and_background_cap(self):
        release = threading.Event()
        calls = []
        def read(tid):
            calls.append(tid)
            if not release.wait(8):
                raise TimeoutError('Test reader not released')
        base, headers, user = self.cold_start_fixture(read)
        self.addCleanup(release.set)
        started = time.monotonic()
        status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
        elapsed = time.monotonic() - started
        self.assertEqual(status, 503)
        self.assertEqual(self.last_headers['Retry-After'], '5')
        self.assertGreaterEqual(elapsed, 2.7)
        self.assertLess(elapsed, 4.5)
        prepared = tuple(self.a.db.execute('SELECT * FROM sonos_radio_prepared').fetchone())
        receipt = tuple(self.a.db.execute('SELECT * FROM sonos_radio_loads').fetchone())
        started = time.monotonic()
        self.assertEqual(self.http.sonos.playback.warm_durations([1], wait_seconds=10), {})
        self.assertLess(time.monotonic() - started, 1.25)
        release.set()
        self.assertEqual(self.http.sonos.playback.warm_durations([1], wait_seconds=.75), {1: 201})
        status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
        self.assertEqual(status, 200)
        self.assertEqual(tuple(self.a.db.execute('SELECT * FROM sonos_radio_prepared').fetchone()), prepared)
        self.assertEqual(tuple(self.a.db.execute('SELECT * FROM sonos_radio_loads').fetchone()), receipt)
        self.assertEqual(calls, [1])

    def test_initial_http_start_rechecks_revocation_after_extended_wait(self):
        holder = {}
        def read(tid):
            threading.Event().wait(1)
            user = holder['user']
            NativeSessions(self.a).revoke(user['id'], user['family'])
        base, headers, user = self.cold_start_fixture(read)
        holder['user'] = user
        status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
        self.assertEqual(status, 401)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_prepared').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_active').fetchone()[0], 0)

    def test_native_linking_requires_the_signed_in_web_session_and_csrf(self):
        self.assertEqual(self.request('GET', '/sonos/link')[0], 200)
        link = self.http.sonos.auth.begin(self.home)
        self.assertEqual(self.request('POST', '/api/v1/sonos/authorize', {'code': link['linkCode']},
                                     {'Origin': test_alexa.CONFIG['origin']})[0], 403)
        headers = {'Cookie': 'arrify_session=' + self.web, 'Origin': test_alexa.CONFIG['origin']}
        self.assertEqual(self.request('POST', '/api/v1/sonos/authorize', {'code': link['linkCode']}, headers)[0], 403)
        login = self.linked_sonos()
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, login)[0], 200)

    def test_root_browse_uses_native_tokens_and_never_starts_playback(self):
        path = '/api/v1/sonos/browse'
        for token in (None, self.tokens['access_token'], 'invalid'):
            headers = {'Authorization': 'Bearer ' + token} if token else {}
            self.assertEqual(self.request('GET', path, headers=headers)[0], 401)
        login = self.linked_sonos()
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Device-Id': self.home}
        status, raw = self.request('GET', path, headers=headers)
        self.assertEqual(status, 200)
        page = json.loads(raw)
        self.assertEqual(page['id'], {'objectId': 'root'})
        self.assertEqual(page['views'][0]['displayType'], 'arrifyGrid')
        self.assertEqual(len(page['views'][0]['items']), 5)
        self.assertEqual(self.last_headers['Cache-Control'], 'no-store')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.request('GET', path, headers={**headers, 'X-Sonos-Device-Id': 'another-household'})[0], 401)
        self.clock += 3601
        self.assertEqual(self.request('GET', path, headers=headers)[0], 401)
        status, response = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 200)
        headers['Authorization'] = 'Bearer ' + response.findtext('.//{' + NS + '}authToken')
        self.assertEqual(self.request('GET', path, headers=headers)[0], 200)
        family = self.http.sonos.auth.bearer_identity(headers['Authorization'][7:])['family']
        NativeSessions(self.a).revoke(self.uid, family)
        self.assertEqual(self.request('GET', path, headers=headers)[0], 401)

    def test_smapi_header_tokens_preserve_household_and_duplicate_credential_checks(self):
        login = self.linked_sonos()
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Device-Id': self.home}
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, headers=headers)[0], 200)
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, login, headers=headers)[0], 200)
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, login,
            headers={**headers, 'X-Sonos-Device-Id': 'another-household'})[0], 401)
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, login,
            headers={'Authorization': 'Bearer invalid'})[0], 401)
        other_home = 'another-household'
        auth = self.http.sonos.auth
        link = auth.begin(other_home)
        web = self.a.login('bobby', test_alexa.PASSWORD)
        auth.approve(link['linkCode'], web)
        other = auth.poll(link['linkCode'], link['linkDeviceId'], other_home)
        status, root = self.soap('getMetadata', {'id': 'root'}, login,
            headers={'Authorization': 'Bearer ' + other['authToken']})
        self.assertEqual(status, 401)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.LoginUnauthorized')

    def test_expired_bearer_only_smapi_returns_http_refresh_challenge(self):
        login = self.linked_sonos()
        self.clock += 3601
        status, root = self.soap('getMetadata', {'id': 'root'},
            headers={'Authorization': 'Bearer ' + login['token'],
                     'X-Sonos-Device-Id': self.home})
        self.assertEqual(status, 401)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.AuthTokenExpired')
        status, response = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 200)
        refreshed = response.findtext('.//{' + NS + '}authToken')
        self.assertEqual(self.soap('getMetadata', {'id': 'root'},
            headers={'Authorization': 'Bearer ' + refreshed,
                     'X-Sonos-Device-Id': self.home})[0], 200)

    def test_stale_controller_recovers_after_another_player_refreshes(self):
        login = self.linked_sonos()
        self.clock += 400 * 86400
        # The player refresh prunes the controller's old access row.
        self.assertEqual(self.soap('refreshAuthToken', login=login)[0], 200)
        stale_headers = {'Authorization': 'Bearer ' + login['token']}
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, headers=stale_headers)[0], 401)
        self.assertEqual(self.soap('getUserInfo', headers=stale_headers)[0], 401)
        status, response = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 200)
        fresh = response.findtext('.//{' + NS + '}authToken')
        headers = {'Authorization': 'Bearer ' + fresh}
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, headers=headers)[0], 200)
        track = self.http.sonos.object_id('track', 2)
        self.assertEqual(self.soap('getMediaMetadata', {'id': track}, headers=headers)[0], 200)
        self.assertEqual(self.soap('getMediaURI', {'id': track}, headers=headers)[0], 200)
        family = self.http.sonos.auth.bearer_identity(fresh)['family']
        NativeSessions(self.a).revoke(self.uid, family)
        # A 401 never restores a revoked account: the private-key refresh fails.
        status, response = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 500)
        self.assertEqual(response.findtext('.//faultcode'), 'Client.AuthTokenExpired')

    def test_expired_smapi_header_token_keeps_the_documented_refresh_response(self):
        login = self.linked_sonos()
        self.clock += 3601
        status, root = self.soap('getMetadata', {'id': 'root'},
            {'key': login['key'], 'householdId': self.home}, headers={'Authorization': 'Bearer ' + login['token']})
        self.assertEqual(status, 500)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.TokenRefreshRequired')
        fresh = root.findtext('.//{' + NS + '}authToken')
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, headers={'Authorization': 'Bearer ' + fresh})[0], 200)

    def test_pruned_soap_credentials_refresh_and_failed_private_key_requires_reauthorization(self):
        login = self.linked_sonos()
        self.clock += 3 * 3600
        self.assertEqual(self.soap('refreshAuthToken', login=login)[0], 200)
        status, root = self.soap('getMetadata', {'id': 'root'}, login)
        self.assertEqual(status, 500)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.TokenRefreshRequired')
        renewed = {**login, 'token': root.findtext('.//{' + NS + '}authToken')}
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, renewed)[0], 200)
        self.clock += 3601
        status, root = self.soap('getMetadata', {'id': 'root'}, {**renewed, 'key': 'x' * 43},
            headers={'Authorization': 'Bearer ' + renewed['token']})
        self.assertEqual(status, 500)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.AuthTokenExpired')

    def test_category_images_are_public_native512px_tiles(self):
        for name in ('tracks', 'artists', 'albums', 'playlists', 'channels'):
            status, raw = self.request('GET', '/sonos-assets/category-' + name + '.png?v=browse-v1')
            self.assertEqual(status, 200)
            self.assertEqual(raw[:8], b'\x89PNG\r\n\x1a\n')
            self.assertEqual(struct.unpack('>II', raw[16:24]), (512, 512))

    def test_native_media_supports_head_range_and_revocation_without_queue_replacement(self):
        audio = Path(self.directory.name) / 'sonos.mp3'
        audio.write_bytes(b'ID3' + b'a' * 253)
        row = self.a.db.execute("SELECT 'audio/mpeg' AS mime_type").fetchone()
        self.library.music = SimpleNamespace(_track_file=lambda tid: (row, str(audio)))
        login = self.linked_sonos()
        ident = self.http.sonos.object_id('track', 1)
        status, root = self.soap('getMediaURI', {'id': ident}, login)
        self.assertEqual(status, 200)
        parsed = urlsplit(root.findtext('.//{' + NS + '}getMediaURIResult'))
        route = parsed.path + '?' + parsed.query
        self.assertEqual(self.request('GET', route, headers={'Range': 'bytes=0-9'}), (206, audio.read_bytes()[:10]))
        self.assertEqual(self.request('HEAD', route), (200, b''))
        self.assertEqual(self.last_headers['Content-Length'], '256')
        family = self.http.sonos.auth.identity(login['token'], self.home)['family']
        NativeSessions(self.a).revoke(self.uid, family)
        self.assertEqual(self.request('GET', route)[0], 403)

    def test_sonos_cannot_use_plaintext_or_disable_existing_alexa(self):
        self.assertEqual(self.soap('getAppLink', {'householdId': self.home}, headers={'X-Forwarded-Proto': 'http'})[0], 400)

    def test_smapi_transport_diagnostics_do_not_log_raw_headers_or_body(self):
        cases = (({'Content-Type': 'private-invalid-type'}, 'content-type'),
                 ({'Content-Length': 'private-invalid-length'}, 'content-length'),
                 ({'X-Forwarded-Proto': 'http'}, 'https-required'))
        for headers, reason in cases:
            with self.subTest(reason=reason):
                with self.assertLogs('app.sonos_http', level='WARNING') as logged:
                    status, root = self.soap('getAppLink', {'householdId': 'private-body-household'},
                        headers={**headers, 'User-Agent': 'private-user-agent'})
                self.assertEqual(status, 400)
                text = '\n'.join(logged.output)
                self.assertIn('status=400 reason=' + reason + ' client=other', text)
                for secret in ('private-user-agent', 'private-body-household',
                               'private-invalid-type', 'private-invalid-length'):
                    self.assertNotIn(secret, text)

    def test_startup_response_is_logged_only_after_the_http_write_completes(self):
        body = request('getAppLink', {'householdId': 'private-body-household'})
        headers = Message()
        for key, value in {'Content-Length': str(len(body)), 'Content-Type': 'text/xml',
                           'SOAPAction': NS + '#getAppLink', 'User-Agent': 'private-user-agent'}.items():
            headers[key] = value
        events = []
        handler = SimpleNamespace(headers=headers, rfile=BytesIO(body), client_address=('127.0.0.1', 1),
                                  send=lambda *args: events.append('write-completed'))
        def emit(message, *args):
            events.append(message % args)
        with patch.object(sonos_http, 'service', return_value=self.http.sonos), \
                patch.object(sonos_http.LOG, 'warning', side_effect=emit):
            self.assertTrue(sonos_http.post(handler, '/api/v1/sonos/smapi'))
        self.assertEqual(events[0], 'write-completed')
        self.assertIn('response written: operation=getAppLink status=200 client=other', events[1])
        self.assertNotIn('private-', ''.join(events))

    def test_startup_socket_failures_use_fixed_labels_without_claiming_a_completed_write(self):
        for kind in (BrokenPipeError, ConnectionResetError, TimeoutError):
            with self.subTest(reason=kind.__name__):
                body = request('getAppLink', {'householdId': 'private-body-household'})
                headers = Message()
                for key, value in {'Content-Length': str(len(body)), 'Content-Type': 'text/xml',
                                   'SOAPAction': NS + '#getAppLink'}.items():
                    headers[key] = value
                def failed_write(*args):
                    raise kind('private-socket-error')
                handler = SimpleNamespace(headers=headers, rfile=BytesIO(body),
                    client_address=('127.0.0.1', 1), send=failed_write)
                with patch.object(sonos_http, 'service', return_value=self.http.sonos):
                    with self.assertLogs('app.sonos_http', level='WARNING') as logged:
                        with self.assertRaises(kind):
                            sonos_http.post(handler, '/api/v1/sonos/smapi')
                text = '\n'.join(logged.output)
                self.assertIn('reason=' + kind.__name__, text)
                self.assertNotIn('response written:', text)
                self.assertNotIn('private-', text)

    def test_disabled_sonos_preserves_basic_alexa_and_brand_assets(self):
        self.http.sonos = None
        self.assertEqual(self.request('GET', '/api/v1/sonos/config')[0], 503)
        self.assertEqual(self.request('GET', '/api/v1/alexa/config')[0], 200)
        status, art = self.request('GET', '/sonos-assets/logo.png')
        self.assertEqual(status, 200)
        self.assertTrue(art.startswith(b'\x89PNG'))
        status, raw = self.request('GET', '/sonos-assets/localization.json')
        self.assertEqual(status, 200)
        localization = json.loads(raw)
        for locale in localization.values():
            for key in ('service-summary', 'service-description', 'service-promo'):
                self.assertTrue(locale['common'][key].strip())
            self.assertLessEqual(len(locale['common']['service-summary']), 160)
            self.assertTrue({'ARRIFY_LINK', 'ARRIFY_LIBRARY', 'ARRIFY_AUDIO_FORMAT'} <= locale['integration'].keys())
            for key in ('Error5Message', 'Error6Message'):
                self.assertTrue(locale['integration'][key].strip())
                self.assertLessEqual(len(locale['integration'][key]), 125)
        status, data = self.request('GET', '/sonos-assets/arrify-brand-assets.zip')
        self.assertEqual(status, 200)
        with ZipFile(BytesIO(data)) as archive:
            self.assertIn('Arrify Sonos/full-logo.svg', archive.namelist())
            self.assertIn('Arrify Sonos/outfit-OFL.txt', archive.namelist())
            self.assertEqual(len(archive.namelist()), 14)
            self.assertEqual(json.loads(archive.read('Arrify Sonos/localization.json')), localization)
            for size in (20, 40, 80, 112, 200, 400):
                filename = 'service-logo-' + str(size) + '.png'
                status, image = self.request('GET', '/sonos-assets/' + filename)
                self.assertEqual(status, 200)
                self.assertTrue(image.startswith(b'\x89PNG\r\n\x1a\n'))
                self.assertEqual(struct.unpack('>II', image[16:24]), (size, size))
                self.assertEqual(archive.read('Arrify Sonos/' + filename), image)

    def test_usage_endpoint_requires_native_authentication_and_refreshes_without_browser_credentials(self):
        route = '/api/v1/sonos/reporting/v2.1/timePlayed'
        ident = self.http.sonos.object_id('track', 1)
        report = {'items': [{'objectId': ident, 'type': 'final', 'durationPlayedMillis': 30000}]}
        self.assertEqual(self.request('POST', route, report)[0], 401)
        login = self.linked_sonos()
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'native-playback'}
        self.assertEqual(self.request('POST', route, report, headers)[0], 200)
        self.assertEqual(self.request('POST', '/api/v1/sonos/reporting/v2.1', report, headers)[0], 200)
        self.clock += 3601
        self.assertEqual(self.request('POST', route, report, headers)[0], 401)
        status, root = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 200)
        headers['Authorization'] = 'Bearer ' + root.findtext('.//{' + NS + '}authToken')
        self.assertEqual(self.request('POST', route, report, headers)[0], 200)

    def test_encoded_program_report_uses_the_same_session_as_get_requests(self):
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        login = self.linked_sonos()
        radio = self.http.sonos.radio
        user = self.http.sonos.auth.identity(login['token'], self.home)
        container = radio.program(user, radio.channels(user)[0])['id']
        base = '/api/v1/sonos/radio/v2.1/' + quote(container, safe='')
        self.assertIn('%3A', base)
        headers = {'Authorization': 'Bearer ' + login['token'],
                   'X-Sonos-Playback-Id': 'encoded-program-session'}
        self.assertEqual(self.request('GET', base + '/context', headers=headers)[0], 200)
        status, window = self.request('GET', base + '/itemWindow', headers=headers)
        self.assertEqual(status, 200)
        item = json.loads(window)['items'][0]['id']
        report = {'items': [{'id': item, 'type': 'final', 'durationPlayedMillis': 30000}]}
        for _ in range(2):
            self.assertEqual(self.request('POST', base + '/timePlayed', report, headers), (204, b''))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_usage_reports').fetchone()[0], 1)

    def test_pending_radio_metadata_uses_the_documented_retry_response_without_resetting_the_queue(self):
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        login = self.linked_sonos()
        radio = self.http.sonos.radio
        user = self.http.sonos.auth.identity(login['token'], self.home)
        container = radio.program(user, radio.channels(user)[0])['id']
        path = '/api/v1/sonos/radio/v2.1/' + quote(container, safe='') + '/itemWindow'
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'stable-cold-window'}
        with patch.object(radio, 'window', side_effect=DurationPending(future=True)):
            for _ in range(2):
                status, body = self.request('GET', path, headers=headers)
                self.assertEqual(status, 503)
                self.assertEqual(self.last_headers['Retry-After'], '5')
                error = json.loads(body)['error']
                self.assertEqual(error['code'], 503)
                self.assertEqual(error['errors'][0]['reason'], 'backendError')
        status, body = self.request('GET', path, headers=headers)
        self.assertEqual(status, 200)
        self.assertTrue(all(item['track']['durationMillis'] > 0 for item in json.loads(body)['items']))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_radio_restarts_with_same_receiver_id_after_queue_and_access_expire(self):
        from app.speaker_queues import QUEUE_SECONDS
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        login = self.linked_sonos()
        service = self.http.sonos
        self.addCleanup(service.close)
        user = service.auth.identity(login['token'], self.home)
        container = service.radio.program(user, service.radio.channels(user)[0])['id']
        base = '/api/v1/sonos/radio/v2.1/' + quote(container, safe='')
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'persistent-living-room'}

        def start():
            status, raw = self.request('GET', base + '/context?contextVersion=&queueVersion=', headers=headers)
            self.assertEqual(status, 200)
            context = json.loads(raw)
            status, raw = self.request('GET', base + '/itemWindow?' + urlencode({
                'reason': 'load', 'isExplicit': 'true', 'contextVersion': context['contextVersion'],
                'itemId': '', 'queueVersion': '', 'upcomingWindowSize': 1}), headers=headers)
            self.assertEqual(status, 200)
            return json.loads(raw)

        original = start()
        self.clock += QUEUE_SECONDS + 1
        self.assertEqual(self.request('GET', base + '/context', headers=headers)[0], 401)
        status, response = self.soap('refreshAuthToken', login=login)
        self.assertEqual(status, 200)
        headers['Authorization'] = 'Bearer ' + response.findtext('.//{' + NS + '}authToken')
        restarted = start()
        self.assertNotEqual(original['contextVersion'], restarted['contextVersion'])
        self.assertNotEqual(original['items'][0]['id'], restarted['items'][0]['id'])
        self.assertTrue(all(item['track']['durationMillis'] > 0 for item in restarted['items']))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_families').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_radio_refresh_retries_keep_occurrences_and_reports_idempotent(self):
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        login = self.linked_sonos()
        radio = self.http.sonos.radio
        user = self.http.sonos.auth.identity(login['token'], self.home)
        container = radio.program(user, radio.channels(user)[0])['id']
        base = '/api/v1/sonos/radio/v2.1/' + quote(container, safe='')
        headers = {'Authorization': 'Bearer ' + login['token'], 'X-Sonos-Playback-Id': 'refresh-radio'}
        def read(path):
            status, raw = self.request('GET', path, headers=headers)
            self.assertEqual(status, 200)
            return json.loads(raw)
        context = read(base + '/context?contextVersion=&queueVersion=')
        load = base + '/itemWindow?' + urlencode({'reason': 'load', 'isExplicit': 'true',
            'itemId': '', 'contextVersion': context['contextVersion'], 'queueVersion': '',
            'upcomingWindowSize': 2})
        window = read(load)
        first, second = [item['id'] for item in window['items'][:2]]
        next_window = base + '/itemWindow?' + urlencode({'itemId': second, 'isExplicit': 'true',
            'reason': 'refresh', 'previousWindowSize': 1, 'upcomingWindowSize': 1})
        expected = read(next_window)
        report = {'reportId': 'skipped-first', 'items': [
            {'id': first, 'type': 'final', 'durationPlayedMillis': 30000, 'wasSkipped': True}]}
        self.assertEqual(self.request('POST', base + '/timePlayed', report, headers), (204, b''))
        # Ordinary browser logout must not revoke the separate Sonos family.
        from app.listening import Listening
        Listening(SimpleNamespace(a=self.a, load=lambda uid: {'current': None, 'position': 0})).logout(
            self.uid, {}, self.a.digest(self.web))
        for elapsed in (3601, 3601, 3601):
            self.clock += elapsed
            for path in ('/api/v1/sonos/browse', base + '/context', base + '/version', next_window):
                self.assertEqual(self.request('GET', path, headers=headers)[0], 401)
            self.assertEqual(self.request('POST', base + '/timePlayed', report, headers)[0], 401)
            # Model a lost refresh reply followed by another controller retry.
            self.assertEqual(self.soap('refreshAuthToken', login=login)[0], 200)
            status, response = self.soap('refreshAuthToken', login=login)
            self.assertEqual(status, 200)
            self.assertEqual(response.findtext('.//{' + NS + '}privateKey'), login['key'])
            headers['Authorization'] = 'Bearer ' + response.findtext('.//{' + NS + '}authToken')
            self.assertEqual(read(next_window), expected)
            self.assertEqual(read(load), window)
            for path in ('/api/v1/sonos/browse', base + '/context', base + '/version'):
                read(path)
            self.assertEqual(self.request('POST', base + '/timePlayed', report, headers), (204, b''))
        self.assertTrue(all(item['track']['durationMillis'] > 0 for item in expected['items']))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_families').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_usage_reports').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_channel_images_are_public_pngs_versioned_from_existing_instance_artwork(self):
        artwork = self.http.sonos.artwork
        artwork.directory = Path(self.directory.name) / 'channel-artwork'
        artwork.directory.mkdir()
        (artwork.directory / 'the-spectrum.webp').write_bytes(WEBP)
        url = urlsplit(artwork.url('the-spectrum'))
        status, image = self.request('GET', url.path + '?' + url.query)
        self.assertEqual(status, 200)
        self.assertEqual(self.last_headers['Content-Type'], 'image/png')
        self.assertEqual(struct.unpack('>II', image[16:24]), (512, 512))
        self.assertEqual(image, artwork.image('the-spectrum')[0])
        self.assertEqual(self.request('GET', url.path + '?v=wrong-version')[0], 404)
        self.assertEqual(self.request('GET', url.path + '?file=other')[0], 400)
        self.assertEqual(self.request('GET', '/sonos-assets/channels/unknown.png')[0], 404)

    def test_real_http_channel_switch_loads_a_new_start_and_replays_a_retry(self):
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': slug, 'name': name, 'section': 'channels'} for slug, name in
                (('sirius-thebridge', 'The Bridge'), ('the-spectrum', 'The Spectrum'))],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        login = self.linked_sonos()
        radio = self.http.sonos.radio
        user = self.http.sonos.auth.identity(login['token'], self.home)
        bases = ['/api/v1/sonos/radio/v2.1/' + quote(radio.program(user, row)['id'], safe='')
                 for row in radio.channels(user)]
        headers = {'Authorization': 'Bearer ' + login['token'],
                   'X-Sonos-Playback-Id': 'same-playback-across-stations'}
        def read(path):
            status, raw = self.request('GET', path, headers=headers)
            self.assertEqual(status, 200)
            return json.loads(raw)
        def start(base):
            context = read(base + '/context?contextVersion=&queueVersion=')
            path = base + '/itemWindow?' + urlencode({'reason': 'load', 'isExplicit': 'true',
                'itemId': '', 'contextVersion': context['contextVersion'], 'queueVersion': '',
                'previousWindowSize': 9, 'upcomingWindowSize': 10})
            return path, read(path)
        bridge, spectrum = bases
        _, first = start(bridge)
        start(spectrum)
        path, returned = start(bridge)
        self.assertNotEqual(first['items'][0]['id'], returned['items'][0]['id'])
        self.assertEqual(returned, read(path))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 2)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
