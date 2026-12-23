"""Alexa privacy, revocation, queue continuity and protocol regressions."""
import base64
from email.message import Message
import hashlib
import http.client
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlencode, urlsplit
from xml.etree import ElementTree

from app.accounts import Accounts
from app.alexa import AlexaIntegration, configuration
from app.alexa_auth import AlexaAuth, OAuthError
from app.alexa_playback import AlexaPlayback
from app.alexa_sonos_control import metadata as sonos_metadata
from app import alexa_skill, alexa_transport
from app.connections import ActiveStreams
from app.native_auth import NativeError, NativeSessions
from app.playlists import Playlists

PASSWORD = 'correct horse battery staple'
REDIRECT = 'https://pitangui.amazon.com/api/skill/link/TESTVENDOR'
CONFIG = {'origin': 'https://music.example.com', 'client_id': 'arrify-alexa', 'redirect_uris': [REDIRECT]}


class Fixture(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.a = Accounts(self.directory.name)
        self.addCleanup(self.a.db.close)
        self.a.register('alice', PASSWORD, 'alice@example.com')
        self.a.approve('alice')
        self.a.register('bobby', PASSWORD, 'bobby@example.com')
        self.a.approve('bobby', admin=True)
        self.web = self.a.login('alice', PASSWORD)
        self.uid = self.a.identity(self.web, 'web')['id']
        self.other = self.a.db.execute("SELECT id FROM users WHERE username='bobby'").fetchone()[0]
        self.clock = int(time.time())
        self.auth = AlexaAuth(self.a, dict(CONFIG), now=lambda: self.clock)
        self.library = SimpleNamespace(index_lock=threading.RLock(), tracks={
            1: {'id': 1, 'title': 'First song', 'artist': 'Artist One', 'album': 'First album', 'album_id': 'album-one'},
            2: {'id': 2, 'title': 'Second song', 'artist': 'Artist One', 'album': 'First album', 'album_id': 'album-one'},
            3: {'id': 3, 'title': 'Other song', 'artist': 'Artist Two', 'album': 'Other album', 'album_id': 'album-two'},
        }, collections=lambda: [], album_ids=lambda album: [1, 2] if album == 'album-one' else [3])
        self.library.track = lambda tid: self.library.tracks[int(tid)]
        self.s = SimpleNamespace(accounts=self.a, library=self.library, player=SimpleNamespace(),
            stream_grants=SimpleNamespace(key=b'x' * 32), active_streams=ActiveStreams())
        self.playback = AlexaPlayback(self.s, self.auth, now=lambda: self.clock)
        self.verifier = secrets.token_urlsafe(48)
        self.params = {'client_id': CONFIG['client_id'], 'redirect_uri': REDIRECT, 'response_type': 'code',
            'scope': 'music:play', 'code_challenge_method': 'S256', 'state': 'opaque-amazon-state',
            'code_challenge': base64.urlsafe_b64encode(hashlib.sha256(self.verifier.encode()).digest()).decode().rstrip('=')}

    def code(self):
        redirect = self.auth.authorize(self.uid, self.web, self.params)
        parsed = parse_qs(urlsplit(redirect).query)
        self.assertEqual(parsed['state'], [self.params['state']])
        server, code = alexa_transport.unpack(parsed['code'][0])
        self.assertEqual(server, CONFIG['origin'])
        return code

    def exchange(self, code=None, **kwargs):
        return self.auth.token({'client_id': CONFIG['client_id'], 'grant_type': 'authorization_code',
            'code': code or self.code(), 'code_verifier': self.verifier, 'redirect_uri': REDIRECT, **kwargs})

    def linked(self):
        self.tokens = self.exchange()
        return self.tokens['access_token']

    def play(self, action, **kwargs):
        return self.playback.command(self.tokens['access_token'], {'action': action, 'device_id': 'echo-one',
            'request_id': secrets.token_hex(12), **kwargs})


class AccountLinkTests(Fixture):
    def test_code_is_single_use_and_preserves_opaque_state(self):
        code = self.code()
        result = self.exchange(code)
        self.assertEqual(self.auth.identity(result['access_token'])['id'], self.uid)
        with self.assertRaises(OAuthError):
            self.exchange(code)

    def test_pkce_mismatch_cannot_redeem_code(self):
        code = self.code()
        with self.assertRaises(OAuthError):
            self.exchange(code, code_verifier='x' * 43)
        self.exchange(code)

    def test_expired_code_and_redirect_substitution_fail(self):
        code = self.code()
        with self.assertRaises(OAuthError):
            self.exchange(code, redirect_uri=REDIRECT + '/evil')
        self.clock += 301
        with self.assertRaises(OAuthError):
            self.exchange(code)

    def test_consent_rejects_unknown_scope_client_redirect_and_non_pkce(self):
        for change in [{'scope': 'admin'}, {'client_id': 'other'}, {'redirect_uri': 'https://evil.example.com'},
                       {'code_challenge_method': 'plain'}, {'state': ''}]:
            with self.subTest(change=change), self.assertRaises(OAuthError):
                self.auth.authorize(self.uid, self.web, {**self.params, **change})

    def test_revoking_browser_before_exchange_revokes_pending_code(self):
        code = self.code()
        self.a.db.execute('DELETE FROM sessions WHERE digest=?', (self.a.digest(self.web),))
        with self.assertRaises(OAuthError):
            self.exchange(code)

    def test_alexa_credentials_cannot_authenticate_native_or_web_apis(self):
        self.linked()
        for value in self.tokens['access_token'], self.tokens['refresh_token']:
            for kind in ['web', 'native']:
                with self.subTest(kind=kind), self.assertRaises(PermissionError):
                    self.a.identity(value, kind)
        with self.assertRaises(NativeError):
            NativeSessions(self.a).refresh(self.tokens['refresh_token'])

    def test_existing_device_session_ui_can_revoke_alexa(self):
        access = self.linked()
        family = self.auth.identity(access)['family']
        devices = NativeSessions(self.a).sessions(self.uid)['items']
        self.assertIn('Alexa', [item['device_name'] for item in devices])
        NativeSessions(self.a).revoke(self.other, family)
        self.auth.identity(access)
        NativeSessions(self.a).revoke(self.uid, family)
        with self.assertRaises(OAuthError):
            self.auth.identity(access)

    def test_access_expiry_refresh_and_inactivity_limit(self):
        access = self.linked()
        self.clock += 3601
        with self.assertRaises(OAuthError):
            self.auth.identity(access)
        data = {'client_id': CONFIG['client_id'], 'grant_type': 'refresh_token',
                'refresh_token': self.tokens['refresh_token']}
        fresh = self.auth.token(data)
        self.auth.identity(fresh['access_token'])
        self.assertEqual(fresh['refresh_token'], self.tokens['refresh_token'])
        self.clock += 31 * 86400
        with self.assertRaises(OAuthError):
            self.auth.token(data)

    def test_account_freeze_and_session_reset_revoke(self):
        access = self.linked()
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(OAuthError):
            self.auth.identity(access)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        with self.assertRaises(OAuthError):
            self.auth.identity(access)

    def test_account_deletion_cascades_codes_access_and_echo_state(self):
        self.linked()
        self.play('play', kind='song', query='First song')
        self.code()
        self.a.delete_account(PASSWORD, user_id=self.uid)
        for table in ['alexa_codes', 'alexa_access', 'alexa_playback']:
            self.assertEqual(self.a.db.execute('SELECT count(*) FROM ' + table).fetchone()[0], 0)
        self.assertIsNotNone(self.a.db.execute('SELECT id FROM users WHERE id=?', (self.other,)).fetchone())


class EchoQueueTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.playlist = Playlists(self.a, self.library).edit(self.uid,
            {'name': 'Road trip', 'track_ids': [2, 1, 3], 'visibility': 'private'})['id']

    def state(self):
        return json.loads(self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0])

    def test_named_playlist_order_and_separate_phone_queue(self):
        self.a.db.execute('INSERT OR REPLACE INTO player VALUES(?,?)', (self.uid, '{"current":99}'))
        result = self.play('play', kind='playlist', query='Road trip')
        self.assertEqual(result['play']['title'], 'Second song')
        self.assertEqual(self.state()['ids'], [2, 1, 3])
        self.assertEqual(self.a.db.execute('SELECT state FROM player WHERE user_id=?', (self.uid,)).fetchone()[0], '{"current":99}')

    def test_private_playlists_of_other_accounts_are_inaccessible(self):
        Playlists(self.a, self.library).edit(self.other, {'name': 'Secret birthday', 'track_ids': [3], 'visibility': 'private'})
        with self.assertRaises(ValueError):
            self.play('play', kind='playlist', query='Secret birthday')

    def test_own_playlist_wins_over_same_named_shared_playlist(self):
        Playlists(self.a, self.library).edit(self.other, {'name': 'Road trip', 'track_ids': [3], 'visibility': 'shared'})
        result = self.play('play', kind='playlist', query='Road trip')
        self.assertEqual(result['play']['title'], 'Second song')

    def test_song_artist_album_and_spoken_title_by_artist(self):
        for kind, query, expected in [('song', 'First song', [1]), ('song', 'First song by Artist One', [1]),
            ('artist', 'Artist One', [1, 2]), ('album', 'First album', [1, 2])]:
            with self.subTest(kind=kind):
                self.play('play', kind=kind, query=query)
                self.assertEqual(self.state()['ids'], expected)

    def test_release_year_only_changes_speaker_display_metadata(self):
        track = self.library.tracks[1]
        track['release_year'] = 1985
        reply = self.play('play', kind='song', query='First song')
        self.assertEqual(reply['label'], 'First song')
        self.assertEqual(track['title'], 'First song')
        directive = alexa_skill.directive(reply, CONFIG['origin'])[0]
        self.assertEqual(directive['audioItem']['metadata']['title'], 'First song (1985)')
        for item, title in [(reply['play'], 'First song (1985)'),
                            (self.play('play', kind='song', query='Second song')['play'], 'Second song')]:
            xml = ElementTree.fromstring(sonos_metadata(item))
            self.assertEqual(xml.findtext('.//{http://purl.org/dc/elements/1.1/}title'), title)

    def test_nearly_finished_does_not_advance_until_actual_start(self):
        first = self.play('play', kind='playlist', query='Road trip')['play']
        queued = self.play('nearly_finished', token=first['token'])['play']
        self.assertEqual(self.state()['index'], 0)
        self.assertEqual(queued['expectedPreviousToken'], first['token'])
        self.play('started', token=queued['token'])
        self.assertEqual(self.state()['index'], 1)

    def test_album_disc_and_track_order_and_artist_qualification(self):
        self.library.tracks[1].update(track_number='2/10', disc_number='1')
        self.library.tracks[2].update(track_number='1/10', disc_number='1')
        self.play('play', kind='album', query='First album by Artist One')
        self.assertEqual(self.state()['ids'], [2, 1])

    def test_duplicate_recordings_across_albums_do_not_force_disambiguation(self):
        self.library.tracks[4] = dict(self.library.tracks[1], id=4, album='Greatest Hits', album_id='compilation')
        self.play('play', kind='song', query='First song', artist='Artist One')
        self.assertEqual(self.state()['ids'], [1])

    def test_duplicate_event_and_stale_stop_do_not_replay_previous_audio(self):
        first = self.play('play', kind='playlist', query='Road trip')['play']
        request = {'action': 'nearly_finished', 'token': first['token'], 'device_id': 'echo-one', 'request_id': 'same-request'}
        one = self.playback.command(self.tokens['access_token'], request)
        two = self.playback.command(self.tokens['access_token'], request)
        self.assertEqual(one, two)
        next_item = one['play']
        self.play('started', token=next_item['token'])
        self.play('stopped', token=first['token'], offset_ms=1000)
        self.assertTrue(self.state()['playing'])
        self.assertEqual(self.state()['offset'], 0)

    def test_nearly_finished_can_recover_a_missing_started_event(self):
        first = self.play('play', kind='playlist', query='Road trip')['play']
        second = self.play('nearly_finished', token=first['token'])['play']
        third = self.play('nearly_finished', token=second['token'])['play']
        self.assertEqual(third['title'], 'Other song')
        self.assertEqual(self.state()['index'], 1)

    def test_pause_resume_preserves_offset_and_previous_restarts_after_three_seconds(self):
        first = self.play('play', kind='playlist', query='Road trip')['play']
        self.play('pause', token=first['token'], offset_ms=12000)
        resumed = self.play('resume')['play']
        self.assertEqual(resumed['offsetInMilliseconds'], 12000)
        previous = self.play('previous', token=resumed['token'], offset_ms=15000)['play']
        self.assertEqual(previous['title'], 'Second song')
        self.assertEqual(previous['offsetInMilliseconds'], 0)

    def test_retried_play_cannot_restart_audio_that_has_already_started(self):
        data = {'action': 'play', 'kind': 'song', 'query': 'First song', 'device_id': 'echo-one', 'request_id': 'play-once'}
        first = self.playback.command(self.tokens['access_token'], data)['play']
        self.play('started', token=first['token'], offset_ms=5000)
        self.assertEqual(self.playback.command(self.tokens['access_token'], data), {})

    def test_retried_old_play_cannot_replace_a_new_selection(self):
        data = {'action': 'play', 'kind': 'song', 'query': 'First song', 'device_id': 'echo-one', 'request_id': 'older-play'}
        self.playback.command(self.tokens['access_token'], data)
        self.play('play', kind='song', query='Other song')
        self.assertEqual(self.playback.command(self.tokens['access_token'], data), {})
        self.assertEqual(self.state()['current']['id'], 3)

    def test_shuffle_refills_next_item_and_unshuffle_restores_remaining_order(self):
        first = self.play('play', kind='playlist', query='Road trip')['play']
        self.play('nearly_finished', token=first['token'])
        shuffled = self.play('shuffle_on')
        self.assertTrue(shuffled['clear_enqueued'])
        self.assertEqual(shuffled['behavior'], 'ENQUEUE')
        self.assertEqual(self.state()['current']['token'], first['token'])
        self.play('shuffle_off')
        self.assertEqual(self.state()['ids'], [2, 1, 3])

    def test_grants_are_track_role_and_device_queue_scoped_and_revocable(self):
        result = self.play('play', kind='song', query='First song')['play']
        grant = parse_qs(urlsplit(result['url']).query)['grant'][0]
        self.assertEqual(self.playback.stream_identity(grant, 1, 'audio')['id'], self.uid)
        for tid, role in [(2, 'audio'), (1, 'artwork')]:
            with self.assertRaises(PermissionError):
                self.playback.stream_identity(grant, tid, role)
        self.play('play', kind='song', query='Other song')
        with self.assertRaises(PermissionError):
            self.playback.stream_identity(grant, 1, 'audio')


class PublicServerTests(unittest.TestCase):
    def test_optional_integration_does_not_disable_existing_server_for_bad_config(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(AlexaIntegration.optional(SimpleNamespace()))
        with patch.dict(os.environ, {'ARRIFY_ALEXA_CONFIG': '/nonexistent/alexa.json'}), patch('sys.stderr'):
            self.assertIsNone(AlexaIntegration.optional(SimpleNamespace()))
        with self.assertRaises(ValueError):
            configuration({'enabled': False}, CONFIG['origin'])

    def test_server_addresses_and_token_envelopes(self):
        for value in ['http://example.com', 'https://127.0.0.1', 'https://[::1]', 'https://user:secret@example.com',
                      'https://example.com:8443', 'https://example.com/path', 'https://foo.local', 'https://2130706433']:
            with self.subTest(value=value), self.assertRaises(ValueError):
                alexa_transport.origin(value)
        wrapped = alexa_transport.envelope('https://music.example.com/', 'opaque')
        self.assertEqual(alexa_transport.unpack(wrapped), ('https://music.example.com', 'opaque'))

    def test_private_mixed_mapped_and_rebound_dns_cannot_reach_internal_services(self):
        for addresses in [['127.0.0.1'], ['169.254.169.254'], ['192.168.1.60'], ['100.64.0.1'],
                          ['::1'], ['::ffff:192.168.1.60'], ['8.8.8.8', '10.0.0.1']]:
            answers = [(2, 1, 6, '', (address, 443)) for address in addresses]
            with self.subTest(addresses=addresses), patch('socket.getaddrinfo', return_value=answers), \
                    patch('socket.create_connection') as connect:
                with self.assertRaises(ValueError):
                    alexa_transport.request('https://music.example.com', '/api/v1/alexa/config')
                connect.assert_not_called()

    def test_linked_user_commands_produce_standard_audio_directives(self):
        access = alexa_transport.envelope(CONFIG['origin'], 'a' * 43)
        event = {'context': {'System': {'user': {'accessToken': access}, 'device': {'deviceId': 'echo-one', 'supportedInterfaces': {'AudioPlayer': {}}}}},
                 'request': {'type': 'IntentRequest', 'requestId': 'fixture',
                     'intent': {'name': 'PlayPlaylistIntent', 'slots': {'query': {'value': 'Road trip'}}}}}
        item = {'url': CONFIG['origin'] + '/api/v1/alexa/audio/1.mp3?grant=x', 'artwork': CONFIG['origin'] + '/api/v1/alexa/artwork/1?grant=y',
                'token': 'track-one', 'offsetInMilliseconds': 0, 'title': 'First song', 'subtitle': 'Artist One'}
        calls = []
        def perform(server, path, **kwargs):
            calls.append(kwargs['data'])
            return 200, {'play': item, 'behavior': 'REPLACE_ALL'}
        result = alexa_skill.handle(event, perform)
        self.assertEqual(calls[0]['kind'], 'playlist')
        self.assertEqual(result['response']['directives'][0]['type'], 'AudioPlayer.Play')
        self.assertTrue(result['response']['shouldEndSession'])
        metadata = result['response']['directives'][0]['audioItem']['metadata']
        self.assertEqual(set(metadata), {'title', 'subtitle', 'art', 'backgroundImage'})
        self.assertEqual(metadata['backgroundImage']['sources'], [{'url': item['artwork']}])

        # Older rollout requests used music-specific slots; preserve compatibility.
        for intent, slot in [('PlaySongIntent', 'song'), ('PlayArtistIntent', 'artist'),
                             ('PlayAlbumIntent', 'album'), ('PlayPlaylistIntent', 'playlist'),
                             ('PlayChannelIntent', 'channel')]:
            event['request']['intent'] = {'name': intent, 'slots': {slot: {'value': 'A private library name'}}}
            alexa_skill.handle(event, perform)
            self.assertEqual(calls[-1]['kind'], slot)
            self.assertEqual(calls[-1]['query'], 'A private library name')

    def test_spoken_brand_preserves_literal_library_text(self):
        message = 'Arrify could not find <song> & "album".'
        reply = alexa_skill.response(message, end=False)['response']
        root = ElementTree.fromstring(reply['outputSpeech']['ssml'])
        self.assertEqual(''.join(root.itertext()), message)
        self.assertEqual(root.find('sub').attrib['alias'], 'are if eye')
        self.assertIsNone(root.find('song'))
        self.assertEqual(reply['reprompt']['outputSpeech'], {'type': 'PlainText', 'text': alexa_skill.HELP})

    def test_help_offers_account_linking_before_music_requests(self):
        event = {'request': {'type': 'IntentRequest', 'intent': {'name': 'AMAZON.HelpIntent'}}}
        reply = alexa_skill.handle(event)['response']
        self.assertEqual(reply['card']['type'], 'LinkAccount')
        self.assertFalse(reply['shouldEndSession'])
        self.assertIn('Link your Arrify server', ''.join(ElementTree.fromstring(reply['outputSpeech']['ssml']).itertext()))

    def test_unsupported_device_does_not_start_a_queue(self):
        event = {'context': {'System': {'user': {'accessToken': alexa_transport.envelope(CONFIG['origin'], 'a' * 43)},
                 'device': {'deviceId': 'unsupported', 'supportedInterfaces': {}}}},
                 'request': {'type': 'IntentRequest', 'intent': {'name': 'AMAZON.ResumeIntent'}}}
        with patch('app.alexa_transport.request') as perform:
            result = alexa_skill.handle(event, perform)
            perform.assert_not_called()
        spoken = ElementTree.fromstring(result['response']['outputSpeech']['ssml'])
        self.assertIn('Echo', ''.join(spoken.itertext()))

    def test_callback_responses_have_no_speech_cards_or_session_flags(self):
        event = {'context': {'System': {'user': {'accessToken': alexa_transport.envelope(CONFIG['origin'], 'a' * 43)},
                 'device': {'deviceId': 'echo-one'}}}, 'request': {'type': 'AudioPlayer.PlaybackStopped', 'requestId': 'fixture', 'token': 'item'}}
        result = alexa_skill.handle(event, lambda *args, **kwargs: (200, {}))
        self.assertEqual(result, {'version': '1.0', 'response': {}})


class AlexaHTTPTests(Fixture):
    def setUp(self):
        super().setUp()
        from app.server import Handler
        self.linked()
        source = self.s
        self.http = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        for name in ['accounts', 'library', 'player', 'stream_grants', 'active_streams']:
            setattr(self.http, name, getattr(source, name))
        self.http.transcodes = threading.BoundedSemaphore(1)
        config = {**CONFIG, 'skill_id': 'amzn1.ask.skill.test-http-fixture', 'broker_secret': 'b'*43}
        self.http.alexa = AlexaIntegration(self.http, config)
        self.thread = threading.Thread(target=self.http.serve_forever, daemon=True)
        self.thread.start()
        env = patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '127.0.0.1/32'})
        env.start();self.addCleanup(env.stop)
        origins = patch('app.server.ORIGINS', frozenset({CONFIG['origin']}))
        origins.start();self.addCleanup(origins.stop)

    def tearDown(self):
        self.http.shutdown();self.http.server_close();self.thread.join()
        super().tearDown()

    def request(self, method, path, data=None, headers=None, form=False):
        connection = http.client.HTTPConnection(*self.http.server_address, timeout=5)
        sent = {'Host': 'music.example.com', 'X-Forwarded-Proto': 'https', **(headers or {})}
        body = None
        if data is not None:
            body = urlencode(data) if form else json.dumps(data)
            sent['Content-Type'] = 'application/x-www-form-urlencoded' if form else 'application/json'
        try:
            connection.request(method, path, body, sent)
            response = connection.getresponse()
            self.last_headers = dict(response.getheaders())
            return response.status, response.read()
        finally:
            connection.close()

    def test_browser_consent_requires_real_session_csrf_and_pkce(self):
        headers = {'Cookie': 'arrify_session='+self.web, 'Origin': CONFIG['origin']}
        self.assertEqual(self.request('POST', '/api/v1/alexa/authorize', self.params, headers)[0], 403)
        headers['X-CSRF-Token'] = self.a.csrf(self.web)
        status, result = self.request('POST', '/api/v1/alexa/authorize', self.params, headers)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(result)['redirect'].startswith(REDIRECT+'?'))

    def test_cleartext_and_forged_unsigned_skill_requests_are_refused(self):
        status, _ = self.request('GET', '/api/v1/alexa/config', headers={'X-Forwarded-Proto': 'http'})
        self.assertEqual(status, 400)
        status, _ = self.request('POST', '/api/v1/alexa/skill', {'request': {'type': 'LaunchRequest'}})
        self.assertEqual(status, 401)

    def test_oauth_form_exchange_and_no_native_api_escalation(self):
        code = self.code()
        status, body = self.request('POST', '/api/v1/alexa/oauth/token',
            {'client_id': CONFIG['client_id'], 'grant_type': 'authorization_code', 'code': code,
             'redirect_uri': REDIRECT, 'code_verifier': self.verifier}, form=True)
        self.assertEqual(status, 200)
        access = json.loads(body)['access_token']
        self.assertEqual(self.last_headers['Cache-Control'], 'no-store')
        status, _ = self.request('GET', '/api/v1/native/catalog', headers={'Authorization': 'Bearer '+access})
        self.assertEqual(status, 401)

    def test_echo_media_supports_head_ranges_and_immediate_revocation(self):
        path = Path(self.directory.name)/'fixture.mp3'
        path.write_bytes(b'ID3' + b'a'*253)
        row = self.a.db.execute("SELECT 'audio/mpeg' AS mime_type").fetchone()
        self.library.music = SimpleNamespace(_track_file=lambda tid: (row, str(path)))
        selected = self.play('play', kind='song', query='First song')['play']
        url = urlsplit(selected['url'])
        route = url.path+'?'+url.query
        status, body = self.request('GET', route, headers={'Range': 'bytes=0-9'})
        self.assertEqual((status, body), (206, path.read_bytes()[:10]))
        self.assertEqual(self.last_headers['Content-Type'], 'audio/mpeg')
        self.assertEqual(self.last_headers['Content-Range'], 'bytes 0-9/256')
        status, body = self.request('HEAD', route)
        self.assertEqual((status, body), (200, b''))
        self.assertEqual(self.last_headers['Content-Length'], '256')
        family = self.auth.identity(self.tokens['access_token'])['family']
        NativeSessions(self.a).revoke(self.uid, family)
        self.assertEqual(self.request('GET', route)[0], 403)

    def test_lossless_catalog_source_is_served_as_decodable_mp3(self):
        from app.render_cache import RenderCache
        path = Path(self.directory.name)/'fixture.flac'
        subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-threads', '1', '-filter_threads', '1',
            '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1', '-threads', '1', str(path)], check=True)
        row = self.a.db.execute("SELECT 'audio/flac' AS mime_type").fetchone()
        self.library.music = SimpleNamespace(_track_file=lambda tid: (row, str(path)))
        self.http.render_cache = RenderCache(self.directory.name)
        selected = self.play('play', kind='song', query='First song')['play']
        url = urlsplit(selected['url'])
        status, body = self.request('GET', url.path+'?'+url.query)
        self.assertEqual(status, 200)
        self.assertEqual(self.last_headers['Content-Type'], 'audio/mpeg')
        self.assertGreater(len(body), 1000)
        subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-threads', '1', '-i', 'pipe:0',
                        '-f', 'null', '-'], input=body, check=True)

    def test_publisher_secret_is_never_forwarded_to_a_personal_server(self):
        wrapped = alexa_transport.envelope('https://personal.example.com', 'c'*43)
        basic = 'Basic '+base64.b64encode((CONFIG['client_id']+':'+'b'*43).encode()).decode()
        with patch('app.alexa.transport.request', return_value=(200,
            {'access_token': 'd'*43, 'refresh_token': 'e'*43, 'token_type': 'Bearer', 'expires_in': 3600})) as call:
            status, _ = self.request('POST', '/api/v1/alexa/broker/token',
                {'grant_type': 'authorization_code', 'code': wrapped, 'redirect_uri': REDIRECT,
                 'code_verifier': self.verifier}, {'Authorization': basic}, form=True)
        self.assertEqual(status, 200)
        self.assertNotIn('bearer', call.call_args.kwargs)
        forwarded = call.call_args.kwargs['data']
        self.assertNotIn('client_secret', forwarded)
        self.assertEqual(forwarded['code_verifier'], self.verifier)
