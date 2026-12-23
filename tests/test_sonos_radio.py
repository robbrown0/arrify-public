"""Native programmed radio retains its cursor across retries and many songs."""
import json
import re
from types import SimpleNamespace
from unittest.mock import patch
from app import sonos_radio
from app.sonos_service import SonosService
from app.speaker_queues import SpeakerQueueError
from test_sonos_auth import SonosFixture


class SonosRadioFixture(SonosFixture):
    def setUp(self):
        super().setUp()
        for tid, row in self.library.tracks.items():
            row['duration'] = 200 + tid
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: history[-1] % 3 + 1 if history else 1)
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        self.addCleanup(self.service.close)
        credentials = self.connect()
        self.credentials = credentials
        self.user = self.sonos.identity(credentials['authToken'], self.household)
        self.radio = self.service.radio
        self.container = self.radio.program(self.user, self.radio.channels(self.user)[0])['id']


class SonosRadioTests(SonosRadioFixture):
    def test_year_refresh_changes_only_presentation_version_not_queue_occurrences(self):
        queue = self.radio.session(self.user, self.container, 'release-year-refresh')
        before = self.radio.window(self.user, queue, {})
        ids = [row['id'] for row in before['items']]
        self.library.tracks[1]['release_year'] = 1985
        after = self.radio.window(self.user, queue, {})
        self.assertNotEqual(after['queueVersion'], before['queueVersion'])
        self.assertEqual(after['contextVersion'], before['contextVersion'])
        self.assertEqual([row['id'] for row in after['items']], ids)
        names = [row['track']['name'] for row in after['items']]
        self.assertIn('First song (1985)', names)
        self.library.tracks[1].pop('release_year')
        final = self.radio.window(self.user, queue, {})
        self.assertEqual(final['queueVersion'], before['queueVersion'])
        self.assertEqual([row['track']['name'] for row in final['items']], [row['track']['name'] for row in before['items']])

    def test_display_year_in_smapi_and_radio_preserves_the_title_and_window_limit(self):
        self.library.tracks[1]['release_year'] = 1985
        self.library.tracks[3].update(title='X' * 72, release_year=1998)
        self.assertEqual(self.service.track(self.user, 1)['title'], 'First song (1985)')
        queue = self.radio.session(self.user, self.container, 'year-display')
        items = self.radio.window(self.user, queue, {})['items']
        self.assertEqual([item['track']['name'] for item in items[:3]],
                         ['First song (1985)', 'Second song', 'X' * 68 + '… (1998)'])
        self.assertEqual(self.library.tracks[1]['title'], 'First song')

    def test_context_identifies_arrify_with_public_art_without_account_or_technical_labels(self):
        queue = self.radio.session(self.user, self.container, 'attribution')
        context = self.radio.context(self.user, queue)
        container = context['container']
        image = 'https://music.example.com/sonos-assets/service-logo-200.png?v=mark-v2'
        self.assertEqual(container, {'type': 'trackList.program', 'name': 'The Spectrum',
            'id': {'objectId': self.container}, 'imageUrl': image,
            'service': {'name': 'Arrify', 'imageUrl': image}})
        self.assertNotIn('id', container['service'])  # No guessed registration/service-type identifier.
        outward = json.dumps(container)
        info = self.sonos.user_info(self.uid)
        for value in (info['nickname'], info['userIdHashCode'], self.user['family'],
                      'sample_rate', 'bit_depth', 'audio/mpeg', 'Lossless'):
            self.assertNotIn(value, outward)
        program_logo = self.radio.program(self.user, self.radio.channels(self.user)[0])['streamMetadata']['logo']
        self.assertEqual(program_logo,
                         'https://music.example.com/sonos-assets/service-logo-400.png?v=mark-v2')
        self.assertNotIn('grant', image + program_logo)

    def test_context_metadata_revision_refreshes_existing_sessions_without_reordering_the_queue(self):
        queue = self.radio.session(self.user, self.container, 'existing-session')
        before = self.radio.window(self.user, queue, {})
        self.assertNotEqual(before['contextVersion'], 'ctx:' + queue)
        with patch('app.sonos_radio.CONTEXT_METADATA_REVISION', sonos_radio.CONTEXT_METADATA_REVISION + 1):
            version = self.radio.versions(self.user, queue)
            context = self.radio.context(self.user, queue)
            after = self.radio.window(self.user, queue, {})
        self.assertNotEqual(version['contextVersion'], before['contextVersion'])
        self.assertEqual(version['contextVersion'], context['contextVersion'])
        self.assertEqual(version['contextVersion'], after['contextVersion'])
        self.assertEqual(version['queueVersion'], before['queueVersion'])
        self.assertEqual(after['items'], before['items'])
        self.assertEqual(context['playbackPolicies'], self.radio.policies())
        self.assertEqual(self.radio.session(self.user, self.container, 'existing-session'), queue)

    def test_station_artwork_identifies_the_program_and_container_while_arrify_identifies_the_service(self):
        station_artwork = 'https://music.example.com/sonos-assets/channels/the-spectrum.png?v=' + 'a' * 16
        self.service.artwork = SimpleNamespace(url=lambda slug: station_artwork if slug == 'the-spectrum' else None)
        definition = self.radio.channels(self.user)[0]
        program = self.radio.program(self.user, definition)
        self.assertEqual(program['streamMetadata']['logo'], station_artwork)
        queue = self.radio.session(self.user, self.container, 'station-artwork')
        container = self.radio.context(self.user, queue)['container']
        self.assertEqual(container['imageUrl'], station_artwork)
        self.assertEqual(container['service'], {'name': 'Arrify',
            'imageUrl': 'https://music.example.com/sonos-assets/service-logo-200.png?v=mark-v2'})
        self.assertEqual(container['id']['objectId'], self.container)
        self.assertEqual(container['name'], program['title'])

    def test_presentation_read_preserves_station_song_metadata_and_account_identity(self):
        queue = self.radio.session(self.user, self.container, 'presentation-only')
        definition = self.radio.channels(self.user)[0]
        program = self.radio.program(self.user, definition)
        before = self.radio.window(self.user, queue, {})
        tables = ('users', 'sessions', 'native_families', 'sonos_families', 'sonos_access',
                  'sonos_links', 'server_identity')
        def snapshot():
            return {name: [tuple(row) for row in self.a.db.execute('SELECT * FROM ' + name)] for name in tables}
        accounts = snapshot()
        statements = []
        self.a.db.set_trace_callback(statements.append)
        try:
            context = self.radio.context(self.user, queue)
            self.radio.versions(self.user, queue)
        finally:
            self.a.db.set_trace_callback(None)
        self.assertEqual(snapshot(), accounts)
        writes = [row for row in statements if re.match(r'\s*(INSERT|UPDATE|DELETE|REPLACE)\b', row, re.I)]
        self.assertTrue(writes)  # Existing queue expiry renewal still occurs.
        self.assertTrue(all(re.match(r'UPDATE speaker_queues SET expires=', row) for row in writes))
        self.assertEqual(self.radio.program(self.user, definition), program)
        after = self.radio.window(self.user, queue, {})
        self.assertEqual(after, before)
        self.assertEqual(context['container']['name'], program['title'])
        for item in after['items']:
            track = item['track']
            kind, tid = self.service.unpack(track['id']['objectId'])
            self.assertEqual(kind, 'track')
            expected = self.library.tracks[int(tid)]
            self.assertEqual(track['name'], expected['title'])
            self.assertEqual(track['artist']['name'], expected['artist'])
            self.assertEqual(track['album']['name'], expected['album'])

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
