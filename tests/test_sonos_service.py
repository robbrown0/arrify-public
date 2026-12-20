"""SMAPI protocol tests using real linked accounts and private playlists."""
import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from xml.etree import ElementTree as E
from app.playlists import Playlists
from app.sonos_service import SonosService, SOAP, NS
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
        ident = self.service.object_id('track', 1)
        status, root = self.call('getMediaMetadata', {'id': ident})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'title'), 'One & <two>')
        self.assertEqual(self.find(root, 'artist'), 'Artist One')
        self.assertEqual(self.find(root, 'album'), 'First album')
        self.assertEqual(self.find(root, 'duration'), '31')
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

    def test_search_categories_and_presentation_map_include_stations_with_matching_ids(self):
        status, root = self.call('getMetadata', {'id': 'search'})
        self.assertEqual(status, 200)
        categories = {node.findtext('{' + NS + '}id') for node in root.findall('.//{' + NS + '}mediaCollection')}
        presentation = E.parse(Path(__file__).resolve().parents[1] / 'web/assets/sonos/presentation.xml')
        mappings = {node.get('id'): node.get('mappedId') for node in presentation.findall('.//Category')}
        self.assertEqual(categories, {'artists', 'albums', 'tracks', 'playlists', 'stations'})
        self.assertEqual(mappings, {key: key for key in categories})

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
