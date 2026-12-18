"""Physical-renderer protocol, source fencing, and opt-in LAN handoffs."""
import json
from urllib.parse import parse_qs, urlsplit
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_continuity import SonosContinuity
from app.alexa_sonos_control import control, metadata
from app.edgewatch import alexa_activity
from app.native_auth import NativeSessions
from test_alexa import CONFIG, Fixture


class Renderer:
    def __init__(self):
        self.uri, self.next, self.state, self.position = '', '', 'PLAYING', '0:00:05'
        self.calls = []
        self.change_before_control = False

    def get(self, address, action, deadline):
        if action == 'GetPositionInfo':
            if self.change_before_control:
                self.uri = 'https://other.example.com/radio'
                self.change_before_control = False
            return {'TrackURI': self.uri, 'RelTime': self.position, 'TrackDuration': '0:01:00'}
        return {'CurrentTransportState': self.state}

    def send(self, address, action, values, deadline):
        self.calls.append((action, values))
        if action == 'SetAVTransportURI':
            self.uri, self.next, self.position, self.state = values['CurrentURI'], '', '0:00:00', 'STOPPED'
        elif action == 'SetNextAVTransportURI':
            self.next = values['NextURI']
        elif action == 'Play':
            self.state = 'PLAYING'
        elif action == 'Pause':
            self.state = 'PAUSED_PLAYBACK'
        elif action == 'Stop':
            self.state = 'STOPPED'
        elif action == 'Seek':
            self.position = values['Target']

    def advance(self):
        if self.next:
            self.uri, self.next, self.position = self.next, '', '0:00:00'
        else:
            self.state = 'STOPPED'


class SonosContinuityTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        for tid in (4, 5):
            self.library.tracks[tid] = {'id': tid, 'title': 'Song ' + str(tid), 'artist': 'Artist One'}
        self.renderer = Renderer()
        self.observer = SonosObserver(self.playback, CONFIG['origin'],
            [{'address': '192.168.1.50', 'name': 'Bedroom'}], get=self.renderer.get, clock=lambda: self.clock)
        self.bridge = SonosContinuity(self.playback, self.observer, send=self.renderer.send,
            get=self.renderer.get, clock=lambda: self.clock, start=False)
        self.first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = self.first['url']
        self.play('started', token=self.first['token'], device_id='sonos-renderer')
        self.play('nearly_finished', token=self.first['token'], device_id='sonos-renderer')
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def state(self):
        return json.loads(self.a.db.execute('SELECT state FROM alexa_playback WHERE device=?',
            (self.playback.device_key('echo-one'),)).fetchone()[0])

    def activate(self):
        self.play('finished', token=self.first['token'], device_id='sonos-renderer')
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 2
        self.bridge.tick()
        self.bridge.tick()

    def command(self, action, **values):
        return self.bridge.command(self.tokens['access_token'], {'action': action, 'device_id': 'echo-one',
            'request_id': 'user-' + str(len(self.renderer.calls)), 'token': self.first['token'], **values})

    def test_four_tracks_advance_and_final_track_stops_without_restarting(self):
        self.activate()
        self.assertEqual(self.state()['index'], 1)
        self.assertTrue(self.renderer.next)
        for index in (2, 3):
            self.renderer.advance()
            self.bridge.tick()
            self.assertEqual(self.state()['index'], index)
            self.assertTrue(self.state()['playing'])
        self.assertEqual(self.renderer.next, '')
        self.renderer.advance()
        self.bridge.tick()
        self.assertFalse(self.state()['playing'])
        count = len(self.renderer.calls)
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), count)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 4)

    def test_pause_or_stopped_event_does_not_start_fallback(self):
        self.play('finished', token=self.first['token'])
        self.play('pause', token=self.first['token'])
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 2
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])
        self.assertNotIn('finished_at', self.state())

    def test_buffering_and_missing_finish_event_cannot_start_playback(self):
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 2
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_non_native_route_keeps_the_standard_audioplayer_reply(self):
        result = self.bridge.execute(self.tokens['access_token'], {'action': 'next',
            'device_id': 'echo-one', 'request_id': 'ordinary-echo-next', 'token': self.first['token']})
        self.assertEqual(result['behavior'], 'REPLACE_ALL')
        self.assertEqual(result['play']['title'], 'Second song')
        self.assertEqual(self.renderer.calls, [])

    def test_upcoming_link_is_refreshed_during_long_audio(self):
        self.activate()
        previous = self.renderer.next
        self.clock += 1801
        self.bridge.tick()
        self.assertNotEqual(self.renderer.next, previous)
        self.assertEqual(urlsplit(self.renderer.next).path, urlsplit(previous).path)
        grant = parse_qs(urlsplit(self.renderer.next).query)['grant'][0]
        tid = self.state()['queued']['id']
        self.assertEqual(self.playback.stream_identity(grant, tid, 'audio')['id'], self.uid)

    def test_old_finish_event_cannot_restart_a_speaker(self):
        self.play('finished', token=self.first['token'])
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 13
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_standard_enqueue_success_prevents_local_takeover(self):
        queued = self.state()['queued']
        self.renderer.uri = self.playback.item({'id': self.uid, 'family': self.auth.identity(
            self.tokens['access_token'])['family']}, self.playback.device_key('echo-one'), queued)['url']
        self.play('finished', token=self.first['token'])
        self.play('started', token=queued['token'], device_id='sonos-renderer')
        self.clock += 2
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_changed_or_revoked_source_cannot_be_controlled(self):
        self.activate()
        self.renderer.uri = 'https://other.example.com/music.mp3'
        before = len(self.renderer.calls)
        self.assertIsNone(self.command('pause'))
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), before)
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_source_changed_between_observation_and_control_is_fenced(self):
        self.play('finished', token=self.first['token'])
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 2
        row = self.bridge.observe('192.168.1.50')
        self.renderer.change_before_control = True
        self.bridge.poll(row)
        self.assertEqual(self.renderer.calls, [])

    def test_revocation_blocks_buffered_playback_from_controlling_the_room(self):
        self.activate()
        family = self.auth.identity(self.tokens['access_token'])['family']
        NativeSessions(self.a).revoke(self.uid, family)
        before = len(self.renderer.calls)
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), before)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_routes').fetchone()[0], 0)

    def test_voice_next_pause_resume_use_actual_current_item_and_offset(self):
        self.activate()
        self.assertNotIn('play', self.command('next'))
        self.bridge.tick()
        self.assertEqual(self.state()['index'], 2)
        self.renderer.position = '0:00:17'
        self.command('pause')
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.bridge.tick()
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.command('resume')
        self.assertEqual(self.renderer.position, '0:00:17')
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.bridge.tick()
        self.assertTrue(self.renderer.next)

    def test_new_selection_keeps_renderer_alias_and_replaces_queued_audio(self):
        self.activate()
        self.command('play', kind='artist', query='Artist One')
        self.bridge.tick()
        self.assertEqual(self.state()['index'], 0)
        result = self.bridge.command(self.tokens['access_token'], {'action': 'next',
            'device_id': 'sonos-renderer', 'token': self.first['token'], 'request_id': 'renderer-next'})
        self.assertIsNotNone(result)
        self.bridge.tick()
        self.assertEqual(self.state()['index'], 1)

    def test_other_account_family_and_unconfigured_speaker_are_untouched(self):
        self.activate()
        before = len(self.renderer.calls)
        access = self.exchange()['access_token']
        self.assertIsNone(self.bridge.command(access, {'action': 'pause', 'device_id': 'echo-one'}))
        self.assertIsNone(self.bridge.command(self.tokens['access_token'],
            {'action': 'pause', 'device_id': 'other-speaker'}))
        self.assertEqual(len(self.renderer.calls), before)

    def test_ambiguous_group_does_not_select_multiple_rooms(self):
        self.bridge.addresses['192.168.1.51'] = {'address': '192.168.1.51', 'name': 'Other'}
        self.play('finished', token=self.first['token'])
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 2
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])

    def test_metadata_round_trips_literal_titles_and_only_known_controls_allowed(self):
        from xml.etree import ElementTree
        item = dict(self.first, title='Song <one> & two')
        root = ElementTree.fromstring(metadata(item))
        self.assertIn('Song <one> & two', ''.join(root.itertext()))
        with self.assertRaises(ValueError):
            control('192.168.1.50', 'SetVolume', {}, 0)

    def test_activity_distinguishes_commands_from_observed_playback_and_is_private(self):
        from types import SimpleNamespace
        self.s.alexa = SimpleNamespace(playback=self.playback)
        self.activate()
        self.command('pause')
        result = alexa_activity(self.s, self.clock)
        self.assertEqual(len(result), 1)
        self.assertEqual(result[0]['last_control'], 'pause')
        self.assertEqual(result[0]['control_count'], 2)
        self.assertEqual(result[0]['selection_kind'], 'artist')
        self.assertNotIn('playing', result[0])
        exported = json.dumps(result)
        for private in (self.tokens['access_token'], self.first['url'], self.first['token'],
                        self.playback.device_key('echo-one')):
            self.assertNotIn(private, exported)
        family = self.auth.identity(self.tokens['access_token'])['family']
        NativeSessions(self.a).revoke(self.uid, family)
        self.assertEqual(alexa_activity(self.s, self.clock), [])
