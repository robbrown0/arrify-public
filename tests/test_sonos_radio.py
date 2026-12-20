"""Native programmed radio retains its cursor across retries and many songs."""
from types import SimpleNamespace
from unittest.mock import patch
from app.sonos_service import SonosService
from app.speaker_queues import SpeakerQueueError
from test_sonos_auth import SonosFixture


class SonosRadioTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        credentials = self.connect()
        self.user = self.sonos.identity(credentials['authToken'], self.household)
        self.radio = self.service.radio
        self.container = self.radio.program(self.user, self.radio.channels(self.user)[0])['id']

    def test_retries_and_coordinator_changes_keep_the_session_and_window(self):
        queue = self.radio.session(self.user, self.container, 'stable-sonos-playback-id')
        first = self.radio.window(self.user, queue, {})
        self.assertEqual(len(first['items']), 10)
        self.assertEqual(first, self.radio.window(self.user, queue, {}))
        self.assertEqual(queue, self.radio.session(self.user, self.container, 'stable-sonos-playback-id'))
        self.assertNotEqual(queue, self.radio.session(self.user, self.container, 'another-playback-id'))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertNotIn('windowPlayhead', first)

    def test_channel_keeps_going_beyond_the_first_two_songs_with_distinct_occurrences(self):
        queue = self.radio.session(self.user, self.container, 'long-channel')
        first = self.radio.window(self.user, queue, {'upcomingWindowSize': '1'})
        current = first['items'][0]
        seen = {current['id']}
        for _ in range(40):
            window = self.radio.window(self.user, queue, {'itemId': current['id'], 'upcomingWindowSize': '1'})
            self.assertFalse(window['includesEndOfQueue'])
            current = window['items'][1]
            self.assertNotIn(current['id'], seen)
            seen.add(current['id'])
        self.assertEqual(len(seen), 41)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        policies = self.radio.context(self.user, queue)['playbackPolicies']
        self.assertTrue(policies['canSkip'])
        self.assertTrue(policies['canSkipBack'])
        self.assertTrue(policies['canSeek'])
        self.assertFalse(policies['limitedSkips'])

    def test_previous_window_unknown_item_and_other_family_do_not_reset_to_first_song(self):
        queue = self.radio.session(self.user, self.container, 'test-session')
        first = self.radio.window(self.user, queue, {'upcomingWindowSize': '2'})
        back = self.radio.window(self.user, queue, {'itemId': first['items'][1]['id'], 'previousWindowSize': '1'})
        self.assertEqual(back['items'][0]['id'], first['items'][0]['id'])
        with self.assertRaises(SpeakerQueueError):
            self.radio.window(self.user, queue, {'itemId': 'f' * 32})
        other = self.sonos.begin(self.household)
        self.sonos.approve(other['linkCode'], self.web)
        credentials = self.sonos.poll(other['linkCode'], other['linkDeviceId'], self.household)
        user = self.sonos.identity(credentials['authToken'], self.household)
        with self.assertRaises(SpeakerQueueError):
            self.radio.window(user, queue, {})

    def test_async_usage_reports_are_idempotent_and_do_not_drive_playback(self):
        queue = self.radio.session(self.user, self.container, 'usage-session')
        before = self.radio.window(self.user, queue, {'upcomingWindowSize': '1'})
        data = {'reportId': 'one-report', 'items': [{'id': before['items'][0]['id'], 'type': 'update', 'durationPlayedMillis': 20000}]}
        self.radio.report(self.user, queue, data)
        self.radio.report(self.user, queue, data)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_usage_reports').fetchone()[0], 1)
        data['items'][0].update(type='final', durationPlayedMillis=30000)
        self.radio.report(self.user, queue, data)
        data['items'][0].update(type='update', durationPlayedMillis=10000)
        self.radio.report(self.user, queue, data)
        row = self.a.db.execute('SELECT kind,played_ms FROM sonos_usage_reports').fetchone()
        self.assertEqual(tuple(row), ('final', 30000))
        self.assertEqual(before, self.radio.window(self.user, queue, {'upcomingWindowSize': '1'}))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        with self.assertRaises(ValueError):
            self.radio.report(self.user, queue, {'items': [{'id': before['items'][0]['id'], 'type': 'update', 'durationPlayedMillis': -1}]})

    def test_large_album_browse_only_mints_art_for_the_requested_page(self):
        for tid in range(10, 9010):
            self.library.tracks[tid] = {'id': tid, 'title': 'Track ' + str(tid),
                'artist': 'Artist', 'album': 'Album ' + str(tid), 'album_id': 'album-' + str(tid)}
        with patch.object(self.service.playback, 'media_url', wraps=self.service.playback.media_url) as sign:
            page = self.service.browse(self.user, 'albums', index=0, count=30)
        self.assertGreater(page['total'], 9000)
        self.assertEqual(page['count'], 30)
        self.assertEqual(sign.call_count, 30)
        self.assertTrue(all('_art_tid' not in row for row in page['mediaCollection']))
