"""Actual HTTP native relay, media ranges, revocation and optional startup."""
import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import urlsplit
import test_alexa
from app.alexa import AlexaIntegration
from app.alexa_music import NativeMusic
from app.alexa_music_adapter import relay_headers
from app.alexa_music_relay import MusicRelayVerifier
from app.alexa_transport import envelope
from app.native_auth import NativeSessions


class NativeMusicHTTPTests(test_alexa.AlexaHTTPTests):
    def setUp(self):
        super().setUp()
        integration = self.http.alexa
        integration.music = NativeMusic(integration, {'test-track-1': {'kind': 'song', 'query': 'First song'}})
        integration.music_relay = MusicRelayVerifier(self.a, 's' * 43)
        self.serial = 0

    def event(self, namespace, action, **payload):
        self.serial += 1
        return {'header': {'namespace': namespace, 'name': action, 'payloadVersion': '1.0',
                           'messageId': 'http-message-' + str(self.serial)},
                'payload': {'requestContext': {'user': {'id': 'amazon-user', 'accessToken':
                    envelope(test_alexa.CONFIG['origin'], self.tokens['access_token'])}}, **payload}}

    def relay(self, event):
        headers = relay_headers('s' * 43, json.dumps(event).encode())
        return self.request('POST', '/api/v1/alexa/music', event, headers)

    def search_event(self):
        return self.event('Alexa.Media.Search', 'GetPlayableContent',
                          selectionCriteria={'attributes': [{'type': 'TRACK', 'entityId': 'test-track-1'}]})

    def test_native_relay_cannot_be_used_unsigned_or_replayed(self):
        event = self.search_event()
        self.assertEqual(self.request('POST', '/api/v1/alexa/music', event)[0], 403)
        headers = relay_headers('s' * 43, json.dumps(event).encode())
        status, body = self.request('POST', '/api/v1/alexa/music', event, headers)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)['header']['name'], 'GetPlayableContent.Response')
        self.assertNotIn(self.tokens['access_token'].encode(), body)
        self.assertEqual(self.request('POST', '/api/v1/alexa/music', event, headers)[0], 403)

    def test_native_music_audio_supports_ranges_head_and_immediate_revocation(self):
        audio = Path(self.directory.name) / 'native-fixture.mp3'
        audio.write_bytes(b'ID3' + b'b' * 253)
        row = self.a.db.execute("SELECT 'audio/mpeg' AS mime_type").fetchone()
        self.library.music = SimpleNamespace(_track_file=lambda tid: (row, str(audio)))
        status, result = self.relay(self.search_event())
        self.assertEqual(status, 200)
        content = json.loads(result)['payload']['content']['id']
        status, result = self.relay(self.event('Alexa.Media.Playback', 'Initiate', contentId=content))
        self.assertEqual(status, 200)
        method = json.loads(result)['payload']['playbackMethod']
        item = method['firstItem']
        status, viewed = self.relay(self.event('Alexa.Media.PlayQueue', 'GetView', currentItemReference={
            'namespace': 'Alexa.Audio.PlayQueue', 'name': 'item',
            'value': {'contentId': content, 'queueId': method['id'], 'id': item['id']}}))
        self.assertEqual(status, 200)
        viewed = json.loads(viewed)
        self.assertEqual(viewed['header']['namespace'], 'Alexa.Audio.PlayQueue')
        self.assertEqual([row['id'] for row in viewed['payload']['items']], [item['id']])
        url = urlsplit(item['stream']['uri'])
        path = url.path + '?' + url.query
        self.assertEqual(self.request('GET', path, headers={'Range': 'bytes=0-9'}), (206, audio.read_bytes()[:10]))
        self.assertEqual(self.request('HEAD', path), (200, b''))
        self.assertEqual(self.last_headers['Content-Length'], '256')
        family = self.auth.identity(self.tokens['access_token'])['family']
        NativeSessions(self.a).revoke(self.uid, family)
        self.assertEqual(self.request('GET', path)[0], 403)

    def test_native_backend_requires_scoped_account_authorization(self):
        event = self.search_event()
        self.assertEqual(self.request('POST', '/api/v1/alexa/music/playback', event)[0], 401)
        for access in (self.web, self.tokens['refresh_token']):
            self.assertEqual(self.request('POST', '/api/v1/alexa/music/playback', event,
                                         {'Authorization': 'Bearer ' + access})[0], 401)

    def test_invalid_native_configuration_preserves_the_existing_custom_skill(self):
        with patch('sys.stderr'):
            integration = AlexaIntegration(self.s, {**test_alexa.CONFIG, 'music_enabled': True,
                                                     'music_catalog_file': '/missing/catalog.private.json'})
        self.assertIsNone(integration.music)
        self.assertTrue(integration.public()['enabled'])
        self.assertEqual(integration.auth.identity(self.tokens['access_token'])['id'], self.uid)
        with patch('sys.stderr'):
            invalid = AlexaIntegration(self.s, {**test_alexa.CONFIG, 'music_enabled': True,
                                               'music_allowed_servers': ['http://demo.example.com']})
        self.assertIsNone(invalid.music)
        self.assertTrue(invalid.public()['enabled'])

    def test_disabled_native_endpoint_does_not_disable_custom_linking(self):
        self.http.alexa.music = None
        self.http.alexa.music_relay = None
        self.assertEqual(self.relay(self.search_event())[0], 503)
        self.assertEqual(self.request('GET', '/api/v1/alexa/config')[0], 200)
