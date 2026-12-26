"""SMAPI protocol tests using real linked accounts and private playlists."""
import json
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlencode
from unittest.mock import patch
from xml.etree import ElementTree as E
from app.playlists import Playlists
from app.sonos_service import SonosService, SOAP, NS, callback_service_id, client_type
from test_sonos_auth import SonosFixture


def request(action, args=None, credentials=None):
    root = E.Element('{' + SOAP + '}Envelope')
    if credentials:
        head = E.SubElement(root, '{' + SOAP + '}Header')
        login = E.SubElement(E.SubElement(head, '{' + NS + '}credentials'), '{' + NS + '}loginToken')
        for key, value in credentials.items():
            E.SubElement(login, '{' + NS + '}' + key).text = value
    node = E.SubElement(E.SubElement(root, '{' + SOAP + '}Body'), '{' + NS + '}' + action)
    for key, value in (args or {}).items():
        E.SubElement(node, '{' + NS + '}' + key).text = str(value)
    return E.tostring(root)


class SonosServiceTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        self.credentials = self.connect()
        self.login = {'token': self.credentials['authToken'], 'key': self.credentials['privateKey'], 'householdId': self.household}

    def call(self, action, args=None, *, credentials=None, playback='playback-one'):
        status, raw = self.service.dispatch(request(action, args, credentials or self.login),
                                            NS + '#' + action, playback_id=playback)
        return status, E.fromstring(raw)

    @staticmethod
    def find(root, key):
        return root.findtext('.//{' + NS + '}' + key)

    def test_root_browse_and_track_pagination_have_stable_unique_native_ids(self):
        status, root = self.call('getMetadata', {'id': 'root', 'count': 10})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'total'), '5')
        status, first = self.call('getMetadata', {'id': 'tracks', 'index': 0, 'count': 2})
        status, last = self.call('getMetadata', {'id': 'tracks', 'index': 2, 'count': 2})
        ids = [n.text for r in (first, last) for n in r.findall('.//{' + NS + '}mediaMetadata/{' + NS + '}id')]
        self.assertEqual(len(ids), 3)
        self.assertEqual(len(set(ids)), 3)
        self.assertTrue(all(len(ident) <= 128 for ident in ids))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_browse_folder_info_matches_the_root_without_item_not_found(self):
        status, root = self.call('getMetadata', {'id': 'root'})
        self.assertEqual(status, 200)
        folders = root.findall('.//{' + NS + '}mediaCollection')
        self.assertEqual(len(folders), 5)
        for folder in folders:
            ident = folder.findtext('{' + NS + '}id')
            with self.subTest(folder=ident):
                status, info = self.call('getExtendedMetadata', {'id': ident})
                self.assertEqual(status, 200)
                actual = info.find('.//{' + NS + '}mediaCollection')
                self.assertIsNotNone(actual)
                for key in ('id', 'title', 'itemType', 'canPlay'):
                    self.assertEqual(actual.findtext('{' + NS + '}' + key),
                                     folder.findtext('{' + NS + '}' + key))

    def test_root_categories_describe_their_content_types(self):
        _, root = self.call('getMetadata', {'id': 'root'})
        kinds = {n.findtext('{' + NS + '}id'): n.findtext('{' + NS + '}itemType')
                 for n in root.findall('.//{' + NS + '}mediaCollection')}
        self.assertEqual(kinds, {'tracks': 'trackList', 'artists': 'container',
            'albums': 'albumList', 'playlists': 'container', 'channels': 'container'})

    def test_private_playlist_contents_keep_order_and_reject_another_account(self):
        playlist = Playlists(self.a, self.library).edit(self.uid,
            {'name': 'Private night mix', 'track_ids': [2, 1, 3], 'visibility': 'private'})['id']
        ident = self.service.object_id('playlist', playlist)
        status, content = self.call('getMetadata', {'id': ident, 'recursive': 'true'})
        self.assertEqual(status, 200)
        titles = [n.text for n in content.findall('.//{' + NS + '}mediaMetadata/{' + NS + '}title')]
        self.assertEqual(titles, ['Second song', 'First song', 'Other song'])
        link = self.sonos.begin(self.household)
        web = self.a.login('bobby', 'correct horse battery staple')
        self.sonos.approve(link['linkCode'], web)
        other = self.sonos.poll(link['linkCode'], link['linkDeviceId'], self.household)
        login = {'token': other['authToken'], 'key': other['privateKey'], 'householdId': self.household}
        self.assertEqual(self.call('getMetadata', {'id': ident}, credentials=login)[0], 500)
        _, root = self.call('getMetadata', {'id': 'playlists'}, credentials=login)
        self.assertNotIn('Private night mix', E.tostring(root, encoding='unicode'))

    def test_playback_metadata_includes_actual_duration_artist_album_and_scoped_art(self):
        self.library.technical = lambda tid: {'duration': 31.2}
        self.library.tracks[1]['title'] = 'One & <two>'
        self.library.tracks[1].update(artist_id='artist-one', album_id='album-one')
        ident = self.service.object_id('track', 1)
        status, root = self.call('getMediaMetadata', {'id': ident})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'title'), 'One & <two>')
        self.assertEqual(self.find(root, 'artist'), 'Artist One')
        self.assertEqual(self.find(root, 'album'), 'First album')
        self.assertEqual(self.find(root, 'duration'), '31')
        self.assertEqual(self.find(root, 'artistId'), self.service.object_id('artist', 'artist-one'))
        self.assertEqual(self.find(root, 'albumId'), self.service.object_id('album', 'album-one'))
        details = root.find('.//{' + NS + '}trackMetadata')
        self.assertEqual([node.tag.removeprefix('{' + NS + '}') for node in details][:4],
                         ['artistId', 'artist', 'albumId', 'album'])
        self.assertEqual(self.find(root, 'canAddToFavorites'), 'true')
        self.assertTrue(self.find(root, 'albumArtURI').startswith('https://music.example.com/api/v1/sonos/artwork/1?'))

    def test_media_uri_is_retried_for_seek_without_restarting_a_queue_or_counting_listening(self):
        ident = self.service.object_id('track', 1)
        _, first = self.call('getMediaURI', {'id': ident, 'action': 'EXPLICIT:PLAY'})
        _, second = self.call('getMediaURI', {'id': ident, 'action': 'EXPLICIT:SEEK'})
        self.assertEqual(self.find(first, 'getMediaURIResult'), self.find(second, 'getMediaURIResult'))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_expired_credentials_return_the_documented_retry_with_refreshed_tokens(self):
        self.clock += 3601
        status, root = self.call('getMetadata', {'id': 'root'})
        self.assertEqual(status, 500)
        self.assertEqual(root.findtext('.//faultcode'), 'Client.TokenRefreshRequired')
        self.login['token'] = self.find(root, 'authToken')
        self.assertEqual(self.call('getMetadata', {'id': 'root'})[0], 200)

    def test_user_playlist_versions_change_on_edit_and_do_not_reuse_a_prior_value(self):
        playlists = Playlists(self.a, self.library)
        pid = playlists.edit(self.uid, {'name': 'One', 'track_ids': [1], 'visibility': 'private'})['id']
        _, root = self.call('getLastUpdate')
        before = self.find(root, 'favorites')
        playlists.edit(self.uid, {'id': pid, 'name': 'Two'})
        _, root = self.call('getLastUpdate')
        self.assertNotEqual(before, self.find(root, 'favorites'))
        playlists.edit(self.uid, {'id': pid, 'name': 'One'})
        _, root = self.call('getLastUpdate')
        self.assertNotEqual(before, self.find(root, 'favorites'))

    def test_unsafe_xml_mismatched_actions_missing_authorization_and_unbounded_pages_fail(self):
        status, raw = self.service.dispatch(b'<!DOCTYPE x [<!ENTITY a "x">]><x/>', NS + '#getMetadata')
        self.assertEqual(status, 500)
        self.assertNotIn(b'<!DOCTYPE', raw)
        self.assertEqual(self.service.dispatch(request('getMetadata'), NS + '#getMediaURI')[0], 500)
        self.assertEqual(self.service.dispatch(request('getMetadata', {'id': 'root'}), NS + '#getMetadata')[0], 500)
        self.assertEqual(self.call('getMetadata', {'id': 'tracks', 'count': 10001})[0], 500)
        self.assertEqual(self.call('getMetadata', {'id': 'tracks', 'index': -1})[0], 500)

    def test_account_matching_and_more_info_use_native_metadata_without_exposing_credentials(self):
        status, root = self.call('getUserInfo')
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'userIdHashCode'), self.credentials['userInfo']['userIdHashCode'])
        ident = self.service.object_id('track', 1)
        status, root = self.call('getExtendedMetadata', {'id': ident})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'title'), 'First song')
        self.assertIsNone(self.find(root, 'authToken'))
        status, root = self.call('getExtendedMetadata', {'id': self.service.object_id('album', 'album-one')})
        self.assertEqual(status, 200)
        collection = root.find('.//{' + NS + '}mediaCollection')
        self.assertEqual(collection.get('readOnly'), 'true')

    def test_album_tracks_follow_disc_and_track_order(self):
        self.library.tracks[1].update(disc_number='1/2', track_number='9/12')
        self.library.tracks[2].update(disc_number='1/2', track_number='2/12')
        ident = self.service.object_id('album', 'album-one')
        status, root = self.call('getMetadata', {'id': ident})
        self.assertEqual(status, 200)
        titles = [node.text for node in root.findall('.//{' + NS + '}mediaMetadata/{' + NS + '}title')]
        self.assertEqual(titles, ['Second song', 'First song'])

    def test_audio_details_describe_delivery_even_when_the_source_is_lossless(self):
        self.library.tracks[1]['quality'] = 'Lossless'
        ident = self.service.object_id('track', 1)
        status, root = self.call('getExtendedMetadata', {'id': ident})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'type'), 'ARRIFY_AUDIO_FORMAT')
        status, root = self.call('getExtendedMetadataText', {'id': ident, 'type': 'ARRIFY_AUDIO_FORMAT'})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'getExtendedMetadataTextResult'), 'Audio format: MP3')

    def test_account_notification_acknowledges_empty_wsdl_response_without_granting_access(self):
        before = self.a.db.total_changes
        status, raw = self.service.dispatch(request('reportAccountAction', {'type': 'addAccount'}),
                                            NS + '#reportAccountAction')
        self.assertEqual(status, 200)
        response = E.fromstring(raw).find('{' + SOAP + '}Body/{' + NS + '}reportAccountActionResponse')
        self.assertIsNotNone(response)
        self.assertEqual(list(response), [])
        self.assertEqual(self.a.db.total_changes, before)
        self.assertEqual(self.service.dispatch(request('getMetadata', {'id': 'root'}),
                                                NS + '#getMetadata')[0], 500)
        for args in ({}, {'type': 'unknown'}, {'type': 'addAccount', 'user': 'private-value'}):
            self.assertEqual(self.service.dispatch(request('reportAccountAction', args),
                                                   NS + '#reportAccountAction')[0], 500)

    def test_search_categories_and_presentation_map_include_stations_with_matching_ids(self):
        status, root = self.call('getMetadata', {'id': 'search'})
        self.assertEqual(status, 200)
        categories = {node.findtext('{' + NS + '}id') for node in root.findall('.//{' + NS + '}mediaCollection')}
        presentation = E.parse(Path(__file__).resolve().parents[1] / 'web/assets/sonos/presentation.xml')
        mappings = {node.get('id'): node.get('mappedId') for node in presentation.findall('.//Category')}
        self.assertEqual(categories, {'all', 'artists', 'albums', 'tracks', 'playlists', 'stations'})
        self.assertEqual(mappings, {key: key for key in categories})

    def test_track_and_all_search_match_punctuation_typos_and_artist_tokens_without_playback(self):
        from app.search import Search
        self.library.tracks[1].update(title="Don't You (Forget About Me)", artist='Simple Minds',
                                      album='The Best of Simple Minds', release_year=1985)
        self.library.search = Search(list(self.library.tracks.values()), [], [])
        queries = ("Don't You (Forget About Me)", 'Dont you forget about me',
                   'Don’t you forget about me', 'Forget about me dont you',
                   'Dont you forgte about me', 'Simple Minds dont you forget about me')
        with patch.object(self.service, 'rows', side_effect=AssertionError('Track search must reuse the published index')):
            for query in queries:
                with self.subTest(query=query):
                    status, root = self.call('search', {'id':'tracks', 'term':query})
                    self.assertEqual(status,200)
                    self.assertEqual(self.find(root,'total'),'1')
                    self.assertEqual(self.find(root,'title'),"Don't You (Forget About Me) (1985)")
        status, root = self.call('search', {'id':'all','term':'Dont you forget about me'})
        self.assertEqual(status,200)
        self.assertEqual(self.find(root,'total'),'1')
        self.assertEqual(self.find(root,'title'),"Don't You (Forget About Me) (1985)")
        self.assertNotIn('_search_order',E.tostring(root,encoding='unicode'))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0],0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0],0)
        with self.assertLogs('app.sonos_service',level='WARNING') as logged:
            self.call('search',{'id':'tracks','term':'Dont you forget about me'})
        text='\n'.join(logged.output)
        self.assertIn('category=tracks count=1 total=1',text)
        for private in ('Dont you forget about me',self.login['token'],self.login['key'],self.household):
            self.assertNotIn(private,text)

    def test_all_search_mixed_results_have_stable_cross_page_order_and_counts(self):
        for tid in (1,2):
            self.library.tracks[tid].update(title='Match Song '+str(tid),artist='Match Artist',
                                          artist_id='match-artist',album='Match Album',album_id='match-album')
        Playlists(self.a,self.library).edit(self.uid,{'name':'Match Playlist','track_ids':[1]})
        self.library.music=SimpleNamespace(playlist_definitions=[{'slug':'match-station','name':'Match Station'}],
                                          collection_section=lambda slug:'channels')
        self.a.db.execute('INSERT INTO station_preferences(user_id,items,revision) VALUES(?,?,?)',
                          (self.uid,json.dumps([{'slug':'match-station'}]),1))
        def entries(root):
            result=root.find('.//{'+NS+'}searchResult')
            return [(n.tag,n.findtext('{'+NS+'}id')) for n in result
                    if n.tag in ('{'+NS+'}mediaCollection','{'+NS+'}mediaMetadata')]
        status, root=self.call('search',{'id':'all','term':'match','count':100})
        self.assertEqual(status,200)
        whole=entries(root);self.assertEqual(len(whole),6)
        self.assertEqual(self.find(root,'total'),'6')
        paged=[]
        for index in range(6):
            status, root=self.call('search',{'id':'all','term':'match','index':index,'count':1})
            self.assertEqual(status,200);self.assertEqual(self.find(root,'count'),'1')
            self.assertEqual(self.find(root,'total'),'6');paged.extend(entries(root))
        self.assertEqual(paged,whole);self.assertEqual(len(set(paged)),6)
        _, empty=self.call('search',{'id':'all','term':'match','index':6,'count':1})
        self.assertEqual(self.find(empty,'count'),'0');self.assertEqual(entries(empty),[])

    def test_browser_link_polling_has_documented_faults_then_retries_successfully(self):
        status, root = self.call('getAppLink', {'householdId': self.household})
        self.assertEqual(status, 200)
        code, device = self.find(root, 'linkCode'), self.find(root, 'linkDeviceId')
        self.assertEqual(len(code), 32)
        args = {'householdId': self.household, 'linkCode': code, 'linkDeviceId': device}
        status, pending = self.call('getDeviceAuthToken', args)
        self.assertEqual(status, 500)
        self.assertEqual(pending.findtext('.//faultcode'), 'Client.NOT_LINKED_RETRY')
        self.assertEqual(self.find(pending, 'SonosError'), '5')
        self.assertEqual(self.find(pending, 'ExceptionInfo'), 'NOT_LINKED_RETRY')
        self.service.auth.approve(code, self.web)
        status, first = self.call('getDeviceAuthToken', args)
        self.assertEqual(status, 200)
        status, second = self.call('getDeviceAuthToken', args)
        self.assertEqual(status, 200)
        self.assertEqual(self.find(first, 'authToken'), self.find(second, 'authToken'))
        with self.assertLogs('app.sonos_service', level='WARNING') as logged:
            status, denied = self.call('getDeviceAuthToken', {**args, 'linkDeviceId': 'x' * 43})
        self.assertEqual(status, 500)
        self.assertEqual(self.find(denied, 'SonosError'), '6')
        self.assertIn('device-proof-mismatch', logged.output[0])
        for secret in (code, device, self.find(first, 'authToken')):
            self.assertNotIn(secret, ''.join(logged.output))

    def test_startup_diagnostics_accept_only_bounded_client_labels_and_numeric_service_ids(self):
        agents = {'Linux UPnP/1.0 Sonos/26.7-48310 (ZP120)': 'player',
                  'Linux UPnP/1.0 Sonos/80.1 (S38)': 'player',
                  'Linux UPnP/1.0 Sonos/31.3 (ICRU_iPhone3,1)': 'controller',
                  'Sonos/80.1 (iPad; iOS 18)': 'controller',
                  'SonosCloud/1.0': 'cloud', 'private-user-agent': 'other',
                  'SonosCloud/' + 'a' * 513: 'other'}
        for agent, expected in agents.items():
            with self.subTest(agent=agent[:40]):
                self.assertEqual(client_type(agent), expected)
        callback = 'sonos-2://x-callback-url/addAccount?' + urlencode({'state':
            urlencode({'sid': 3079, 'OAuthDeviceID': 'private-device', 'callbackPath': '/addAccount'})})
        self.assertEqual(callback_service_id(callback), 3079)
        self.assertEqual(callback_service_id(callback.replace('sonos-2:', 'sonos:')), 3079)
        for state in ('sid=0', 'sid=-1', 'sid=0003079', 'sid=2147483648',
                      'sid=3079&sid=3080', 'sid=private-secret', 'sid=１２３'):
            with self.subTest(state=state):
                self.assertIsNone(callback_service_id('sonos-2://x-callback-url/addAccount?' +
                                                    urlencode({'state': state})))
        for invalid in (None, '', callback.replace('sonos-2:', 'https:'),
                        callback.replace('x-callback-url', 'private.example.com'),
                        callback + '&state=sid%3D123', callback + '#private-secret',
                        callback + '\nprivate-secret', 'x' * 2049):
            self.assertIsNone(callback_service_id(invalid))

    def test_startup_diagnostics_distinguish_issuance_and_retry_without_exposing_inputs(self):
        callback = 'sonos-2://x-callback-url/addAccount?' + urlencode({'state':
            urlencode({'sid': 3079, 'OAuthDeviceID': 'private-device', 'callbackPath': '/addAccount'})})
        with self.assertLogs('app.sonos_service', level='WARNING') as logged:
            status, raw = self.service.dispatch(request('getAppLink',
                {'householdId': self.household, 'callbackPath': callback}), NS + '#getAppLink', client='controller')
            root = E.fromstring(raw)
            code, device = (self.find(root, name) for name in ('linkCode', 'linkDeviceId'))
            self.service.auth.approve(code, self.web)
            args = {'householdId': self.household, 'linkCode': code, 'linkDeviceId': device}
            status, first = self.service.dispatch(request('getDeviceAuthToken', args),
                                                 NS + '#getDeviceAuthToken', client='controller')
            status, repeated = self.service.dispatch(request('getDeviceAuthToken', args),
                                                    NS + '#getDeviceAuthToken', client='player')
        self.assertEqual(first, repeated)
        text = '\n'.join(logged.output)
        self.assertIn('operation=getAppLink status=200 client=controller link=- service_id=3079', text)
        self.assertIn('operation=getDeviceAuthToken status=200 client=controller link=issued', text)
        self.assertIn('operation=getDeviceAuthToken status=200 client=player link=reused', text)
        first = E.fromstring(first)
        for secret in (callback, self.household, code, device, self.web, 'private-device',
                       self.find(first, 'authToken'), self.find(first, 'privateKey'),
                       self.find(first, 'userIdHashCode')):
            self.assertNotIn(secret, text)
        with self.assertNoLogs('app.sonos_service', level='WARNING'):
            self.call('getMetadata', {'id': 'root'})

    def test_startup_diagnostics_report_terminal_failures_but_do_not_log_pending_polls(self):
        link = self.service.auth.begin(self.household)
        args = {'householdId': self.household, 'linkCode': link['linkCode'], 'linkDeviceId': link['linkDeviceId']}
        with self.assertNoLogs('app.sonos_service', level='WARNING'):
            status, raw = self.service.dispatch(request('getDeviceAuthToken', args), NS + '#getDeviceAuthToken')
        self.assertEqual(status, 500)
        with self.assertLogs('app.sonos_service', level='WARNING') as logged:
            self.service.dispatch(request('getDeviceAuthToken', {**args, 'linkDeviceId': 'bad-secret'}),
                                  NS + '#getDeviceAuthToken', client='raw-private-header')
        self.assertIn('operation=getDeviceAuthToken status=500 client=other', '\n'.join(logged.output))
        self.assertNotIn('raw-private-header', '\n'.join(logged.output))
        self.assertNotIn('bad-secret', '\n'.join(logged.output))

    def test_station_search_filters_before_paging_without_changing_browse_order_or_playback(self):
        self.library.music = SimpleNamespace(playlist_definitions=[
            {'slug': 'the-spectrum', 'name': 'The Spectrum'},
            {'slug': 'sirius-thebridge', 'name': 'The Bridge'},
            {'slug': 'sirius-classicrewind', 'name': 'Classic Rewind'},
            {'slug': 'hidden', 'name': 'The Hidden'},
            {'slug': 'unselected', 'name': 'The Unselected'}], collection_section=lambda slug: 'channels')
        preferences = [
            {'slug': 'the-spectrum'}, {'slug': 'sirius-classicrewind'},
            {'slug': 'sirius-thebridge'}, {'slug': 'hidden', 'hidden': True},
            {'slug': 'missing'}]
        self.a.db.execute('INSERT INTO station_preferences(user_id,items,revision) VALUES(?,?,?)',
                          (self.uid, json.dumps(preferences), 1))
        def programs(root):
            return [(node.findtext('{' + NS + '}id'), node.findtext('{' + NS + '}title'),
                     node.findtext('{' + NS + '}itemType'))
                    for node in root.findall('.//{' + NS + '}mediaMetadata')]
        with patch.object(self.service, 'rows', side_effect=AssertionError('Station search must not scan tracks')):
            status, original = self.call('getMetadata', {'id': 'channels'})
            self.assertEqual(status, 200)
            self.assertEqual([row[1] for row in programs(original)], ['The Spectrum', 'Classic Rewind', 'The Bridge'])
            status, first = self.call('search', {'id': 'stations', 'term': 'tHe', 'count': 1})
            self.assertEqual(status, 200)
            status, last = self.call('search', {'id': 'stations', 'term': 'tHe', 'count': 1, 'index': 1})
            self.assertEqual(status, 200)
            self.assertEqual(self.find(first, 'total'), '2')
            self.assertEqual(self.find(last, 'total'), '2')
            found = programs(first) + programs(last)
            self.assertEqual([row[1] for row in found], ['The Bridge', 'The Spectrum'])
            self.assertTrue(all(row[2] == 'program' for row in found))
            self.assertEqual({row[0] for row in found}, {row[0] for row in programs(original) if row[1].startswith('The')})
            status, single = self.call('search', {'id': 'stations', 'term': 'sPeCtRuM'})
            self.assertEqual(status, 200)
            self.assertEqual([row[1] for row in programs(single)], ['The Spectrum'])
            status, missing = self.call('search', {'id': 'stations', 'term': 'not a channel'})
            self.assertEqual(status, 200)
            self.assertEqual(self.find(missing, 'total'), '0')
            self.assertEqual(programs(missing), [])
        status, all_results = self.call('search', {'id':'all','term':'the'})
        self.assertEqual(status,200)
        self.assertEqual([row[1] for row in programs(all_results)],['The Bridge','The Spectrum'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        for term in ('', 'a' * 201):
            self.assertEqual(self.call('search', {'id': 'stations', 'term': term})[0], 500)

        other_id = self.a.db.execute('SELECT id FROM users WHERE username=?', ('bobby',)).fetchone()[0]
        self.a.db.execute('INSERT INTO station_preferences(user_id,items,revision) VALUES(?,?,?)',
                          (other_id, json.dumps([{'slug': 'sirius-thebridge'}]), 1))
        link = self.sonos.begin(self.household)
        self.sonos.approve(link['linkCode'], self.a.login('bobby', 'correct horse battery staple'))
        other = self.sonos.poll(link['linkCode'], link['linkDeviceId'], self.household)
        login = {'token': other['authToken'], 'key': other['privateKey'], 'householdId': self.household}
        status, root = self.call('search', {'id': 'stations', 'term': 'the'}, credentials=login)
        self.assertEqual(status, 200)
        self.assertEqual([row[1] for row in programs(root)], ['The Bridge'])
