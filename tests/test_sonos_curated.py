"""Curated finite collections share Arrify visibility, ordering and cover art."""
from unittest.mock import patch
from xml.etree import ElementTree as E

from app.playlists import Playlists
from app.sonos_service import SonosService, NS
from test_sonos_auth import SonosFixture
from test_sonos_service import request


class SonosCuratedTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.collections = [
            {'slug': 'z-mix', 'name': 'Zulu Mix', 'section': 'playlists', 'tracks': 5,
             'artwork': '/api/v1/artwork/2?r=2', 'artworks': ['/api/v1/artwork/2?r=2']},
            {'slug': 'a-mix', 'name': 'Alpha Mix', 'section': 'playlists', 'tracks': 2,
             'artwork': '/api/v1/artwork/3?r=2'},
            {'slug': 'mood-calm', 'name': 'Calm', 'section': 'moods', 'tracks': 1, 'artwork': None},
            {'slug': 'hidden-mix', 'name': 'Hidden Mix', 'section': 'playlists', 'tracks': 1, 'hidden': True},
            {'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels', 'tracks': 1},
            {'slug': 'jazz-for-sleep', 'name': 'Legacy Snapshot', 'section': 'playlists', 'tracks': 1},
            {'slug': 'other-section', 'name': 'Other Section', 'section': 'personal', 'tracks': 1},
        ]
        self.members = {'z-mix': [2, 1, 2, 3, 999], 'a-mix': [3, 1], 'mood-calm': [1],
                        'hidden-mix': [3], 'the-spectrum': [1], 'jazz-for-sleep': [1], 'other-section': [1]}
        self.library.collections = lambda: [dict(row) for row in self.collections]
        self.library.collection_ids = lambda slug: list(self.members[slug])
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        credentials = self.connect()
        self.login = {'token': credentials['authToken'], 'key': credentials['privateKey'], 'householdId': self.household}
        self.user = self.sonos.identity(credentials['authToken'], self.household)
        self.personal = Playlists(self.a, self.library).edit(self.uid,
            {'name': 'My Mix', 'track_ids': [1, 3], 'visibility': 'private'})['id']
        self.shared = Playlists(self.a, self.library).edit(self.other,
            {'name': 'Shared Mix', 'track_ids': [2], 'visibility': 'shared'})['id']
        self.private = Playlists(self.a, self.library).edit(self.other,
            {'name': 'Other Private Mix', 'track_ids': [3], 'visibility': 'private'})['id']

    def call(self, action, args=None, credentials=None):
        status, raw = self.service.dispatch(request(action, args, credentials or self.login),
                                            NS + '#' + action, playback_id='finite-curated-playback')
        return status, E.fromstring(raw)

    @staticmethod
    def find(root, key):
        return root.findtext('.//{' + NS + '}' + key)

    def test_all_search_keeps_private_and_hidden_collections_out_and_only_mints_the_page(self):
        with patch.object(self.service.playback,'media_url',wraps=self.service.playback.media_url) as mint:
            status,root=self.call('search',{'id':'all','term':'mix','count':100})
        self.assertEqual(status,200)
        ids={node.findtext('{'+NS+'}id') for node in root.findall('.//{'+NS+'}mediaCollection')}
        expected={self.service.object_id('curated',slug) for slug in ('z-mix','a-mix')}
        expected.update(self.service.object_id('playlist',pid) for pid in (self.personal,self.shared))
        self.assertEqual(ids,expected);self.assertEqual(mint.call_count,4)
        for query in ('Other Private Mix','Hidden Mix','Legacy Snapshot'):
            status,root=self.call('search',{'id':'all','term':query})
            self.assertEqual(status,200);self.assertEqual(self.find(root,'total'),'0')
        with patch.object(self.service.playback,'media_url',wraps=self.service.playback.media_url) as mint:
            status,root=self.call('search',{'id':'all','term':'mix','index':1,'count':1})
        self.assertEqual(status,200);self.assertEqual(self.find(root,'count'),'1')
        self.assertEqual(mint.call_count,1)
        self.assertNotIn('_art_tid',E.tostring(root,encoding='unicode'))

    def test_curated_playlists_and_moods_precede_personal_shared_playlists_in_source_order(self):
        status, root = self.call('getMetadata', {'id': 'playlists'})
        self.assertEqual(status, 200)
        entries = root.findall('.//{' + NS + '}mediaCollection')
        self.assertEqual([row.findtext('{' + NS + '}title') for row in entries],
                         ['Zulu Mix', 'Alpha Mix', 'Calm', 'My Mix', 'Shared Mix'])
        self.assertEqual([self.service.unpack(row.findtext('{' + NS + '}id'))[0] for row in entries],
                         ['curated', 'curated', 'curated', 'playlist', 'playlist'])
        self.assertEqual(self.find(root, 'total'), '5')
        self.assertTrue(all(row.get('readOnly') == 'true' for row in entries))

    def test_curated_recursive_enumeration_preserves_duplicates_order_and_available_members(self):
        ident = self.service.object_id('curated', 'z-mix')
        for recursive in ('false', 'true'):
            status, root = self.call('getMetadata', {'id': ident, 'recursive': recursive, 'index': 1, 'count': 2})
            self.assertEqual(status, 200)
            self.assertEqual(self.find(root, 'total'), '4')
            rows = root.findall('.//{' + NS + '}mediaMetadata')
            self.assertEqual([self.service.unpack(row.findtext('{' + NS + '}id')) for row in rows],
                             [('track', '1'), ('track', '2')])
        status, root = self.call('getMetadata', {'id': ident, 'count': 100})
        self.assertEqual(status, 200)
        self.assertEqual([self.service.unpack(n.text)[1] for n in root.findall('.//{' + NS + '}mediaMetadata/{' + NS + '}id')],
                         ['2', '1', '2', '3'])

    def test_curated_metadata_uses_the_existing_cover_through_scoped_sonos_art(self):
        ident = self.service.object_id('curated', 'z-mix')
        status, root = self.call('getExtendedMetadata', {'id': ident})
        self.assertEqual(status, 200)
        row = root.find('.//{' + NS + '}mediaCollection')
        self.assertEqual(row.findtext('{' + NS + '}itemType'), 'playlist')
        self.assertEqual(row.findtext('{' + NS + '}id'), ident)
        self.assertEqual(row.findtext('{' + NS + '}title'), 'Zulu Mix')
        self.assertEqual(row.findtext('{' + NS + '}canPlay'), 'true')
        self.assertEqual(row.findtext('{' + NS + '}canEnumerate'), 'true')
        self.assertEqual(row.get('readOnly'), 'true')
        from urllib.parse import parse_qs, urlsplit
        artwork = urlsplit(row.findtext('{' + NS + '}albumArtURI'))
        self.assertEqual(artwork.path, '/api/v1/sonos/artwork/2')
        self.assertEqual(self.service.playback.stream_identity(parse_qs(artwork.query)['grant'][0], 2, 'artwork')['family'],
                         self.user['family'])
        self.assertNotIn('_art_tid', E.tostring(root, encoding='unicode'))

    def test_page_and_search_only_mint_covers_for_returned_entries(self):
        with patch.object(self.service.playback, 'media_url', wraps=self.service.playback.media_url) as mint:
            status, root = self.call('getMetadata', {'id': 'playlists', 'index': 1, 'count': 1})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'title'), 'Alpha Mix')
        self.assertEqual(mint.call_count, 1)
        self.assertEqual(mint.call_args.args[1], 3)
        with patch.object(self.service.playback, 'media_url', wraps=self.service.playback.media_url) as mint:
            status, root = self.call('search', {'id': 'playlists', 'term': 'Zulu'})
        self.assertEqual(status, 200)
        self.assertEqual(self.find(root, 'total'), '1')
        self.assertEqual(self.find(root, 'title'), 'Zulu Mix')
        self.assertEqual(mint.call_count, 1)

    def test_finite_playback_uses_standard_track_metadata_uri_and_does_not_start_radio(self):
        ident = self.service.object_id('curated', 'a-mix')
        status, root = self.call('getMetadata', {'id': ident, 'recursive': 'true'})
        self.assertEqual(status, 200)
        ids = [node.text for node in root.findall('.//{' + NS + '}mediaMetadata/{' + NS + '}id')]
        self.library.technical = lambda tid: {'duration': 32}
        for track in ids:
            self.assertEqual(self.call('getMediaMetadata', {'id': track})[0], 200)
            status, uri = self.call('getMediaURI', {'id': track, 'action': 'EXPLICIT:PLAY'})
            self.assertEqual(status, 200)
            status, retry = self.call('getMediaURI', {'id': track, 'action': 'EXPLICIT:SEEK'})
            self.assertEqual(status, 200)
            self.assertEqual(self.find(uri, 'getMediaURIResult'), self.find(retry, 'getMediaURIResult'))
        for action in ('getMediaMetadata', 'getMediaURI'):
            self.assertEqual(self.call(action, {'id': ident})[0], 500)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)

    def test_hidden_channel_snapshot_and_unknown_collections_cannot_be_forged(self):
        for slug in ('hidden-mix', 'the-spectrum', 'jazz-for-sleep', 'other-section', 'unknown'):
            ident = self.service.object_id('curated', slug)
            for action in ('getMetadata', 'getExtendedMetadata'):
                with self.subTest(slug=slug, action=action):
                    self.assertEqual(self.call(action, {'id': ident})[0], 500)
        # A numeric curated ID is distinct from a personal ID with the same value.
        self.collections.append({'slug': str(self.personal), 'name': 'Numeric Curated', 'section': 'playlists', 'tracks': 1})
        self.members[str(self.personal)] = [2]
        personal = self.service.object_id('playlist', self.personal)
        curated = self.service.object_id('curated', str(self.personal))
        self.assertNotEqual(personal, curated)
        self.assertEqual(self.call('getExtendedMetadata', {'id': curated})[0], 200)
        self.assertEqual(self.find(self.call('getExtendedMetadata', {'id': personal})[1], 'title'), 'My Mix')

    def test_existing_private_shared_and_frozen_owner_permission_fences_remain(self):
        ident = self.service.object_id('playlist', self.private)
        for action in ('getMetadata', 'getExtendedMetadata'):
            self.assertEqual(self.call(action, {'id': ident})[0], 500)
        shared = self.service.object_id('playlist', self.shared)
        self.assertEqual(self.call('getMetadata', {'id': shared})[0], 200)
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.other,))
        self.assertEqual(self.call('getMetadata', {'id': shared})[0], 500)
        _, root = self.call('getMetadata', {'id': 'playlists'})
        text = E.tostring(root, encoding='unicode')
        self.assertIn('Zulu Mix', text)
        self.assertNotIn('Shared Mix', text)
        self.assertNotIn('Other Private Mix', text)
        self.assertEqual(self.call('getMetadata', {'id': 'playlists'}, credentials={'token': 'invalid', 'householdId': self.household})[0], 500)

    def test_catalog_version_tracks_curated_order_membership_names_art_and_visibility(self):
        def version():
            status, root = self.call('getLastUpdate')
            self.assertEqual(status, 200)
            return self.find(root, 'catalog')
        before = version()
        self.assertEqual(before, version())
        changes = [lambda: self.collections.reverse(),
                   lambda: self.collections[-1].update(name='Renamed Mix'),
                   lambda: self.members['z-mix'].reverse(),
                   lambda: self.collections[-1].update(artwork='/api/v1/artwork/1'),
                   lambda: self.collections[-1].update(hidden=True)]
        for change in changes:
            change()
            after = version()
            self.assertNotEqual(before, after)
            before = after
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)

    def test_unsupported_or_missing_cover_is_not_published_as_an_authenticated_app_url(self):
        self.collections[0]['artwork'] = 'https://private.example/artwork/2?session=private-token'
        self.collections[0]['artworks'] = []
        _, root = self.call('getExtendedMetadata', {'id': self.service.object_id('curated', 'z-mix')})
        self.assertIsNone(self.find(root, 'albumArtURI'))
        self.assertNotIn('private-token', E.tostring(root, encoding='unicode'))
