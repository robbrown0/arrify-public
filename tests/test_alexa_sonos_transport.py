"""Delayed receiver completion must never spend a transport request twice."""
import json
from unittest.mock import patch

from app.alexa_sonos_owned import OwnedSonosQueues, TRANSPORT_SECONDS, digest
from app.alexa_sonos_queue_client import QueueWriteUncertain
from app.alexa_auth import OAuthError
from test_alexa import Fixture
import test_alexa_sonos_owned as owned


class TransportIntentTests(Fixture):
    activate = owned.OwnedQueueTests.activate
    command = owned.OwnedQueueTests.command
    uri_claims = owned.OwnedQueueTests.uri_claims

    def setUp(self):
        owned.OwnedQueueTests.setUp(self)
        self.behavior, self.transmissions, self.delay_preparation = None, [], False
        self.bridge.send = self.delayed

    def delayed(self, address, action, values, deadline, *, queue=False):
        rows = self.bridge.load_routes()
        intent = rows[0].get('transport_intent') if rows else None
        if action == 'Play' and self.behavior and intent and (not intent.get('preparing') or self.delay_preparation):
            self.assertTrue(intent['sent'])
            row = self.a.db.execute('SELECT result FROM alexa_sonos_transport_requests WHERE request=?',
                                    (intent['request'],)).fetchone()
            self.assertTrue(json.loads(row[0])['control_pending'])
            self.transmissions.append(intent['request'])
            if self.behavior == 'unapplied':
                self.renderer.calls.append((action, dict(values)))
                raise QueueWriteUncertain(action)
            result = self.renderer.call(address, action, values, deadline, queue=queue)
            self.renderer.state = 'TRANSITIONING'
            if self.behavior == 'lost':
                raise QueueWriteUncertain(action)
            return result
        return self.renderer.call(address, action, values, deadline, queue=queue)

    def prepare_resume(self, behavior='delayed', request='same-resume'):
        route = self.activate(); self.command('pause')
        self.behavior = behavior
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': request}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        return route, data

    def restart(self):
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.delayed,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)

    def advancing_clock(self):
        self.clock += 0.001
        return self.clock

    def test_advancing_clock_pause_resume_stop_use_one_timestamp_and_strict_bounded_span(self):
        for action, desired in (('pause', 'PAUSED_PLAYBACK'), ('resume', 'PLAYING'), ('stop', 'STOPPED')):
            with self.subTest(action=action):
                if action != 'pause': self.doCleanups(); self.setUp()
                self.activate()
                if action == 'resume': self.command('pause')
                self.bridge.clock = self.advancing_clock
                markers = []; save = self.bridge.save
                def capture(route):
                    intent = route.get('transport_intent')
                    if intent and intent['action'] == action: markers.append(dict(intent))
                    save(route)
                with patch.object(self.bridge, 'save', capture):
                    result = self.command(action)
                self.assertEqual(result, {'message': 'Okay.'})
                self.assertEqual(self.renderer.state, desired)
                self.assertTrue(markers)
                for marker in markers:
                    self.assertEqual(marker['until'], marker['created'] + TRANSPORT_SECONDS)
                    self.assertLessEqual(marker['until'] - marker['created'], TRANSPORT_SECONDS)

    def test_advancing_clock_preparation_keeps_original_clamp_and_readonly_retry_deadline(self):
        self.activate(); self.behavior = 'delayed'; self.delay_preparation = True
        self.bridge.clock = self.advancing_clock
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'advancing-preparation-play'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        route = self.bridge.load_routes()[0]; marker = dict(route['transport_intent'])
        self.assertEqual(marker['until'], min(marker['created'] + TRANSPORT_SECONDS,
                                             route['preparation']['authorized_until']))
        self.assertLessEqual(marker['until'] - marker['created'], TRANSPORT_SECONDS)
        before = list(self.renderer.calls)
        self.bridge.tick(); self.bridge.execute(self.tokens['access_token'], data)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent']['until'], marker['until'])
        self.assertEqual(self.renderer.calls, before)
        self.renderer.state = 'PLAYING'; self.bridge.tick()
        self.assertTrue(self.bridge.load_routes()[0]['setup_complete'])
        self.assertEqual(self.renderer.calls, before)

    def test_advancing_clock_pending_retry_does_not_extend_and_exact_deadline_remains_expired(self):
        self.activate(); self.command('pause'); self.behavior = 'delayed'
        self.bridge.clock = self.advancing_clock
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'advancing-resume-boundary'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        until = self.bridge.load_routes()[0]['transport_intent']['until']; before = list(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent']['until'], until)
        self.bridge.clock = lambda: self.clock
        self.clock = until - 0.01
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.clock = until; self.renderer.state = 'PLAYING'
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)

    def test_delayed_transition_same_id_settles_only_after_exact_playing_without_repeat(self):
        _, data = self.prepare_resume()
        intent = dict(self.bridge.load_routes()[0]['transport_intent'])
        before = list(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent']['until'], intent['until'])
        self.renderer.state = 'PLAYING'
        self.bridge.tick()
        self.assertNotIn('transport_intent', self.bridge.load_routes()[0])
        self.assertEqual(self.bridge.execute(self.tokens['access_token'], data), {'message': 'Okay.'})
        self.assertEqual(len(self.transmissions), 1)
        self.assertEqual(self.renderer.calls, before)

    def test_lost_play_reply_is_settled_readonly_after_restart(self):
        _, data = self.prepare_resume('lost')
        until = self.bridge.load_routes()[0]['transport_intent']['until']
        self.restart(); before = list(self.renderer.calls)
        self.bridge.tick(); self.bridge.execute(self.tokens['access_token'], data)
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent']['until'], until)
        self.renderer.state = 'PLAYING'; self.bridge.tick()
        self.assertNotIn('control_pending', self.bridge.execute(self.tokens['access_token'], data))
        self.assertEqual(self.renderer.calls, before); self.assertEqual(len(self.transmissions), 1)

    def test_unapplied_play_and_expired_transition_never_retry_or_extend_deadline(self):
        _, data = self.prepare_resume('unapplied')
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        before = list(self.renderer.calls)
        self.clock += TRANSPORT_SECONDS + 1; self.restart(); self.bridge.tick()
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertNotIn('transport_intent', self.bridge.load_routes()[0])
        self.assertEqual(self.renderer.calls, before); self.assertEqual(len(self.transmissions), 1)

    def test_public_media_claims_do_not_settle_or_extend_command(self):
        _, data = self.prepare_resume()
        route = self.bridge.load_routes()[0]; intent = dict(route['transport_intent'])
        uri = self.renderer.queues[route['native']]['items'][0][0]
        self.renderer.state = 'PLAYING'
        self.uri_claims(uri); self.uri_claims(uri)
        self.assertEqual(self.bridge.load_routes()[0]['transport_intent'], intent)
        self.assertTrue(json.loads(self.a.db.execute('SELECT result FROM alexa_sonos_transport_requests WHERE request=?',
            (digest(data['request_id']),)).fetchone()[0])['control_pending'])

    def test_fresh_pause_cancels_old_before_a_new_receiver_guard_can_timeout(self):
        _, data = self.prepare_resume()
        before = list(self.renderer.calls)
        def unavailable(action, values):
            if action == 'GetPositionInfo': raise TimeoutError('Unavailable guard.')
        self.renderer.before = unavailable
        self.assertTrue(self.command('pause')['control_unconfirmed'])
        self.assertNotIn('transport_intent', self.bridge.load_routes()[0])
        result = self.a.db.execute('SELECT result FROM alexa_sonos_transport_requests WHERE request=?',
            (digest(data['request_id']),)).fetchone()[0]
        self.assertTrue(json.loads(result)['control_unconfirmed'])
        self.renderer.before = None; self.renderer.state = 'PLAYING'; self.bridge.tick()
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)

    def test_fresh_pause_or_stop_cancels_old_and_duplicate_cannot_resume(self):
        for action in ('pause', 'stop'):
            with self.subTest(action=action):
                if action == 'stop': self.doCleanups(); self.setUp()
                _, data = self.prepare_resume()
                self.assertNotIn('control_unconfirmed', self.command(action))
                state = self.renderer.state; before = list(self.renderer.calls)
                self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
                self.bridge.tick()
                self.assertEqual(self.renderer.calls, before); self.assertEqual(self.renderer.state, state)
                self.assertNotIn('transport_intent', self.bridge.load_routes()[0])

    def test_canceled_request_tombstone_survives_new_paused_generation_and_restart(self):
        old, data = self.prepare_resume()
        self.assertNotIn('control_unconfirmed', self.command('play', kind='song', query='Other song'))
        self.command('pause'); current = self.bridge.load_routes()[0]
        self.assertNotEqual(current['epoch'], old['epoch'])
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        # Route cache eviction does not erase the durable cross-generation fence.
        current['requests'] = {}; self.bridge.save(current); self.restart()
        before = list(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before); self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertEqual(len(self.transmissions), 1)

    def test_already_playing_resume_id_cannot_start_a_new_paused_generation_after_cache_eviction(self):
        self.activate()
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'no-op-resume'}
        self.assertEqual(self.bridge.execute(self.tokens['access_token'], data), {'message': 'Okay.'})
        self.command('play', kind='song', query='Other song'); self.command('pause')
        route = self.bridge.load_routes()[0]; route['requests'] = {}; self.bridge.save(route)
        self.restart(); before = list(self.renderer.calls)
        self.assertEqual(self.bridge.execute(self.tokens['access_token'], data), {'message': 'Okay.'})
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK'); self.assertEqual(self.renderer.calls, before)

    def test_known_request_is_denied_when_renderer_alias_and_route_associations_disappear(self):
        _, data = self.prepare_resume()
        route = self.bridge.load_routes()[0]
        route['aliases'] = [route['device']]; self.bridge.save(route)
        self.a.db.execute('DELETE FROM alexa_playback WHERE family=?', (route['family'],))
        before = list(self.renderer.calls)
        via_alias = dict(data, device_id='renderer-one')
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], via_alias)['control_unconfirmed'])
        self.a.db.execute('DELETE FROM alexa_sonos_owned_routes WHERE family=?', (route['family'],))
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], via_alias)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)

    def test_pre_table_cached_transport_id_is_imported_before_generation_replacement(self):
        self.activate()
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'pre-table-cached-id'}
        self.command('resume', request_id=data['request_id'])
        self.a.db.execute('DELETE FROM alexa_sonos_transport_requests WHERE request=?', (digest(data['request_id']),))
        self.command('play', kind='song', query='Other song'); self.command('pause')
        route = self.bridge.load_routes()[0]; route['requests'] = {}; self.bridge.save(route); self.restart()
        before = list(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before); self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')

    def test_pre_table_cached_directive_is_imported_as_denial_before_basic_fallback(self):
        route = self.activate()
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'pre-table-directive-id'}
        route['requests'][digest(data['request_id'])] = {'play': {'url': 'https://offline.example/old',
            'token': 'old-private-token'}, 'behavior': 'REPLACE_ALL'}
        self.bridge.save(route); self.renderer.source = 'https://other.example/source'
        self.assertIn('play', self.command('play', kind='song', query='Other song'))
        self.assertEqual(self.bridge.load_routes(), [])
        before = list(self.renderer.calls)
        reply = self.bridge.execute(self.tokens['access_token'], data)
        self.assertTrue(reply['control_unconfirmed']); self.assertNotIn('play', reply)
        row = self.a.db.execute('SELECT result FROM alexa_sonos_transport_requests WHERE request=?',
                               (digest(data['request_id']),)).fetchone()[0]
        self.assertNotIn('old-private-token', row); self.assertNotIn('offline.example', row)
        self.assertEqual(self.renderer.calls, before)

    def test_restart_preserves_only_known_inert_mode_ack_without_action_or_horizon_extension(self):
        self.activate()
        data = {'action': 'loop_off', 'device_id': 'echo-one', 'request_id': 'loop-off-terminal-ack'}
        reply = self.bridge.execute(self.tokens['access_token'], data)
        route = self.bridge.load_routes()[0]; horizon = route['finite_horizon']
        invalid = ({'message': 'https://offline.example/private', 'mode_pending': True},
                   {'message': reply['message'], 'mode_pending': 'true'},
                   dict(reply, play={'url': 'https://offline.example/private'}),
                   dict(reply, control_pending=True))
        for index, result in enumerate(invalid): route['requests'][digest('invalid-mode-' + str(index))] = result
        self.bridge.save(route); self.restart(); before = list(self.renderer.calls)
        self.assertEqual(self.bridge.execute(self.tokens['access_token'], data), reply)
        self.assertEqual(self.bridge.load_routes()[0]['finite_horizon'], horizon)
        for index in range(len(invalid)):
            result = self.bridge.execute(self.tokens['access_token'], dict(data, request_id='invalid-mode-' + str(index)))
            self.assertTrue(result['control_unconfirmed']); self.assertNotIn('play', result)
        self.assertEqual(self.renderer.calls, before)

    def test_current_source_owner_or_epoch_drift_never_confirms_or_compensates(self):
        for change in ('current', 'source', 'owner', 'epoch'):
            with self.subTest(change=change):
                if change != 'current': self.doCleanups(); self.setUp()
                _, data = self.prepare_resume(); route = self.bridge.load_routes()[0]
                before = list(self.renderer.calls)
                if change == 'current': self.renderer.current = 2
                elif change == 'source': self.renderer.source = 'https://other.example/selected'
                elif change == 'owner': self.renderer.queues[route['native']]['context'] = 'different'
                else: route['epoch'] = 'b' * 32; self.bridge.save(route)
                self.renderer.state = 'PLAYING'; self.bridge.tick()
                self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
                self.assertEqual(self.renderer.calls, before)

    def test_revocation_cascades_intent_tombstone_and_never_transmits_again(self):
        _, data = self.prepare_resume(); before = list(self.renderer.calls)
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        self.bridge.tick()
        with self.assertRaises(OAuthError): self.bridge.execute(self.tokens['access_token'], data)
        self.assertEqual(self.renderer.calls, before)

    def test_transmission_history_never_evicts_old_fences_to_make_space(self):
        self.activate(); self.command('pause')
        before = list(self.renderer.calls)
        with patch('app.alexa_sonos_owned.MAX_TRANSPORT_REQUESTS', 1):
            self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)

    def test_guard_source_change_after_sent_marker_cancels_without_transmitting(self):
        self.activate(); self.command('pause'); self.behavior = 'delayed'; changed = []
        def source_changed(action, values):
            if (action == 'GetPositionInfo' and not changed
                    and self.bridge.load_routes()[0].get('transport_intent')):
                self.renderer.source = 'https://other.example/new'; changed.append(True)
        self.renderer.before = source_changed
        self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertTrue(changed); self.assertEqual(self.transmissions, [])
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')

    def test_delayed_preparation_play_restart_never_replays_or_publishes_before_playing(self):
        self.activate(); self.behavior = 'lost'; self.delay_preparation = True
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'new-selection-delayed-play'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        route = self.bridge.load_routes()[0]
        self.assertFalse(route['setup_complete']); self.assertTrue(route['transport_intent']['preparing'])
        writes = list(self.renderer.calls); self.restart(); self.bridge.tick()
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.assertEqual(self.renderer.calls, writes)
        self.renderer.state = 'PLAYING'; self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertTrue(route['setup_complete']); self.assertNotIn('preparation', route)
        self.assertNotIn('transport_intent', route)
        self.assertNotIn('control_pending', self.bridge.execute(self.tokens['access_token'], data))
        self.assertEqual(self.renderer.calls, writes); self.assertEqual(len(self.transmissions), 1)

    def test_confirmed_preparation_goal_is_not_public_success_before_atomic_finalization(self):
        self.activate(); self.behavior = 'delayed'; self.delay_preparation = True
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'atomic-preparation-publication'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.renderer.state = 'PLAYING'; save = self.bridge.save
        def checkpoint(route):
            save(route)
            if route.get('transport_intent', {}).get('goal_confirmed') and not route['setup_complete']:
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', checkpoint):
            self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['preparation']['phase'], 'complete')
        self.assertFalse(route['setup_complete'])
        self.assertTrue(json.loads(self.a.db.execute('SELECT result FROM alexa_sonos_transport_requests WHERE request=?',
            (digest(data['request_id']),)).fetchone()[0])['control_pending'])
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.bridge.tick()
        self.assertTrue(self.bridge.load_routes()[0]['setup_complete'])
        self.assertNotIn('control_pending', self.bridge.execute(self.tokens['access_token'], data))

    def test_pause_cancels_delayed_preparation_play_without_startup_or_duplicate_restart(self):
        self.activate(); self.behavior = 'delayed'; self.delay_preparation = True
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'cancel-initial-delayed-play'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.assertNotIn('control_unconfirmed', self.command('pause'))
        before = list(self.renderer.calls); self.restart(); self.bridge.tick()
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before); self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')

    def test_physical_pause_after_internal_goal_cancels_before_publication_and_cannot_resurrect(self):
        self.activate(); self.behavior = 'delayed'; self.delay_preparation = True
        data = {'action': 'play', 'kind': 'song', 'query': 'Other song',
                'device_id': 'echo-one', 'request_id': 'physical-pause-after-goal'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.renderer.state = 'PLAYING'; save = self.bridge.save
        def checkpoint(route):
            save(route)
            if route.get('transport_intent', {}).get('goal_confirmed') and not route['setup_complete']:
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', checkpoint): self.bridge.tick()
        before = list(self.renderer.calls); self.renderer.state = 'PAUSED_PLAYBACK'; self.bridge.tick()
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.renderer.state = 'PLAYING'; self.bridge.tick()
        self.assertFalse(self.bridge.load_routes()[0]['setup_complete'])
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)

    def test_resume_canceled_before_final_play_marker_cannot_play_a_later_paused_generation(self):
        self.activate(); save = self.bridge.save
        def select_checkpoint(route):
            save(route)
            if route.get('preparation', {}).get('phase') == 'position':
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', select_checkpoint):
            self.assertTrue(self.command('play', kind='song', query='Other song')['control_pending'])
        old = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'resume-before-final-play-marker'}
        def resume_checkpoint(route):
            save(route)
            if (route.get('preparation', {}).get('phase') == 'play'
                    and route['preparation']['request'] == old['request_id']):
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', resume_checkpoint):
            self.assertTrue(self.bridge.execute(self.tokens['access_token'], old)['control_pending'])
        self.assertNotIn('transport_intent', self.bridge.load_routes()[0])
        self.command('pause')
        fresh = self.command('play', kind='song', query='First song')
        self.assertIn('play', fresh)
        self.renderer.native = None; self.renderer.source = self.renderer.uri = fresh['play']['url']
        self.renderer.state = 'PLAYING'; self.bridge.tick(); self.command('pause')
        route = self.bridge.load_routes()[0]; route['requests'] = {}; self.bridge.save(route); self.restart()
        before = list(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], old)['control_unconfirmed'])
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK'); self.assertEqual(self.renderer.calls, before)
