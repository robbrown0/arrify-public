"""Real HTTPS-proxy HTTP linking, SOAP, byte ranges and immediate revocation."""
import http.client
from email.message import Message
from io import BytesIO
import json
import struct
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import urlsplit
from xml.etree import ElementTree as E
from zipfile import ZipFile
import test_alexa
from app import sonos_http
from app.native_auth import NativeSessions
from app.sonos_service import SonosService, NS
from test_sonos_service import request


class SonosHTTPTests(test_alexa.AlexaHTTPTests):
    def setUp(self):
        super().setUp()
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

    def test_native_linking_requires_the_signed_in_web_session_and_csrf(self):
        self.assertEqual(self.request('GET', '/sonos/link')[0], 200)
        link = self.http.sonos.auth.begin(self.home)
        self.assertEqual(self.request('POST', '/api/v1/sonos/authorize', {'code': link['linkCode']},
                                     {'Origin': test_alexa.CONFIG['origin']})[0], 403)
        headers = {'Cookie': 'arrify_session=' + self.web, 'Origin': test_alexa.CONFIG['origin']}
        self.assertEqual(self.request('POST', '/api/v1/sonos/authorize', {'code': link['linkCode']}, headers)[0], 403)
        login = self.linked_sonos()
        self.assertEqual(self.soap('getMetadata', {'id': 'root'}, login)[0], 200)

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
