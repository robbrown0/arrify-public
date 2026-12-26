"""Native Music Skill API examples: finite/channel queues and tenant isolation."""
import json
import threading
import time
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit
from unittest.mock import patch
from app.alexa_music import NativeMusic, entities
from app.alexa_auth import AlexaAuth, OAuthError
from app.alexa_transport import envelope
from app.playlists import Playlists
from test_alexa import CONFIG, Fixture


class NativeMusicTests(Fixture):
    def test_native_display_year_preserves_spoken_selection_and_item_names(self):
        self.library.tracks[1]['release_year'] = 1985
        metadata = self.search('approved-track-1', 'TRACK')['payload']['content']['metadata']
        self.assertEqual(metadata['name']['display'], 'First song (1985)')
        self.assertEqual(metadata['name']['speech']['text'], 'First song')
        user = self.user
        queue = self.music.playback.create(user, [1, 2], label='Road trip', request='release-year', content_id='content')
        first = self.music.playback.window(user, queue)['items'][0]
        item = self.music.render_item(user, queue, first, has_next=True)
        self.assertEqual(item['metadata']['name']['display'], 'First song (1985)')
        self.assertEqual(item['metadata']['name']['speech']['text'], 'First song')
        next_item = self.music.playback.window(user, queue)['items'][1]
        following = self.music.render_item(user, queue, next_item, has_next=False)
        self.assertEqual(following['metadata']['name']['display'], 'Second song')
        self.assertEqual(self.library.tracks[1]['title'], 'First song')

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
        self.addCleanup(self.music.close)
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

    def get_item(self, content, method, occurrence):
        return self.music.gateway(self.event('Alexa.Media.PlayQueue', 'GetItem', targetItemReference={
            'namespace': 'Alexa.Audio.PlayQueue', 'name': 'item',
            'value': {'contentId': content, 'queueId': method['id'], 'id': occurrence}}))

    def test_content_album_metadata_includes_the_required_confirmed_author(self):
        self.music.catalog['approved-album-1'] = {'kind': 'album', 'query': 'First album'}
        self.library.tracks[1]['album_artist'] = 'Album Artist'
        with patch.object(self.library, 'technical', create=True) as probe:
            reply = self.search('approved-album-1', 'ALBUM')
        metadata = reply['payload']['content']['metadata']
        self.assertEqual(metadata['type'], 'ALBUM')
        self.assertEqual(metadata['name']['display'], 'First album')
        self.assertEqual(metadata['authors'], [{'name': {
            'display': 'Album Artist', 'speech': {'type': 'PLAIN_TEXT', 'text': 'Album Artist'}}}])
        self.assertEqual(metadata['art']['sources'][0]['url'], CONFIG['origin'] + '/assets/icon-512.png')
        probe.assert_not_called()
        selected = json.loads(self.a.db.execute('SELECT selection FROM alexa_music_content WHERE id=?',
            (reply['payload']['content']['id'],)).fetchone()[0])
        self.assertEqual(selected['ids'], [1, 2])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)

    def test_content_track_metadata_includes_confirmed_artist_and_album(self):
        with patch.object(self.library, 'technical', create=True) as probe:
            metadata = self.search('approved-track-1', 'TRACK')['payload']['content']['metadata']
        self.assertEqual(metadata['authors'][0]['name']['display'], 'Artist One')
        self.assertEqual(metadata['album']['name']['display'], 'First album')
        probe.assert_not_called()

    def test_content_track_metadata_omits_unavailable_optional_credits(self):
        for value in (None, '', '   '):
            with self.subTest(value=value):
                self.library.tracks[1].update(artist=value, album=value)
                with patch.object(self.library, 'technical', create=True) as probe:
                    metadata = self.search('approved-track-1', 'TRACK')['payload']['content']['metadata']
                self.assertEqual(set(metadata), {'type', 'name', 'art'})
                probe.assert_not_called()
        self.library.tracks[1].update(artist='Unknown artist', album='Unknown album')
        metadata = self.search('approved-track-1', 'TRACK')['payload']['content']['metadata']
        self.assertNotIn('authors', metadata)
        self.assertNotIn('album', metadata)

    def test_content_album_uses_track_artist_when_album_artist_is_unavailable(self):
        self.music.catalog['approved-album-1'] = {'kind': 'album', 'query': 'First album'}
        metadata = self.search('approved-album-1', 'ALBUM')['payload']['content']['metadata']
        self.assertEqual(metadata['authors'][0]['name']['display'], 'Artist One')

    def test_content_album_with_no_confirmed_author_returns_invalid_item_without_side_effects(self):
        self.music.catalog['approved-album-1'] = {'kind': 'album', 'query': 'First album'}
        for tid in (1, 2):
            self.library.tracks[tid].update(artist='', album_artist='')
        before = self.a.db.execute('SELECT count(*) FROM alexa_music_content').fetchone()[0]
        reply = self.search('approved-album-1', 'ALBUM')
        self.assertEqual(reply['header']['namespace'], 'Alexa.Media')
        self.assertEqual(reply['payload']['type'], 'INVALID_ITEM')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_music_content').fetchone()[0], before)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)

    def test_known_album_credit_waits_for_the_existing_short_cache_lock(self):
        ready, completed = threading.Event(), threading.Event()
        replies = []
        def selected(*args):
            ready.set()
            return {'ids': [1], 'label': 'First album', 'kind': 'album'}
        def search():
            try:
                replies.append(self.search('unused', 'ALBUM'))
            finally:
                completed.set()
        with patch.object(self.music, 'selection', side_effect=selected), \
                patch.object(self.library, 'technical', create=True) as probe:
            with self.library.index_lock:
                worker = threading.Thread(target=search)
                worker.start()
                self.assertTrue(ready.wait(1))
                self.assertFalse(completed.wait(.03))
            worker.join(2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(replies[0]['payload']['content']['metadata']['authors'][0]['name']['display'], 'Artist One')
            probe.assert_not_called()

    def test_real_library_technical_durations_reach_initiate_get_item_and_view(self):
        durations = {1: 344.093, 2: 110.420, 3: 217.574}
        self.library.technical = lambda tid: {'duration': durations[tid]}
        self.assertTrue(all('duration' not in row for row in self.library.tracks.values()))
        content, method, _ = self.start()
        first = method['firstItem']
        item = self.get_item(content, method, first['id'])['payload']['item']
        view = self.view(content, method, first['id'])['payload']['items']
        self.assertEqual(first['durationInMilliseconds'], 110420)
        self.assertEqual(item['durationInMilliseconds'], first['durationInMilliseconds'])
        self.assertEqual(view[0]['id'], first['id'])
        self.assertEqual([row['durationInMilliseconds'] for row in view], [110420, 344093, 217574])
        self.assertEqual([row['metadata']['name']['display'] for row in view], ['Second song', 'First song', 'Other song'])
        self.assertTrue(all('duration' not in row for row in self.library.tracks.values()))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_confirmed_row_duration_uses_fast_path_without_technical_io(self):
        self.library.tracks[2]['duration'] = 43.2
        with patch.object(self.library, 'technical', create=True, side_effect=AssertionError('Unexpected storage read')) as reader:
            content, method, _ = self.start()
            item = self.get_item(content, method, method['firstItem']['id'])['payload']['item']
        self.assertEqual(item['durationInMilliseconds'], 43200)
        reader.assert_not_called()
        self.assertIsNone(self.music.duration_worker)

    def test_invalid_technical_durations_are_omitted_without_guesses(self):
        for details in (None, 'not metadata', {}, {'duration': None}, {'duration': True},
                        {'duration': '43.2'}, {'duration': float('nan')}, {'duration': float('inf')},
                        {'duration': -1}, {'duration': 0}, {'duration': 0.0001}, {'duration': 86401}):
            with self.subTest(details=details):
                self.library.technical = lambda tid, value=details: value
                _, method, _ = self.start()
                self.assertNotIn('durationInMilliseconds', method['firstItem'])
                # Completion cleanup belongs to the worker, not the next caller.
                self.music.duration_worker.submit(lambda: None).result(timeout=1)

    def test_unavailable_technical_metadata_keeps_item_playable_and_errors_private(self):
        def unavailable(tid):
            raise OSError('/private/media/location/track.flac is unavailable')
        self.library.technical = unavailable
        with self.assertNoLogs(level='WARNING'):
            _, method, _ = self.start()
        self.assertNotIn('durationInMilliseconds', method['firstItem'])
        self.assertNotIn('/private/media', json.dumps(method))
        self.assertTrue(method['firstItem']['stream']['uri'].startswith(CONFIG['origin']))

    def test_completed_technical_reads_are_not_an_unversioned_duration_cache(self):
        duration = [31.25]
        self.library.technical = lambda tid: {'duration': duration[0]}
        content, method, _ = self.start()
        self.music.duration_worker.submit(lambda: None).result(timeout=1)
        with self.music.duration_lock:
            self.assertEqual(self.music.duration_reads, {})
        duration[0] = 47.125
        item = self.get_item(content, method, method['firstItem']['id'])['payload']['item']
        self.assertEqual(method['firstItem']['durationInMilliseconds'], 31250)
        self.assertEqual(item['durationInMilliseconds'], 47125)

    def test_slow_view_metadata_has_one_wait_budget_and_never_blocks_playback_on_nas(self):
        release, entered = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        def slow(tid):
            entered.set(); release.wait(2)
            return {'duration': 60}
        self.library.technical = slow
        queue = self.music.playback.create(self.user, [1, 2, 3] * 6, label='Slow metadata',
                                          request='slow-view', content_id='slow-content')
        row = self.music.playback.window(self.user, queue, upcoming=0)['items'][0]
        started = time.monotonic()
        with patch('app.alexa_music.DURATION_WAIT_SECONDS', 0.03):
            result = self.view('slow-content', {'id': queue}, row['occurrence'])
        self.assertLess(time.monotonic() - started, 0.2)
        self.assertTrue(entered.is_set())
        items = result['payload']['items']
        self.assertEqual(len(items), 10)
        self.assertTrue(all('durationInMilliseconds' not in item for item in items))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_duration_backlog_is_bounded_and_uses_only_one_storage_reader(self):
        release, entered = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        readers = set()
        def slow(tid):
            readers.add(threading.get_ident()); entered.set(); release.wait(2)
            return {'duration': 60}
        self.library.technical = slow
        with patch('app.alexa_music.DURATION_WAIT_SECONDS', 0.001):
            for tid in range(1, 67):
                self.assertIsNone(self.music.duration(tid, {}))
        self.assertTrue(entered.is_set())
        self.assertEqual(len(readers), 1)
        with self.music.duration_lock:
            self.assertEqual(len(self.music.duration_reads), 64)
        self.music.close()
        self.assertIsNone(self.music.duration(100, {}))

    def test_account_freeze_during_technical_read_prevents_item_publication(self):
        def freeze(tid):
            with self.a.transaction():
                self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
            return {'duration': 344.093}
        self.library.technical = freeze
        content = self.search()['payload']['content']['id']
        reply = self.music.gateway(self.event('Alexa.Media.Playback', 'Initiate', contentId=content))
        self.assertEqual(reply['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')
        self.assertNotIn('stream', json.dumps(reply))

    def test_queue_close_during_technical_read_prevents_item_publication(self):
        queue = self.music.playback.create(self.user, [1], label='Closed during metadata',
                                          request='closing-view', content_id='closing-content')
        row = self.music.playback.window(self.user, queue, upcoming=0)['items'][0]
        def close(tid):
            self.music.playback.close(self.user, queue)
            return {'duration': 344.093}
        self.library.technical = close
        reply = self.get_item('closing-content', {'id': queue}, row['occurrence'])
        self.assertEqual(reply['payload']['type'], 'ITEM_NOT_FOUND')
        self.assertNotIn('stream', json.dumps(reply))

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
