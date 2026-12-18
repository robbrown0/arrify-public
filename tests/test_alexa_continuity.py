"""AudioPlayer handoffs must survive a different Alexa playback device ID."""
import json
import secrets
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

from app import alexa_skill, alexa_transport
from test_alexa import CONFIG, PASSWORD, Fixture


class AlexaContinuityTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels',
            playback_channel_tracks=lambda slug: [1, 2, 3],
            radio_pick=lambda slug, history, candidates: next(
                (tid for tid in candidates if not history or tid != history[-1]), candidates[0]))

    def states(self):
        return {row[0]: json.loads(row[1]) for row in self.a.db.execute(
            'SELECT device,state FROM alexa_playback')}

    def callback(self, kind, item, device='playback-device', request_id=None):
        event = {'context': {'System': {
            'user': {'accessToken': alexa_transport.envelope(CONFIG['origin'], self.tokens['access_token'])},
            'device': {'deviceId': device}}},
            'request': {'type': 'AudioPlayer.' + kind, 'requestId': request_id or secrets.token_hex(12),
                        'token': item['token'], 'offsetInMilliseconds': 0}}

        def perform(server, path, *, data, bearer):
            return 200, self.playback.command(bearer, data)

        reply = alexa_skill.handle(event, perform)['response']
        self.assertNotIn('outputSpeech', reply)
        self.assertNotIn('shouldEndSession', reply)
        return reply

    def enqueued(self, current, **kwargs):
        reply = self.callback('PlaybackNearlyFinished', current, **kwargs)
        directive = reply['directives'][0]
        behavior = 'ENQUEUE'
        self.assertEqual(directive['playBehavior'], behavior)
        self.assertEqual(set(directive['audioItem']['metadata']), {'title', 'subtitle', 'art', 'backgroundImage'})
        item = directive['audioItem']['stream']
        if behavior == 'ENQUEUE':
            self.assertEqual(item['expectedPreviousToken'], current['token'])
        else:
            self.assertNotIn('expectedPreviousToken', item)
        tid = int(urlsplit(item['url']).path.rsplit('/', 1)[1].split('.')[0])
        grant = parse_qs(urlsplit(item['url']).query)['grant'][0]
        self.assertEqual(self.playback.stream_identity(grant, tid, 'audio')['id'], self.uid)
        return item

    def test_channel_advances_across_distinct_voice_and_callback_devices(self):
        current = self.play('play', kind='channel', query='The Spectrum')['play']
        for _ in range(6):
            self.callback('PlaybackStarted', current)
            following = self.enqueued(current)
            self.callback('PlaybackFinished', current)
            self.callback('PlaybackStarted', following)
            current = following
        states = self.states()
        self.assertEqual(len(states), 1)
        state = states[self.playback.device_key('echo-one')]
        self.assertEqual(state['index'], 6)
        self.assertEqual(state['current']['token'], current['token'])
        self.assertTrue(state['playing'])
        self.assertLessEqual(len(state['events']), 16)
        self.assertTrue(all(event['matchedDifferentDevice'] for event in state['events']))
        self.assertNotIn(current['token'], json.dumps(state['events']))
        self.assertNotIn(self.tokens['access_token'], json.dumps(state['events']))
        self.assertNotIn('https://', json.dumps(state['events']))

    def test_playlist_callbacks_use_the_original_queue_and_keep_other_speaker_untouched(self):
        first = self.play('play', kind='artist', query='Artist One')['play']
        other = self.play('play', kind='song', query='Other song', device_id='other-speaker', token=first['token'])['play']
        other_key = self.playback.device_key('other-speaker')
        before = self.states()[other_key]
        following = self.enqueued(first, device='other-speaker')
        self.callback('PlaybackStarted', following, device='other-speaker')
        self.assertEqual(self.states()[other_key], before)
        self.assertEqual(self.states()[self.playback.device_key('echo-one')]['index'], 1)
        self.assertEqual(self.states()[other_key]['current']['token'], other['token'])

    def test_duplicate_and_missing_started_events_do_not_break_cross_device_rotation(self):
        first = self.play('play', kind='channel', query='The Spectrum')['play']
        second = self.enqueued(first, request_id='reserve-once')
        self.assertEqual(self.enqueued(first, request_id='reserve-once'), second)
        third = self.enqueued(second)
        self.callback('PlaybackStarted', second)
        self.callback('PlaybackFinished', first)
        state = self.states()[self.playback.device_key('echo-one')]
        self.assertEqual(state['index'], 1)
        self.assertTrue(state['playing'])
        self.assertEqual(state['queued']['token'], third['token'])

    def test_controls_with_the_active_item_use_its_original_queue(self):
        first = self.play('play', kind='artist', query='Artist One')['play']
        self.play('pause', token=first['token'], device_id='playback-device', offset_ms=12000)
        resumed = self.play('resume', token=first['token'], device_id='playback-device', offset_ms=12000)['play']
        self.assertEqual(resumed['offsetInMilliseconds'], 12000)
        following = self.play('next', token=resumed['token'], device_id='playback-device')['play']
        self.assertEqual(following['title'], 'Second song')
        self.assertEqual(len(self.states()), 1)

    def test_same_device_handoff_preserves_expected_previous_guard(self):
        first = self.play('play', kind='channel', query='The Spectrum')['play']
        second = self.enqueued(first, device='echo-one')
        self.callback('PlaybackStarted', second, device='echo-one')
        self.assertEqual(self.states()[self.playback.device_key('echo-one')]['index'], 1)

    def test_unknown_and_replaced_items_cannot_create_or_change_another_queue(self):
        stale = self.play('play', kind='channel', query='The Spectrum')['play']
        self.play('play', kind='song', query='Other song')
        before = self.states()
        self.assertEqual(self.callback('PlaybackNearlyFinished', stale), {})
        self.assertEqual(self.callback('PlaybackStarted', {'token': 'unknown-item'}), {})
        self.assertEqual(self.states(), before)

    def test_item_lookup_cannot_cross_linked_family_or_account(self):
        first = self.play('play', kind='channel', query='The Spectrum')['play']
        before = self.states()
        other_family = self.exchange()['access_token']
        other_web = self.a.login('bobby', PASSWORD)
        redirect = self.auth.authorize(self.other, other_web, self.params)
        _, code = alexa_transport.unpack(parse_qs(urlsplit(redirect).query)['code'][0])
        other_account = self.exchange(code)['access_token']
        for access in (other_family, other_account):
            reply = self.playback.command(access, {'action': 'nearly_finished',
                'device_id': 'playback-device', 'request_id': secrets.token_hex(12), 'token': first['token']})
            self.assertEqual(reply, {})
            self.assertEqual(self.states(), before)

