"""Physical-renderer protocol, source fencing, and opt-in LAN handoffs."""
import http.client
import json
import threading
import time
from types import SimpleNamespace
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

    def test_duration_from_library_details_is_included_in_current_and_upcoming_native_metadata(self):
        self.library.technical = lambda tid: {'duration': 61.6}
        self.addCleanup(self.bridge.close)
        self.activate()
        from xml.etree import ElementTree
        durations = []
        for action, values in self.renderer.calls:
            if action in ('SetAVTransportURI', 'SetNextAVTransportURI'):
                raw = values.get('CurrentURIMetaData') or values.get('NextURIMetaData')
                if raw:
                    durations.append(ElementTree.fromstring(raw).find('{*}item/{*}res').get('duration'))
        self.assertGreaterEqual(len(durations), 2)
        self.assertEqual(set(durations), {'0:01:02'})

    def test_slow_duration_read_is_bounded_and_refreshes_next_metadata_without_advancing(self):
        release = threading.Event()
        calls = []
        def technical(tid):
            calls.append(tid)
            release.wait(3)
            return {'duration': 120}
        self.library.technical = technical
        self.addCleanup(self.bridge.close)
        self.addCleanup(release.set)
        started = time.monotonic()
        self.activate()
        self.assertLess(time.monotonic() - started, 1.5)
        before = self.state()['current']['token']
        history = self.a.db.execute('SELECT count(*) FROM history').fetchone()[0]
        count = sum(action == 'SetNextAVTransportURI' for action, _ in self.renderer.calls)
        release.set()
        self.bridge.tick()
        rewritten = [(action, values) for action, values in self.renderer.calls if action == 'SetNextAVTransportURI']
        self.assertEqual(len(rewritten), count + 1)
        from xml.etree import ElementTree
        resource = ElementTree.fromstring(rewritten[-1][1]['NextURIMetaData']).find('{*}item/{*}res')
        self.assertEqual(resource.get('duration'), '0:02:00')
        self.bridge.tick()
        self.assertEqual(sum(action == 'SetNextAVTransportURI' for action, _ in self.renderer.calls), len(rewritten))
        self.assertEqual(self.state()['current']['token'], before)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], history)
        self.assertEqual(len(calls), 2)

    def test_source_change_during_duration_read_prevents_metadata_controls(self):
        def technical(tid):
            self.renderer.uri = 'https://other.example.com/radio'
            return {'duration': 120}
        self.library.technical = technical
        self.addCleanup(self.bridge.close)
        self.activate()
        self.assertEqual(self.renderer.calls, [])
        self.assertEqual(self.renderer.uri, 'https://other.example.com/radio')

    def test_revocation_during_duration_read_prevents_metadata_controls(self):
        def technical(tid):
            self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
            return {'duration': 120}
        self.library.technical = technical
        self.addCleanup(self.bridge.close)
        with self.assertRaises(PermissionError):
            self.bridge.metadata_item(self.first)
        self.assertEqual(self.renderer.calls, [])

    def test_unavailable_or_invalid_duration_does_not_guess_or_break_playback(self):
        self.library.technical = lambda tid: {'duration': float('nan')}
        self.addCleanup(self.bridge.close)
        self.activate()
        self.assertEqual(self.renderer.state, 'PLAYING')
        from xml.etree import ElementTree
        for action, values in self.renderer.calls:
            if action == 'SetAVTransportURI':
                resource = ElementTree.fromstring(values['CurrentURIMetaData']).find('{*}item/{*}res')
                self.assertIsNone(resource.get('duration'))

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

    def lose_reply(self, action, *, applied=True):
        send = self.renderer.send
        failed = False

        def unconfirmed(address, actual, values, deadline):
            nonlocal failed
            if not failed and actual == action:
                failed = True
                if applied:
                    send(address, actual, values, deadline)
                raise http.client.RemoteDisconnected()
            send(address, actual, values, deadline)

        self.bridge.send = unconfirmed

    def test_lost_play_reply_reconciles_actual_start_and_continues_after_restart(self):
        self.lose_reply('Play')
        self.activate()
        self.assertEqual(self.state()['index'], 1)
        self.assertTrue(self.renderer.next)
        self.bridge.close()
        self.bridge = SonosContinuity(self.playback, self.observer, send=self.renderer.send,
            get=self.renderer.get, clock=lambda: self.clock, start=False)
        for index in (2, 3):
            self.renderer.advance()
            self.bridge.tick()
            self.assertEqual(self.state()['index'], index)
        self.renderer.advance()
        self.bridge.tick()
        self.assertFalse(self.state()['playing'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 4)

    def test_lost_handoff_reply_does_not_claim_an_unobserved_start_or_retry_play(self):
        for action, applied in (('SetAVTransportURI', False), ('SetAVTransportURI', True), ('Play', False)):
            with self.subTest(action=action, applied=applied):
                self.renderer.calls.clear()
                self.renderer.uri = self.first['url']
                self.bridge.mark(self.bridge.observe('192.168.1.50')['claims'], False)
                self.lose_reply(action, applied=applied)
                self.activate()
                count = len(self.renderer.calls)
                for _ in range(3):
                    self.bridge.tick()
                self.assertEqual(len(self.renderer.calls), count)
                self.assertEqual(self.state()['index'], 0)
                self.assertFalse(self.state()['playing'])
                self.assertNotEqual(self.renderer.state, 'PLAYING')

    def test_lost_native_command_reply_does_not_reissue_an_audioplayer_directive(self):
        self.activate()
        self.lose_reply('Play')
        reply = self.command('next')
        self.assertNotIn('play', reply)
        self.bridge.tick()
        self.assertEqual(self.state()['index'], 2)
        self.assertTrue(self.state()['playing'])
        self.assertTrue(self.renderer.next)

    def test_pause_with_lost_reply_stays_paused(self):
        self.activate()
        self.lose_reply('Pause')
        self.assertNotIn('stop', self.command('pause'))
        self.bridge.tick()
        self.bridge.tick()
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertFalse(self.state()['playing'])

    def test_applied_play_with_lost_reply_is_confirmed_without_duplicate_play(self):
        self.activate()
        self.renderer.calls.clear()
        self.lose_reply('Play')
        reply = self.command('play', kind='song', query='First song')
        self.assertEqual(reply['message'], 'Playing First song.')
        self.assertNotIn('control_unconfirmed', reply)
        self.assertNotIn('play', reply)
        self.assertEqual([action for action, _ in self.renderer.calls].count('Play'), 1)
        self.bridge.tick()
        self.assertTrue(self.state()['playing'])

    def test_play_without_a_reply_stays_pending_and_is_not_retried(self):
        self.activate()
        self.lose_reply('Play', applied=False)
        reply = self.command('play', kind='song', query='First song')
        self.assertTrue(reply['control_pending'])
        self.assertEqual(reply['message'], 'Playback requested.')
        self.assertFalse(self.state()['playing'])
        self.assertEqual(self.observer.snapshot(), [])
        count = len(self.renderer.calls)
        self.bridge.tick()
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), count)
        self.assertEqual(self.renderer.state, 'STOPPED')

    def test_delayed_play_is_pending_until_an_authenticated_playing_observation(self):
        self.activate()
        send = self.renderer.send
        self.renderer.calls.clear()
        def delayed(address, action, values, deadline):
            send(address, action, values, deadline)
            if action == 'Play':
                self.renderer.state = 'TRANSITIONING'
                raise http.client.RemoteDisconnected()
        self.bridge.send = delayed
        history = self.a.db.execute('SELECT count(*) FROM history').fetchone()[0]
        reply = self.command('play', kind='song', query='First song')
        self.assertEqual(reply, {'message': 'Playback requested.', 'control_pending': True})
        self.assertFalse(self.state()['playing'])
        self.assertEqual(self.observer.snapshot(), [])
        self.bridge.tick()
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], history)
        self.renderer.state = 'PLAYING'
        self.bridge.tick()
        self.assertTrue(self.state()['playing'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], history + 1)
        self.assertEqual([a for a, _ in self.renderer.calls].count('Play'), 1)

    def test_unavailable_preflight_keeps_the_route_without_sending_controls_or_falling_back(self):
        self.activate()
        before = self.state()
        count = len(self.renderer.calls)
        def unavailable(*args):
            raise TimeoutError()
        self.observer.get = unavailable
        reply = self.bridge.execute(self.tokens['access_token'], {'device_id':'echo-one',
            'request_id':'busy-request', 'action':'play', 'kind':'song', 'query':'First song'})
        self.assertTrue(reply['control_unconfirmed'])
        self.assertIn('speaker is busy', reply['message'])
        self.assertNotIn('play', reply)
        self.assertEqual(self.state(), before)
        self.assertEqual(len(self.renderer.calls), count)

    def test_rejected_play_and_an_observed_changed_source_cannot_be_acknowledged_as_pending(self):
        self.activate()
        send = self.renderer.send
        def rejected(address, action, values, deadline):
            if action == 'Play':
                raise ConnectionRefusedError()
            send(address, action, values, deadline)
        self.bridge.send = rejected
        self.assertTrue(self.command('play', kind='song', query='First song')['control_unconfirmed'])
        def changed(address, action, values, deadline):
            send(address, action, values, deadline)
            if action == 'Play':
                self.renderer.uri = 'https://other.example.com/radio'
                raise http.client.RemoteDisconnected()
        self.bridge.send = changed
        self.assertTrue(self.command('play', kind='song', query='First song')['control_unconfirmed'])
        count = len(self.renderer.calls)
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), count)

    def test_revocation_during_confirmation_does_not_acknowledge_a_pending_play(self):
        self.activate()
        row = self.bridge.observe('192.168.1.50')
        def revoked(*args):
            NativeSessions(self.a).revoke(self.uid, row['claims']['f'])
            raise TimeoutError()
        self.observer.get = revoked
        self.assertIs(self.bridge.confirmed(row,
            {'play':{'token':row['claims']['item']}, 'behavior':'REPLACE_ALL'}, 'resume'), False)

    def test_lost_pause_reply_is_confirmed_only_when_actually_paused(self):
        self.activate()
        self.lose_reply('Pause')
        self.assertNotIn('control_unconfirmed', self.command('pause'))
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.command('resume')
        self.lose_reply('Pause', applied=False)
        self.assertTrue(self.command('pause')['control_unconfirmed'])
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_confirmation_cannot_accept_another_source_or_revoked_item(self):
        self.activate()
        row = self.bridge.observe('192.168.1.50')
        reply = {'play': {'token': row['claims']['item']}, 'behavior': 'REPLACE_ALL'}
        self.renderer.position = '0:00:00'
        self.assertTrue(self.bridge.confirmed(row, reply, 'resume'))
        self.renderer.uri = 'https://other.example.com/radio'
        self.assertFalse(self.bridge.confirmed(row, reply, 'resume'))
        self.renderer.uri = self.playback.item(
            {'id': self.uid, 'family': row['claims']['f']}, row['claims']['d'], self.state()['current'])['url']
        NativeSessions(self.a).revoke(self.uid, row['claims']['f'])
        self.assertFalse(self.bridge.confirmed(row, reply, 'resume'))

    def test_confirmation_queries_share_a_short_deadline_and_fail_closed(self):
        self.activate()
        row = self.bridge.observe('192.168.1.50')
        reply = {'play': {'token': row['claims']['item']}, 'behavior': 'REPLACE_ALL'}
        deadlines = []
        get = self.observer.get
        def record(address, action, deadline):
            deadlines.append(deadline)
            return get(address, action, deadline)
        self.observer.get = record
        self.observer.monotonic = self.bridge.monotonic = lambda: 100
        self.renderer.position = '0:00:00'
        self.assertTrue(self.bridge.confirmed(row, reply, 'resume'))
        self.assertEqual(deadlines, [100.75, 100.75])
        def unavailable(*args):
            raise TimeoutError()
        self.observer.get = unavailable
        self.assertFalse(self.bridge.confirmed(row, reply, 'resume'))

    def test_channel_keeps_rotating_after_lost_first_handoff_reply(self):
        self.library.music = SimpleNamespace(
            playlist_definitions=[{'slug': 'the-spectrum', 'name': 'The Spectrum', 'section': 'channels'}],
            collection_section=lambda slug: 'channels', playback_channel_tracks=lambda slug: [1, 2, 4, 5],
            radio_pick=lambda slug, history, candidates: next(
                tid for tid in candidates if not history or tid != history[-1]))
        self.first = self.play('play', kind='channel', query='The Spectrum')['play']
        self.renderer.uri = self.first['url']
        self.play('started', token=self.first['token'], device_id='sonos-renderer')
        self.play('nearly_finished', token=self.first['token'], device_id='sonos-renderer')
        self.lose_reply('Play')
        self.activate()
        for index in range(2, 12):
            self.renderer.advance()
            self.bridge.tick()
            self.assertEqual(self.state()['index'], index)
            self.assertTrue(self.state()['queued'])
            self.assertTrue(self.renderer.next)
        self.assertEqual(self.state()['control_count'], 2)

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
        self.observer.configured += ({'address': '192.168.1.51', 'name': 'Other'},)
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
