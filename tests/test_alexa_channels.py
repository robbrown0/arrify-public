"""Alexa channels honor personal stations and reserve a continuous radio queue."""
import json
import threading
from types import SimpleNamespace, MethodType
from unittest.mock import Mock
from urllib.parse import parse_qs, urlsplit

from app.catalog_engine import Catalog
from app.playback_work import PlaybackWorkBusy
from test_alexa import Fixture


class AlexaChannelTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        definitions = [
            {'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'},
            {'slug': 'sirius-80son8', 'name': '80s on 8', 'section': 'channels'},
            {'slug': 'sirius-1stwave', 'name': '1st Wave', 'section': 'channels'},
            {'slug': 'custom-chill', 'name': 'Custom Chill', 'section': 'channels'},
            {'slug': 'ordinary-playlist', 'name': 'Ordinary Playlist', 'section': 'playlists'},
        ]
        self.members = {'the-spectrum': [1, 2, 3], 'sirius-80son8': [1, 3],
                        'sirius-1stwave': [2, 3], 'custom-chill': [1]}
        music = SimpleNamespace(playlist_definitions=definitions, lock=threading.RLock(),
            radio_artists={1: 'One', 2: 'One', 3: 'Two'}, channel_weights={})
        music.collection_section = lambda slug: next((r['section'] for r in definitions if r['slug'] == slug), 'playlists')
        music.playback_channel_tracks = Mock(side_effect=lambda slug: list(self.members.get(slug, [])))
        music.radio_pick = Mock(wraps=MethodType(Catalog.radio_pick, music))
        self.library.music = music
        # A playback request must not wait for count/artwork publication.
        self.library.collections = Mock(side_effect=AssertionError('Do not join the catalog writer for channel selection.'))

    def saved(self):
        return json.loads(self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0])

    def preferences(self, uid, *rows):
        self.a.db.execute('INSERT OR REPLACE INTO station_preferences VALUES(?,?,?)',
                          (uid, json.dumps(list(rows)), 1))

    def channel(self, query='The Spectrum'):
        return self.play('play', kind='channel', query=query)['play']

    def test_named_channel_uses_the_shared_radio_picker_without_changing_phone(self):
        self.a.db.execute('INSERT OR REPLACE INTO player VALUES(?,?)', (self.uid, '{"current":99}'))
        first = self.channel()
        self.assertEqual(self.saved()['channel'], 'the-spectrum')
        self.assertEqual(self.saved()['label'], 'The Spectrum')
        self.assertEqual(len(self.saved()['ids']), 1)
        self.library.music.radio_pick.assert_called_once()
        self.assertEqual(self.library.music.radio_pick.call_args.kwargs['candidates'], [1, 2, 3])
        self.assertEqual(self.a.db.execute('SELECT state FROM player WHERE user_id=?', (self.uid,)).fetchone()[0], '{"current":99}')
        self.assertIn(first['token'], json.dumps(self.saved()['current']))

    def test_spoken_numbers_leading_the_and_station_names(self):
        for name, slug in [('Spectrum', 'the-spectrum'), ('the spectrum', 'the-spectrum'),
                           ('eighties on eight', 'sirius-80son8'), ('80s on eight', 'sirius-80son8'),
                           ('first wave', 'sirius-1stwave')]:
            with self.subTest(name=name):
                self.channel(name)
                self.assertEqual(self.saved()['channel'], slug)

    def test_personal_visibility_and_preparing_channels_are_account_scoped(self):
        self.preferences(self.uid, {'slug': 'custom-chill', 'name': 'Custom Chill', 'hidden': False},
                         {'slug': 'the-spectrum', 'name': 'The Spectrum', 'hidden': True},
                         {'slug': 'not-ready', 'name': 'Not Ready', 'hidden': False})
        self.channel('Custom Chill')
        before = self.saved()
        for name in ('The Spectrum', 'Ordinary Playlist', 'a nonexistent station'):
            with self.assertRaises(ValueError):
                self.channel(name)
            self.assertEqual(self.saved(), before)
        with self.assertRaisesRegex(ValueError, 'preparing'):
            self.channel('Not Ready')
        with self.assertRaises(ValueError):
            self.playback.select_channel(self.other, 'Custom Chill')
        self.assertEqual(self.playback.select_channel(self.other, 'The Spectrum')['channel'], 'the-spectrum')

    def test_empty_channel_and_ambiguous_names_do_not_replace_playback(self):
        self.channel()
        before = self.saved()
        self.members['sirius-80son8'] = []
        with self.assertRaisesRegex(ValueError, 'no available songs'):
            self.channel('80s on 8')
        self.preferences(self.uid, {'slug': 'missing-a', 'name': 'Chill', 'hidden': False},
                         {'slug': 'missing-b', 'name': 'Chill', 'hidden': False})
        with self.assertRaisesRegex(ValueError, 'several matches'):
            self.channel('Chill')
        self.assertEqual(self.saved(), before)

    def test_channel_keeps_reserving_tracks_and_bounds_overnight_history(self):
        current = self.channel()
        for _ in range(90):
            next_item = self.play('nearly_finished', token=current['token'])['play']
            self.assertEqual(next_item['expectedPreviousToken'], current['token'])
            self.assertNotEqual(next_item['title'], current['title'])
            self.play('started', token=next_item['token'])
            current = next_item
        state = self.saved()
        self.assertLessEqual(len(state['ids']), 66)
        self.assertLessEqual(state['index'], 64)
        self.assertEqual(state['current']['id'], state['ids'][state['index']])
        grant = parse_qs(urlsplit(current['url']).query)['grant'][0]
        self.assertEqual(self.playback.stream_identity(grant, state['current']['id'], 'audio')['id'], self.uid)

    def test_queued_events_recover_missing_started_and_fence_duplicate_callbacks(self):
        first = self.channel()
        request = {'action': 'nearly_finished', 'token': first['token'], 'device_id': 'echo-one', 'request_id': 'one-reservation'}
        second = self.playback.command(self.tokens['access_token'], request)['play']
        calls = self.library.music.radio_pick.call_count
        self.assertEqual(self.playback.command(self.tokens['access_token'], request)['play'], second)
        self.assertEqual(self.library.music.radio_pick.call_count, calls)
        third = self.play('nearly_finished', token=second['token'])['play']
        self.assertEqual(self.saved()['index'], 1)
        self.assertEqual(third['expectedPreviousToken'], second['token'])
        self.play('started', token=second['token'])
        self.play('finished', token=first['token'])
        self.assertTrue(self.saved()['playing'])

    def test_next_previous_pause_resume_and_switching_back_to_songs(self):
        first = self.channel()
        second = self.play('next', token=first['token'])['play']
        previous = self.play('previous', token=second['token'], offset_ms=0)['play']
        self.assertEqual(first['title'], previous['title'])
        self.play('pause', token=previous['token'], offset_ms=1250)
        resumed = self.play('resume')['play']
        self.assertEqual(resumed['offsetInMilliseconds'], 1250)
        self.play('play', kind='song', query='First song')
        self.assertNotIn('channel', self.saved())
        self.assertTrue(self.play('next')['stop'])

    def test_shuffle_and_loop_keep_the_existing_radio_reservation(self):
        first = self.channel()
        second = self.play('nearly_finished', token=first['token'])['play']
        before = self.saved()
        for action in ('shuffle_on', 'shuffle_off', 'loop_on', 'loop_off'):
            result = self.play(action)
            self.assertIn('Channels already', result['message'])
            self.assertNotIn('play', result)
            self.assertNotIn('clear_enqueued', result)
            self.assertEqual(self.saved()['queued']['token'], second['token'])
            self.assertEqual(self.saved()['ids'], before['ids'])

    def test_future_reservations_read_fresh_committed_membership(self):
        self.channel()
        self.members['the-spectrum'] = [3]
        next_item = self.play('next')['play']
        self.assertEqual(next_item['title'], 'Other song')
        self.members['the-spectrum'] = [1]
        following = self.play('nearly_finished', token=next_item['token'])['play']
        self.assertEqual(following['title'], 'First song')

    def test_catalog_deferral_is_a_retryable_response_and_preserves_playback(self):
        self.channel()
        before = self.saved()
        self.library.music.playback_channel_tracks.side_effect = PlaybackWorkBusy()
        with self.assertRaisesRegex(ValueError, 'busy'):
            self.play('next')
        self.assertEqual(self.saved(), before)

    def test_stale_or_invalid_picker_cannot_escape_the_channel(self):
        self.channel()
        before = self.saved()
        self.members['sirius-80son8'] = [999]
        with self.assertRaisesRegex(ValueError, 'no available songs'):
            self.channel('80s on 8')
        self.library.music.radio_pick.return_value = 999
        self.library.music.radio_pick.side_effect = None
        with self.assertRaisesRegex(ValueError, 'no available songs'):
            self.play('next')
        self.assertEqual(self.saved(), before)

    def test_index_publication_does_not_hold_account_authorization(self):
        self.channel()
        before = self.saved()
        entered, release = threading.Event(), threading.Event()
        def hold():
            with self.library.index_lock:
                entered.set()
                release.wait(2)
        worker = threading.Thread(target=hold)
        worker.start()
        self.assertTrue(entered.wait(1))
        try:
            with self.assertRaisesRegex(ValueError, 'library is busy'):
                self.play('next')
            self.assertEqual(self.auth.identity(self.tokens['access_token'])['id'], self.uid)
            self.assertEqual(self.saved(), before)
        finally:
            release.set()
            worker.join(1)
