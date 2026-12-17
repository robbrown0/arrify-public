"""Buffered Sonos playback is observed independently of open audio transfers."""
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from urllib.parse import parse_qs, urlsplit

from app.alexa import AlexaIntegration, configuration
from app.alexa_sonos import SonosObserver, players, query, SERVICE, PATH, XML_LIMIT
from app.edgewatch import snapshot, dispatch, PREFIX
from app.native_auth import NativeSessions
from test_alexa import Fixture, CONFIG


class SonosPlaybackTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.reply = self.play('play', kind='song', query='First song')
        self.uri = self.reply['play']['url']
        self.position = {'TrackURI': self.uri, 'RelTime': '0:06:58', 'TrackDuration': '0:00:00'}
        self.transport = {'CurrentTransportState': 'PLAYING'}
        self.tick = 100
        self.get = Mock(side_effect=lambda host, action, deadline:
            dict(self.position if action == 'GetPositionInfo' else self.transport))
        self.observer = SonosObserver(self.playback, CONFIG['origin'],
            [{'address': '192.168.1.167', 'name': 'Bedroom'}], get=self.get,
            clock=lambda: self.clock, monotonic=lambda: self.tick)
        self.s.alexa = SimpleNamespace(sonos=self.observer, playback=self.playback)
        self.s.listening = SimpleNamespace(load=lambda uid: {})
        self.s.audiobooks = None
        self.library.tracks[1]['duration'] = 11119

    def test_buffered_playback_without_callbacks_or_open_streams_is_read_only(self):
        before = self.a.db.total_changes
        self.assertEqual(self.s.active_streams.snapshot()['items'], [])
        row = snapshot(self.s, self.clock)['sessions'][0]
        self.assertEqual((row['source'], row['client_type'], row['device'], row['output']),
                         ('alexa', 'alexa', 'Bedroom', 'Sonos'))
        self.assertTrue(row['playing'])
        self.assertEqual((row['position_seconds'], row['duration_seconds']), (418, 11119))
        self.assertEqual(row['user']['id'], self.uid)
        self.assertEqual(row['title'], 'First song')
        self.assertEqual(self.a.db.total_changes, before)
        state = json.loads(self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0])
        self.assertFalse(state['playing'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        exported = json.dumps(row)
        for secret in (self.uri, parse_qs(urlsplit(self.uri).query)['grant'][0],
                       self.tokens['access_token'], self.auth.identity(self.tokens['access_token'])['family'],
                       'echo-one', state['current']['token'], '192.168.1.167'):
            self.assertNotIn(secret, exported)
        self.assertNotIn('grant=', json.dumps(self.observer.cached))
        self.assertEqual([call.args[1] for call in self.get.call_args_list], ['GetPositionInfo', 'GetTransportInfo'])

    def test_cached_observation_does_not_renew_presence_and_revocation_is_immediate(self):
        first = self.observer.snapshot()[0]
        self.clock += 2
        self.tick += 2
        self.assertEqual(self.observer.snapshot()[0]['seen'], first['seen'])
        self.assertEqual(self.get.call_count, 2)
        NativeSessions(self.a).revoke(self.uid, self.auth.identity(self.tokens['access_token'])['family'])
        self.assertEqual(self.observer.snapshot(), [])
        self.assertEqual(self.get.call_count, 2)

    def test_replaced_queue_item_is_not_exported_from_cache(self):
        self.observer.snapshot()
        self.play('play', kind='song', query='Other song')
        self.assertEqual(self.observer.snapshot(), [])
        self.assertEqual(self.get.call_count, 2)

    def test_actual_buffered_item_can_outlive_url_expiry(self):
        self.clock += 3601
        grant = parse_qs(urlsplit(self.uri).query)['grant'][0]
        with self.assertRaises(PermissionError):
            self.playback.stream_identity(grant, 1, 'audio')
        self.assertEqual(self.observer.snapshot()[0]['state'], 'playing')

    def test_pause_stop_and_failed_poll_replace_previous_observations(self):
        self.observer.snapshot()
        self.tick += 5
        self.transport['CurrentTransportState'] = 'PAUSED_PLAYBACK'
        row = snapshot(self.s, self.clock)['sessions'][0]
        self.assertFalse(row['playing'])
        self.assertEqual(row['state'], 'paused')
        self.tick += 5
        self.transport['CurrentTransportState'] = 'STOPPED'
        self.assertEqual(self.observer.snapshot(), [])
        self.tick += 5
        self.transport['CurrentTransportState'] = 'PLAYING'
        self.assertTrue(self.observer.snapshot())
        self.tick += 5
        self.get.side_effect = TimeoutError()
        self.assertEqual(self.observer.snapshot(), [])

    def test_stale_cache_and_clock_reversal_are_not_playing(self):
        self.observer.snapshot()
        self.clock += 20
        self.assertEqual(self.observer.snapshot(), [])
        self.clock -= 21
        self.assertEqual(self.observer.snapshot(), [])

    def test_other_media_origins_and_forged_grants_are_not_listeners(self):
        for uri in ('http://' + self.uri[8:], self.uri.replace('music.example.com', 'foreign.example'),
                    self.uri.replace('music.example.com', 'user:pass@music.example.com'),
                    self.uri + '#fragment', self.uri + '&other=1', self.uri + '&grant=duplicate',
                    self.uri.replace('/audio/1.mp3', '/audio/2.mp3'),
                    self.uri.split('?')[0] + '?grant=forged'):
            with self.subTest(uri=uri.split('?')[0]):
                self.position['TrackURI'] = uri
                self.tick += 5
                self.assertEqual(self.observer.snapshot(), [])

    def test_native_and_alexa_queues_export_as_independent_sessions(self):
        native = {'current': 3, 'position': 10, 'listening': {'owner': 'owner', 'epoch': 1,
            'intent': 2, 'ack': 2, 'seen': self.clock, 'observed': 'playing', 'device_name': 'iPhone'}}
        self.s.listening.load = lambda uid: native if uid == self.uid else {}
        result = snapshot(self.s, self.clock)
        self.assertEqual(result['summary'], {'sessions': 2, 'playing': 2})
        self.assertEqual({row['source'] for row in result['sessions']}, {'alexa', 'library'})
        self.assertEqual(len({row['session_id'] for row in result['sessions']}), 2)

    def test_buffered_cover_remains_current_without_an_audio_transfer(self):
        path = PREFIX + '/artwork/' + str(self.uid) + '/music/1'
        from pathlib import Path
        secret = Path(self.directory.name) / 'secrets/edgewatch-token'
        secret.parent.mkdir(exist_ok=True)
        secret.write_text('e' * 48)
        handler = SimpleNamespace(server=self.s, headers={'Authorization': 'Bearer ' + 'e' * 48}, artwork=Mock())
        dispatch(handler, path)
        handler.artwork.assert_called_once_with(1, {'grant': ['integration']})

    def test_bad_optional_config_keeps_alexa_enabled(self):
        configured = configuration({'enabled': True, 'client_id': CONFIG['client_id'],
            'redirect_uris': CONFIG['redirect_uris'], 'sonos_players': 'invalid'}, CONFIG['origin'])
        with patch('sys.stderr'):
            integration = AlexaIntegration(self.s, configured)
        self.assertEqual(integration.sonos.players, ())
        self.assertTrue(integration.public()['enabled'])


class SonosTransportTests(unittest.TestCase):
    def test_config_is_limited_to_explicit_lan_addresses_and_fixed_port(self):
        self.assertEqual(players(None), ())
        self.assertEqual(players([{'address': '10.0.0.5', 'name': ' Office '}])[0]['name'], 'Office')
        for address in ('127.0.0.1', '169.254.169.254', '8.8.8.8', '192.0.0.1', 'speaker.local',
                        'http://192.168.1.2', '192.168.1.2:22', '::1', 123):
            with self.subTest(address=address), self.assertRaises(ValueError):
                players([{'address': address, 'name': 'Speaker'}])
        row = {'address': '192.168.1.2', 'name': 'Speaker'}
        for value in ('invalid', [row] * 5, [row, row], [{**row, 'action': 'Play'}], [{**row, 'name': '\n'}]):
            with self.assertRaises(ValueError):
                players(value)

    def test_http_has_fixed_read_only_actions_bounds_and_no_redirects(self):
        for action in ('Play', 'Pause', 'SetAVTransportURI'):
            with self.assertRaises(ValueError), patch('app.alexa_sonos.http.client.HTTPConnection') as connection:
                query('192.168.1.2', action, time.monotonic() + 1)
            connection.assert_not_called()
        action = 'GetPositionInfo'
        xml = ('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
               '<u:' + action + 'Response xmlns:u="' + SERVICE + '"><RelTime>0:01:02</RelTime>'
               '</u:' + action + 'Response></s:Body></s:Envelope>').encode()
        with patch('app.alexa_sonos.http.client.HTTPConnection') as factory, patch('app.alexa_sonos.threading.Timer'):
            connection = factory.return_value
            response = connection.getresponse.return_value
            response.status, response.read.return_value = 200, xml
            self.assertEqual(query('192.168.1.2', action, time.monotonic() + 1), {'RelTime': '0:01:02'})
            self.assertEqual(factory.call_args.args, ('192.168.1.2', 1400))
            self.assertEqual(connection.request.call_args.args[:2], ('POST', PATH))
            for raw in (b'<!DOCTYPE x>' + xml, b'<!ENTITY x "x">' + xml, b'x' * (XML_LIMIT + 1),
                        xml.replace(b'<RelTime>', b'\x00<RelTime>')):
                response.read.return_value = raw
                with self.assertRaises(ValueError):
                    query('192.168.1.2', action, time.monotonic() + 1)
            response.status = 302
            with self.assertRaises(ValueError):
                query('192.168.1.2', action, time.monotonic() + 1)

    def test_slow_drip_headers_cannot_extend_deadline(self):
        class SlowHeaders(BaseHTTPRequestHandler):
            def do_POST(self):
                try:
                    for byte in b'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n':
                        self.wfile.write(bytes([byte]))
                        self.wfile.flush()
                        time.sleep(.02)
                except OSError:
                    pass
            def log_message(self, *args):
                pass
        server = ThreadingHTTPServer(('127.0.0.1', 0), SlowHeaders)
        worker = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .01}, daemon=True)
        worker.start()
        original = http.client.HTTPConnection
        def local_connection(address, port, timeout):
            return original('127.0.0.1', server.server_port, timeout=timeout)
        started = time.monotonic()
        try:
            with patch('app.alexa_sonos.http.client.HTTPConnection', side_effect=local_connection):
                with self.assertRaises((OSError, http.client.HTTPException)):
                    query('192.168.1.2', 'GetPositionInfo', started + .08)
            self.assertLess(time.monotonic() - started, .5)
        finally:
            server.shutdown()
            server.server_close()
            worker.join(1)
