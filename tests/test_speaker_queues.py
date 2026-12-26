"""Native queue occurrence identity, bounded prefetch, media scopes and revocation."""
from urllib.parse import parse_qs, urlsplit
from types import SimpleNamespace
import secrets
from app.speaker_queues import SpeakerQueues, SpeakerQueueError
from app.native_auth import NativeSessions
from test_alexa import Fixture


class SpeakerQueueTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.user = self.auth.identity(self.tokens['access_token'])
        self.queues = SpeakerQueues(self.s, self.auth, 'alexa-music', now=lambda: self.clock,
            channel_track=lambda slug, history: (history[-1] % 3 + 1) if history else 1)

    def create(self, ids=None, **options):
        return self.queues.create(self.user, ids or [1, 2, 1, 3], label='Test playlist',
            request=options.pop('request', secrets.token_hex(16)), content_id='content-1', **options)

    def grant(self, queue, occurrence, role='audio'):
        url = self.queues.media_url(self.user, queue, occurrence, role)
        return parse_qs(urlsplit(url).query)['grant'][0]

    def test_sonos_display_year_does_not_change_alexa_speech_or_the_catalog(self):
        self.library.tracks[1]['release_year'] = 1985
        speakers = SpeakerQueues(self.s, self.auth, 'alexa-sonos', now=lambda: self.clock)
        self.assertEqual(speakers.metadata(1)['title'], 'First song (1985)')
        self.assertEqual(speakers.metadata(2)['title'], 'Second song')
        self.assertEqual(self.queues.metadata(1)['title'], 'First song')
        self.assertEqual(self.library.tracks[1]['title'], 'First song')

    def test_repeated_prefetch_is_stable_without_marking_anything_playing(self):
        queue = self.create()
        first = self.queues.window(self.user, queue)['items'][0]
        first_next = self.queues.adjacent(self.user, queue, first['occurrence'], 1)
        for _ in range(4):
            self.assertEqual(self.queues.adjacent(self.user, queue, first['occurrence'], 1), first_next)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_playback').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM player').fetchone()[0], 0)

    def test_finite_queue_has_distinct_duplicate_occurrences_previous_and_a_final_end(self):
        queue = self.create()
        snapshot = self.queues.window(self.user, queue, upcoming=10)
        self.assertEqual([row['track'] for row in snapshot['items']], [1, 2, 1, 3])
        self.assertEqual(len({row['occurrence'] for row in snapshot['items']}), 4)
        self.assertTrue(snapshot['end'])
        self.assertTrue(snapshot['beginning'])
        first, second, duplicate, last = snapshot['items']
        self.assertIsNone(self.queues.adjacent(self.user, queue, first['occurrence'], -1))
        self.assertEqual(self.queues.adjacent(self.user, queue, duplicate['occurrence'], -1), second)
        self.assertIsNone(self.queues.adjacent(self.user, queue, last['occurrence'], 1))

    def test_retried_selection_keeps_queue_but_substituted_selection_fails(self):
        queue = self.create(request='same-message')
        self.assertEqual(self.create(request='same-message'), queue)
        with self.assertRaises(SpeakerQueueError):
            self.create([3], request='same-message')

    def test_family_and_protocol_boundaries_do_not_depend_on_speaker_names(self):
        queue = self.create()
        first = self.queues.window(self.user, queue)['items'][0]
        other_tokens = self.exchange()
        other_family = self.auth.identity(other_tokens['access_token'])
        with self.assertRaises(SpeakerQueueError):
            self.queues.window(other_family, queue)
        sonos = SpeakerQueues(self.s, self.auth, 'sonos', now=lambda: self.clock)
        with self.assertRaises(SpeakerQueueError):
            sonos.window(self.user, queue)
        with self.assertRaises(PermissionError):
            sonos.stream_identity(self.grant(queue, first['occurrence']), 1, 'audio')

    def test_media_grants_are_bound_to_item_role_track_and_live_family(self):
        queue = self.create()
        first = self.queues.window(self.user, queue)['items'][0]
        token = self.grant(queue, first['occurrence'])
        self.assertEqual(self.queues.stream_identity(token, 1, 'audio')['id'], self.uid)
        for tid, role in ((2, 'audio'), (1, 'artwork')):
            with self.assertRaises(PermissionError):
                self.queues.stream_identity(token, tid, role)
        with self.assertRaises(PermissionError):
            self.queues.stream_identity(token[:-1] + ('a' if token[-1] != 'a' else 'b'), 1, 'audio')
        NativeSessions(self.a).revoke(self.uid, self.user['family'])
        with self.assertRaises(PermissionError):
            self.queues.stream_identity(token, 1, 'audio', check_expiry=False)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)

    def test_expired_link_cannot_start_a_new_stream_or_cut_an_existing_one_short(self):
        queue = self.create()
        first = self.queues.window(self.user, queue)['items'][0]
        token = self.grant(queue, first['occurrence'])
        self.clock += 3601
        with self.assertRaises(PermissionError):
            self.queues.stream_identity(token, 1, 'audio')
        self.queues.stream_identity(token, 1, 'audio', check_expiry=False)
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError):
            self.queues.stream_identity(token, 1, 'audio', check_expiry=False)

    def test_source_takeover_closes_only_that_session_and_revokes_its_cached_links(self):
        first_queue, second_queue = self.create(), self.create()
        first = self.queues.window(self.user, first_queue)['items'][0]
        grant = self.grant(first_queue, first['occurrence'])
        self.queues.close(self.user, first_queue)
        with self.assertRaises(SpeakerQueueError):
            self.queues.window(self.user, first_queue)
        with self.assertRaises(PermissionError):
            self.queues.stream_identity(grant, 1, 'audio', check_expiry=False)
        self.queues.window(self.user, second_queue)

    def test_channel_prefetch_continues_beyond_two_tracks_with_bounded_history(self):
        queue = self.create([1], channel='the-spectrum')
        current = self.queues.window(self.user, queue, upcoming=0)['items'][0]
        original = current
        for ordinal in range(200):
            next_item = self.queues.adjacent(self.user, queue, current['occurrence'], 1)
            self.assertEqual(next_item, self.queues.adjacent(self.user, queue, current['occurrence'], 1))
            self.assertEqual(next_item['ordinal'], ordinal + 1)
            current = next_item
        self.assertLessEqual(self.a.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 131)
        with self.assertRaises(SpeakerQueueError):
            self.queues.window(self.user, queue, original['occurrence'])
        self.assertFalse(self.queues.window(self.user, queue, current['occurrence'])['end'])

    def test_expired_queue_is_not_resurrected_by_a_cached_item(self):
        queue = self.create()
        first = self.queues.window(self.user, queue)['items'][0]
        self.clock += 86401
        with self.assertRaises(SpeakerQueueError):
            self.queues.window(self.user, queue, first['occurrence'])
