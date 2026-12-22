"""REST root grids retain SMAPI IDs, source visibility and bounded artwork."""
import json
from types import SimpleNamespace
from unittest.mock import patch

from app.playlists import Playlists
from app.sonos_browse import page
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture


class SonosRootBrowseTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.collections = [
            {'slug': 'z-mix', 'name': 'Zulu Mix', 'section': 'playlists', 'tracks': 2,
             'artwork': '/api/v1/artwork/2?r=2'},
            {'slug': 'a-mix', 'name': 'Alpha Mix', 'section': 'playlists', 'tracks': 1,
             'artwork': '/api/v1/artwork/3?r=2'},
            {'slug': 'mood-calm', 'name': 'Calm', 'section': 'moods', 'tracks': 1,
             'artwork': '/api/v1/artwork/1?r=2'},
            {'slug': 'hidden', 'name': 'Hidden', 'section': 'playlists', 'tracks': 1, 'hidden': True},
            {'slug': 'jazz-for-sleep', 'name': 'Legacy Snapshot', 'section': 'playlists', 'tracks': 1},
        ]
        self.members = {'z-mix': [2, 1], 'a-mix': [3], 'mood-calm': [1]}
        self.library.collections = lambda: [dict(row) for row in self.collections]
        self.library.collection_ids = lambda slug: list(self.members[slug])
        self.library.music = SimpleNamespace(playlist_definitions=[
            {'slug': 'sirius-thebridge', 'name': 'The Bridge', 'section': 'channels'},
            {'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels')
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        credentials = self.connect()
        self.user = self.sonos.identity(credentials['authToken'], self.household)
        self.service.artwork = SimpleNamespace(url=lambda slug:
            'https://music.example.com/sonos-assets/channels/' + slug + '.png?v=actual-source')
        self.a.db.execute('INSERT INTO station_preferences(user_id,items,revision) VALUES(?,?,1)',
            (self.uid, json.dumps([{'slug': 'sirius-thebridge', 'name': 'The Bridge', 'hidden': False},
                                  {'slug': 'the-spectrum', 'name': 'The Spectrum', 'hidden': True}])))

    @staticmethod
    def views(result):
        return {view['content']['container']['name']: view for view in result['views']}

    def test_documented_root_shape_uses_grid_views_real_categories_and_actual_channel_art(self):
        result = page(self.service, self.user)
        views = self.views(result)
        self.assertEqual(result['id'], {'objectId': 'root'})
        self.assertEqual(result['total'], 4)
        self.assertEqual(list(views), ['Your Library', 'Channels', 'Curated Playlists', 'Moods'])
        self.assertNotIn('displayType', result)  # Deprecated at Page and Item levels.
        for view in result['views']:
            self.assertEqual(view['displayType'], 'arrifyGrid')
            self.assertEqual(view['total'], len(view['items']))
            self.assertLessEqual(view['total'], 100)
            self.assertFalse(view['browsePolicies']['canPlay'])
        library = views['Your Library']['items']
        self.assertEqual([row['id']['objectId'] for row in library],
                         ['tracks', 'artists', 'albums', 'playlists', 'channels'])
        for item in library:
            ident = item['id']['objectId']
            self.assertEqual(item['content']['container']['imageUrl'],
                'https://music.example.com/sonos-assets/category-' + ident + '.png?v=browse-v1')
            self.assertEqual(item['browsePolicies'], {'canPlay': False, 'canEnumerate': True})
            self.assertNotIn('displayType', item)
        channels = views['Channels']['items']
        self.assertEqual(len(channels), 1)
        self.assertEqual(channels[0]['content']['container']['name'], 'The Bridge')
        self.assertEqual(channels[0]['content']['container']['type'], 'program')
        self.assertIn('/channels/sirius-thebridge.png?', channels[0]['content']['container']['imageUrl'])
        self.assertEqual(channels[0]['browsePolicies'], {'canPlay': True, 'canEnumerate': False})
        self.assertFalse(views['Moods']['browsePolicies']['canEnumerate'])
        self.assertFalse(views['Moods']['browsePolicies']['canAddToFavorites'])

    def test_every_actionable_item_and_view_resolves_through_existing_smapi(self):
        result = page(self.service, self.user)
        for view in result['views']:
            if view['browsePolicies']['canEnumerate']:
                self.service.browse(self.user, view['id']['objectId'], count=1)
            for item in view['items']:
                ident = item['id']['objectId']
                self.assertEqual(item['content']['container']['id'], item['id'])
                self.assertLessEqual(len(ident), 128)
                if item['content']['container']['type'] == 'program':
                    metadata = self.service.extended(self.user, ident)['mediaMetadata']
                    self.assertEqual(metadata['id'], ident)
                    self.assertEqual(metadata['itemType'], 'program')
                else:
                    self.service.browse(self.user, ident, count=1, recursive=True)

    def test_curated_and_mood_views_keep_source_order_and_collection_policies(self):
        views = self.views(page(self.service, self.user))
        self.assertEqual([row['content']['container']['name'] for row in views['Curated Playlists']['items']],
                         ['Zulu Mix', 'Alpha Mix'])
        self.assertEqual([row['content']['container']['name'] for row in views['Moods']['items']], ['Calm'])
        for name in ('Curated Playlists', 'Moods'):
            for item in views[name]['items']:
                metadata = self.service.extended(self.user, item['id']['objectId'])['mediaCollection']
                self.assertEqual(item['content']['container']['type'], metadata['itemType'])
                self.assertEqual(item['content']['container']['imageUrl'], metadata['albumArtURI'])
                self.assertEqual(item['browsePolicies'], {'canPlay': metadata['canPlay'],
                                                         'canEnumerate': metadata['canEnumerate']})
        outward = json.dumps(views)
        self.assertNotIn('Hidden', outward)
        self.assertNotIn('Legacy Snapshot', outward)

    def test_each_global_grid_caps_at_100_before_signing_page_artwork(self):
        self.collections = [{'slug': section + '-' + str(index), 'name': section + ' ' + str(index),
            'section': section, 'tracks': 1, 'artwork': '/api/v1/artwork/1'}
            for section in ('playlists', 'moods') for index in range(125)]
        self.members = {row['slug']: [1] for row in self.collections}
        with patch.object(self.service.playback, 'media_url', wraps=self.service.playback.media_url) as mint:
            views = self.views(page(self.service, self.user))
        self.assertEqual(views['Curated Playlists']['total'], 100)
        self.assertEqual(views['Moods']['total'], 100)
        self.assertEqual(mint.call_count, 200)
        self.assertTrue(all(view['total'] <= 100 for view in views.values()))
        self.assertEqual(views['Curated Playlists']['items'][-1]['content']['container']['name'], 'playlists 99')

    def test_private_shared_and_hidden_sources_keep_the_existing_account_fences(self):
        playlists = Playlists(self.a, self.library)
        mine = playlists.edit(self.uid, {'name': 'My Private', 'track_ids': [1], 'visibility': 'private'})['id']
        shared = playlists.edit(self.other, {'name': 'Shared', 'track_ids': [2], 'visibility': 'shared'})['id']
        private = playlists.edit(self.other, {'name': 'Other Private', 'track_ids': [3], 'visibility': 'private'})['id']
        result = page(self.service, self.user)
        tile = next(item for item in self.views(result)['Your Library']['items'] if item['id']['objectId'] == 'playlists')
        children = self.service.browse(self.user, tile['id']['objectId'])['mediaCollection']
        ids = {row['id'] for row in children}
        self.assertIn(self.service.object_id('playlist', mine), ids)
        self.assertIn(self.service.object_id('playlist', shared), ids)
        self.assertNotIn(self.service.object_id('playlist', private), ids)
        with self.assertRaises(LookupError):
            self.service.browse(self.user, self.service.object_id('playlist', private))
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.other,))
        self.assertNotIn(self.service.object_id('playlist', shared),
            {row['id'] for row in self.service.browse(self.user, 'playlists')['mediaCollection']})
        text = json.dumps(result)
        self.assertNotIn('My Private', text)
        self.assertNotIn('Other Private', text)
        self.assertNotIn('The Spectrum', text)

    def test_page_does_not_make_listening_history_or_modify_accounts_or_native_queues(self):
        tables = ('users', 'sessions', 'native_families', 'sonos_families', 'sonos_access',
                  'sonos_links', 'personal_playlists', 'speaker_queues', 'history')
        def snapshot():
            return {table: [tuple(row) for row in self.a.db.execute('SELECT * FROM ' + table)] for table in tables}
        before = snapshot()
        first = page(self.service, self.user)
        self.assertEqual(snapshot(), before)
        self.a.db.execute('INSERT INTO history(user_id,track_id,played_at) VALUES(?,?,?)', (self.uid, 3, self.clock))
        self.assertEqual(first, page(self.service, self.user))
        self.assertNotIn(self.user['family'], json.dumps(first))

    def test_empty_real_sections_are_omitted_instead_of_filling_in_recommendations(self):
        self.collections = []
        self.a.db.execute('UPDATE station_preferences SET items=? WHERE user_id=?', ('[]', self.uid))
        result = page(self.service, self.user)
        self.assertEqual(result['total'], 1)
        self.assertEqual(list(self.views(result)), ['Your Library'])
