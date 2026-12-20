"""Native Music Skill API examples: finite/channel queues and tenant isolation."""
import json
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit
from unittest.mock import patch
from app.alexa_music import NativeMusic, entities
from app.alexa_auth import AlexaAuth, OAuthError
from app.alexa_transport import envelope
from app.playlists import Playlists
from test_alexa import CONFIG, Fixture


class NativeMusicTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.user = self.auth.identity(self.tokens['access_token'])
        Playlists(self.a, self.library).edit(self.uid,
            {'name': 'Road trip', 'track_ids': [2, 1, 2, 3], 'visibility': 'private'})
        self.music = NativeMusic(SimpleNamespace(s=self.s, auth=self.auth, playback=self.playback), {
            'approved-playlist-1': {'kind': 'playlist', 'query': 'Road trip'},
            'approved-artist-1': {'kind': 'artist', 'query': 'Artist One'},
            'approved-track-1': {'kind': 'song', 'query': 'First song'},
            'approved-station-1': {'kind': 'channel', 'query': 'The Spectrum'},
        })
        self.music.playback.now = lambda: self.clock
        self.sequence = 0

    def event(self, namespace, action, **payload):
        self.sequence += 1
        return {'header': {'namespace': namespace, 'name': action, 'payloadVersion': '1.0',
                           'messageId': 'native-message-' + str(self.sequence)},
                'payload': {'requestContext': {'user': {'id': 'amazon-user-one', 'accessToken':
                    envelope(CONFIG['origin'], self.tokens['access_token'])}}, **payload}}

    def search(self, entity='approved-playlist-1', kind='PLAYLIST'):
        event = self.event('Alexa.Media.Search', 'GetPlayableContent',
            selectionCriteria={'attributes': [{'type': kind, 'entityId': entity}]})
        return self.music.gateway(event)

    def start(self):
        content = self.search()['payload']['content']['id']
        event = self.event('Alexa.Media.Playback', 'Initiate', contentId=content,
                           playbackModes={'shuffle': False, 'loop': False, 'repeat': {'status': 'OFF'}})
        return content, self.music.gateway(event)['payload']['playbackMethod'], event

    def next(self, content, method, occurrence, previous=False):
        return self.music.gateway(self.event('Alexa.Audio.PlayQueue', 'GetPreviousItem' if previous else 'GetNextItem',
            currentItemReference={'contentId': content, 'queueId': method['id'], 'id': occurrence}, isUserInitiated=False))

    def view(self, content, method, occurrence):
        return self.music.gateway(self.event('Alexa.Media.PlayQueue', 'GetView', currentItemReference={
            'namespace': 'Alexa.Audio.PlayQueue', 'name': 'item',
            'value': {'contentId': content, 'queueId': method['id'], 'id': occurrence}}))

    def test_finite_playlist_plays_every_occurrence_then_ends_without_restarting(self):
        content, method, _ = self.start()
        item = method['firstItem']
        heard = [item['metadata']['name']['display']]
        occurrences = [item['id']]
        for _ in range(2):
            reply = self.next(content, method, item['id'])
            self.assertFalse(reply['payload']['isQueueFinished'])
            item = reply['payload']['item']
            heard.append(item['metadata']['name']['display'])
            occurrences.append(item['id'])
        self.assertEqual(heard, ['Second song', 'First song', 'Other song'])
        self.assertEqual(len(set(occurrences)), 3)
        for _ in range(3):
            self.assertEqual(self.next(content, method, item['id'])['payload'], {'isQueueFinished': True})
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_item_has_artist_album_art_and_working_scoped_audio(self):
        _, method, _ = self.start()
        item = method['firstItem']
        self.assertEqual(item['metadata']['authors'][0]['name']['display'], 'Artist One')
        self.assertEqual(item['metadata']['album']['name']['display'], 'First album')
        self.assertNotIn('durationInMilliseconds', item)
        token = parse_qs(urlsplit(item['stream']['uri']).query)['grant'][0]
        self.assertEqual(self.music.playback.stream_identity(token, 2, 'audio')['family'], self.user['family'])
        with self.assertRaises(PermissionError):
            self.playback.stream_identity(token, 2, 'audio')

    def test_retry_does_not_create_another_queue_or_skip_an_item(self):
        content, method, event = self.start()
        repeated = self.music.gateway(event)['payload']['playbackMethod']
        self.assertEqual(repeated['id'], method['id'])
        self.assertEqual(repeated['firstItem']['id'], method['firstItem']['id'])
        one = self.next(content, method, method['firstItem']['id'])['payload']['item']
        two = self.next(content, method, method['firstItem']['id'])['payload']['item']
        self.assertEqual(one['id'], two['id'])

    def test_previous_and_expired_stream_refresh_keep_occurrence_identity(self):
        content, method, _ = self.start()
        first = method['firstItem']
        second = self.next(content, method, first['id'])['payload']['item']
        previous = self.next(content, method, second['id'], previous=True)['payload']['item']
        self.assertEqual(previous['id'], first['id'])
        self.clock += 3601
        self.tokens = self.auth.token({'client_id': CONFIG['client_id'], 'grant_type': 'refresh_token',
                                      'refresh_token': self.tokens['refresh_token']})
        refreshed = self.music.gateway(self.event('Alexa.Media.PlayQueue', 'GetItem', targetItemReference={
            'namespace': 'Alexa.Audio.PlayQueue', 'name': 'item',
            'value': {'contentId': content, 'queueId': method['id'], 'id': first['id']}}))
        self.assertEqual(refreshed['header']['namespace'], 'Alexa.Audio.PlayQueue')
        fresh = refreshed['payload']['item']
        self.assertEqual(fresh['id'], first['id'])
        self.assertNotEqual(fresh['stream']['uri'], first['stream']['uri'])

    def test_view_uses_documented_reference_and_response_namespace_with_native_metadata(self):
        self.library.tracks[2]['duration'] = 43.2
        content, method, _ = self.start()
        result = self.view(content, method, method['firstItem']['id'])
        self.assertEqual((result['header']['namespace'], result['header']['name']),
                         ('Alexa.Audio.PlayQueue', 'GetView.Response'))
        self.assertEqual(method['rules'], {})
        self.assertEqual(result['payload']['queueControls'], [])
        items = result['payload']['items']
        self.assertEqual(items[0]['id'], method['firstItem']['id'])
        self.assertEqual([item['metadata']['name']['display'] for item in items],
                         ['Second song', 'First song', 'Other song'])
        self.assertEqual(items[0]['metadata']['authors'][0]['name']['display'], 'Artist One')
        self.assertEqual(items[0]['durationInMilliseconds'], 43200)
        self.assertTrue(items[0]['metadata']['art']['sources'][0]['url'].startswith(CONFIG['origin']))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_view_caps_total_at_ten_starting_with_current_and_marks_the_actual_finite_end(self):
        queue = self.music.playback.create(self.user, [1, 2, 3] * 6, label='Long queue',
                                          request='long-view', content_id='long-content')
        rows = self.music.playback.window(self.user, queue, upcoming=32)['items']
        method = {'id': queue}
        result = self.view('long-content', method, rows[5]['occurrence'])['payload']['items']
        self.assertEqual(len(result), 10)
        self.assertEqual([item['id'] for item in result], [row['occurrence'] for row in rows[5:15]])
        self.assertTrue(next(control['enabled'] for control in result[-1]['controls'] if control['name'] == 'NEXT'))
        last = self.view('long-content', method, rows[-1]['occurrence'])['payload']['items']
        self.assertEqual(len(last), 1)
        self.assertFalse(next(control['enabled'] for control in last[0]['controls'] if control['name'] == 'NEXT'))

    def test_channel_view_retries_reserve_one_bounded_window_without_listening_or_extra_progression(self):
        self.playback.select_channel = lambda uid, query: {'ids': [1], 'label': 'The Spectrum', 'channel': 'the-spectrum'}
        calls = []
        def select(slug, history):
            calls.append((slug, list(history)))
            return history[-1] % 3 + 1
        self.music.playback.channel_track = select
        content = self.search('approved-station-1', 'STATION')['payload']['content']['id']
        method = self.music.gateway(self.event('Alexa.Media.Playback', 'Initiate', contentId=content))['payload']['playbackMethod']
        first = self.view(content, method, method['firstItem']['id'])['payload']
        repeated = self.view(content, method, method['firstItem']['id'])['payload']
        self.assertEqual(first, repeated)
        self.assertEqual(len(first['items']), 10)
        self.assertEqual(len({item['id'] for item in first['items']}), 10)
        self.assertEqual(len(calls), 9)
        self.assertEqual(self.next(content, method, method['firstItem']['id'])['payload']['item']['id'], first['items'][1]['id'])
        self.assertEqual(len(calls), 9)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_view_rejects_malformed_other_content_other_family_and_closed_queues(self):
        content, method, _ = self.start()
        occurrence = method['firstItem']['id']
        malformed = self.event('Alexa.Media.PlayQueue', 'GetView',
            currentItemReference={'id': occurrence, 'queueId': method['id'], 'contentId': content})
        self.assertEqual(self.music.gateway(malformed)['payload']['type'], 'INVALID_DIRECTIVE')
        self.assertEqual(self.view('another-content', method, occurrence)['payload']['type'], 'ITEM_NOT_FOUND')
        old = self.tokens
        self.tokens = self.exchange()
        self.assertEqual(self.view(content, method, occurrence)['payload']['type'], 'ITEM_NOT_FOUND')
        self.tokens = old
        self.music.playback.close(self.user, method['id'])
        self.assertEqual(self.view(content, method, occurrence)['payload']['type'], 'ITEM_NOT_FOUND')

    def test_unregistered_entities_do_not_enumerate_or_export_private_playlists(self):
        reply = self.search('private-playlist-not-approved')
        self.assertEqual(reply['payload']['type'], 'CONTENT_NOT_FOUND')
        self.assertNotIn('Road trip', json.dumps(reply))
        with self.assertRaises(ValueError):
            entities({'id': {'kind': 'admin', 'query': 'Everything'}})

    def test_second_family_cannot_reuse_content_or_queue_from_first_link(self):
        content, method, _ = self.start()
        self.tokens = self.exchange()
        rejected = self.music.gateway(self.event('Alexa.Media.Playback', 'Initiate', contentId=content))
        self.assertEqual(rejected['payload']['type'], 'CONTENT_NOT_FOUND')
        rejected = self.next(content, method, method['firstItem']['id'])
        self.assertEqual(rejected['payload']['type'], 'ITEM_NOT_FOUND')

    def test_channel_keeps_returning_unique_occurrences_without_false_listening(self):
        self.playback.select_channel = lambda uid, query: {'ids': [1], 'label': 'The Spectrum', 'channel': 'the-spectrum'}
        self.music.playback.channel_track = lambda slug, history: history[-1] % 3 + 1
        content = self.search('approved-station-1', 'STATION')['payload']['content']['id']
        method = self.music.gateway(self.event('Alexa.Media.Playback', 'Initiate', contentId=content))['payload']['playbackMethod']
        item = method['firstItem']
        ids = {item['id']}
        for _ in range(12):
            reply = self.next(content, method, item['id'])['payload']
            self.assertFalse(reply['isQueueFinished'])
            item = reply['item']
            self.assertNotIn(item['id'], ids)
            ids.add(item['id'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_unlinked_or_revoked_account_returns_auth_error(self):
        event = self.event('Alexa.Media.Search', 'GetPlayableContent', selectionCriteria={'attributes': []})
        del event['payload']['requestContext']['user']['accessToken']
        self.assertEqual(self.music.gateway(event)['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        self.assertEqual(self.search()['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')

    def test_other_installation_cannot_use_this_operators_native_relay(self):
        event = self.event('Alexa.Media.Search', 'GetPlayableContent', selectionCriteria={'attributes': []})
        event['payload']['requestContext']['user']['accessToken'] = envelope('https://personal.example.com', 'x' * 43)
        with patch('app.alexa_music.transport.request') as remote:
            rejected = self.music.gateway(event)
        self.assertEqual(rejected['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')
        remote.assert_not_called()

    def test_approved_demo_routes_to_its_own_accounts_queues_and_media(self):
        demo_origin = 'https://demo.example.com'
        demo = Fixture()
        demo.setUp()
        self.addCleanup(demo.doCleanups)
        demo.linked()
        demo.auth = AlexaAuth(demo.a, {**CONFIG, 'origin': demo_origin}, now=lambda: demo.clock)
        demo_music = NativeMusic(SimpleNamespace(s=demo.s, auth=demo.auth, playback=demo.playback), self.music.catalog)
        self.music = NativeMusic(self.music.integration, self.music.catalog, allowed_servers=[demo_origin])

        def route(server, path, *, data, bearer):
            self.assertEqual((server, path), (demo_origin, '/api/v1/alexa/music/playback'))
            self.assertNotIn('accessToken', data['payload']['requestContext']['user'])
            try:
                return 200, demo_music.local(data, demo.auth.identity(bearer))
            except OAuthError:
                return 401, {'error': 'invalid_token'}

        event = self.event('Alexa.Media.Search', 'GetPlayableContent',
                           selectionCriteria={'attributes': [{'type': 'TRACK', 'entityId': 'approved-track-1'}]})
        event['payload']['requestContext']['user']['accessToken'] = envelope(demo_origin, demo.tokens['access_token'])
        with patch('app.alexa_music.transport.request', side_effect=route):
            content = self.music.gateway(event)['payload']['content']['id']
            event['header'].update(namespace='Alexa.Media.Playback', name='Initiate', messageId='demo-start')
            event['payload']['contentId'] = content
            method = self.music.gateway(event)['payload']['playbackMethod']
            event['header'].update(namespace='Alexa.Media.PlayQueue', name='GetView', messageId='demo-view')
            event['payload']['currentItemReference'] = {'namespace': 'Alexa.Audio.PlayQueue', 'name': 'item',
                'value': {'contentId': content, 'queueId': method['id'], 'id': method['firstItem']['id']}}
            view = self.music.gateway(event)['payload']['items']
            self.assertEqual(view[0]['id'], method['firstItem']['id'])
            self.assertEqual(urlsplit(view[0]['stream']['uri']).hostname, 'demo.example.com')
            event['payload']['requestContext']['user']['accessToken'] = envelope(demo_origin, self.tokens['access_token'])
            self.assertEqual(self.music.gateway(event)['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')
        self.assertEqual(urlsplit(method['firstItem']['stream']['uri']).hostname, 'demo.example.com')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)
        self.assertEqual(demo.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_music_content').fetchone()[0], 0)
        self.assertEqual(self.next(content, method, method['firstItem']['id'])['payload']['type'], 'ITEM_NOT_FOUND')

    def test_approved_demo_does_not_allow_an_unlisted_server(self):
        self.music = NativeMusic(self.music.integration, self.music.catalog, allowed_servers=['https://demo.example.com'])
        self.test_other_installation_cannot_use_this_operators_native_relay()
        for values in ('*', ['http://demo.example.com'], ['https://demo.example.com/path'], ['https://127.0.0.1'], ['https://demo.example.com'] * 9):
            with self.subTest(values=values), self.assertRaises(ValueError):
                NativeMusic(self.music.integration, self.music.catalog, allowed_servers=values)
