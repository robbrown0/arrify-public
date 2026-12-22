"""Owned-queue replacement when the receiver's Stop resets to its first item.

All receiver traffic goes to Renderer. No physical device or network is used.
"""
import copy
import unittest
from unittest.mock import patch

from app.alexa_auth import OAuthError
from app.alexa_sonos_owned import digest
from app.alexa_sonos_queue_client import QueueWriteUncertain
from test_alexa import Fixture
import test_alexa_sonos_one_queue as one


class StopResetTests(Fixture):
    setUp = one.OneQueueTests.setUp
    activate = one.OneQueueTests.activate
    command = one.OneQueueTests.command
    uri_claims = one.OneQueueTests.uri_claims
    restart = one.OneQueueTests.restart

    def second(self, state='PAUSED_PLAYBACK'):
        route = self.activate()
        self.renderer.current, self.renderer.position, self.renderer.state = 2, 19, state
        self.bridge.verify(route)
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['current'], route['entries'][1]['occurrence'])
        self.start_calls = len(self.renderer.calls)
        return route

    def selection(self, request='reset-selection'):
        return self.bridge.execute(self.tokens['access_token'], {
            'action': 'play', 'device_id': 'echo-one', 'request_id': request,
            'kind': 'song', 'query': 'Other song'})

    def writes(self):
        return self.renderer.calls[self.start_calls:]

    def assert_no_compensation(self):
        # Restoring the old Track2 can refill its ordinary upcoming tail.
        # It must never continue the failed replacement or move transport.
        self.assertFalse(any(action in ('Stop', 'RemoveTrackRange', 'Seek', 'Play', 'SetAVTransportURI')
                             for action, _ in self.writes()))

    def at_stop(self, old, *, lost=False, after=None, apply=True):
        """Observe the durable permission at the first possible transmission."""
        observed = []
        def callback(action, values):
            if action != 'Stop' or observed:
                return
            route = self.bridge.load_routes()[0]
            prep = route['preparation']; marker = prep['stop_intent']
            self.assertEqual(prep['phase'], 'stop')
            self.assertIs(marker['sent'], True)
            self.assertEqual(marker['runtime'], self.bridge.runtime)
            self.assertEqual(marker['request'], digest(prep['request']))
            for key in ('queue', 'epoch', 'family', 'device', 'coordinator'):
                self.assertEqual(marker[key], route[key])
            for key in ('native', 'owner', 'context'):
                self.assertEqual(marker[key], old[key])
            self.assertEqual(marker['source'], self.bridge.queue_uri(old))
            uris = [item[0] for item in self.renderer.queues[old['native']]['items']]
            self.assertEqual(marker['before_uri_digest'], digest(uris[1]))
            self.assertEqual(marker['first_uri_digest'], digest(uris[0]))
            self.assertEqual(marker['first_occurrence'], old['entries'][0]['occurrence'])
            self.assertEqual(marker['fence'], prep['proof']['queue_fence'])
            self.assertEqual(marker['fence']['update'], old['update'])
            self.assertEqual(marker['fence']['digests'], [digest(uri) for uri in uris])
            self.assertEqual(marker['authorized_until'], prep['authorized_until'])
            self.assertLessEqual(marker['created'], self.clock)
            self.assertGreater(marker['authorized_until'], self.clock)
            self.assertEqual(prep['previous']['current'], old['entries'][1]['occurrence'])
            self.assertFalse(prep.get('irreversible'))
            observed.append(copy.deepcopy(route))
            if not apply:
                raise QueueWriteUncertain(action)
            self.renderer.current, self.renderer.position = 1, 0
            if lost:
                self.renderer.lose = action
            if after:
                after(route)
        self.renderer.before = callback
        return observed

    def checkpoint_clear(self, call):
        saved = []; save = self.bridge.save
        def checkpoint(route):
            save(route)
            prep = route.get('preparation', {})
            if prep.get('phase') == 'clear' and not prep.get('irreversible'):
                saved.append(copy.deepcopy(route))
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', checkpoint):
            result = call()
        self.assertTrue(saved)
        return result, saved[-1]

    def assert_reset_checkpoint(self, old, route):
        prep = route['preparation']; first = old['entries'][0]
        uri = self.renderer.queues[old['native']]['items'][0][0]
        self.assertEqual(prep['previous']['current'], first['occurrence'])
        self.assertEqual(prep['previous']['offset'], 0)
        self.assertEqual(prep['previous']['transport'], 'STOPPED')
        self.assertEqual(prep['proof']['uri'], uri)
        self.assertEqual(prep['proof']['track'], 1)
        self.assertEqual(prep['proof']['position'], 0)
        self.assertEqual(prep['proof']['state'], 'STOPPED')
        self.assertEqual(prep['proof']['queue_fence'], prep['stop_intent']['fence'])
        self.assertIsNone(route['pending'])
        self.assertFalse(prep.get('irreversible'))
        self.assertEqual([action for action, _ in self.writes()], ['Stop'])

    def applied_replacement(self, state, lost):
        old = self.second(state); observed = self.at_stop(old, lost=lost)
        result = self.selection()
        self.assertNotIn('control_unconfirmed', result)
        self.assertNotIn('control_pending', result)
        route = self.bridge.load_routes()[0]
        self.assertTrue(observed)
        self.assertNotEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['native'], old['native'])
        self.assertTrue(route['setup_complete'])
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(sum(action == 'Stop' for action, _ in self.writes()), 1)
        self.assertEqual(sum(action == 'RemoveTrackRange' for action, _ in self.writes()), 1)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.renderer.calls), 1)
        before = list(self.renderer.calls)
        self.assertEqual(self.selection(), result)
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, before)

    def test_paused_second_stop_reset_ack_completes_same_handle(self):
        self.applied_replacement('PAUSED_PLAYBACK', False)

    def test_playing_second_stop_reset_ack_completes_same_handle(self):
        self.applied_replacement('PLAYING', False)

    def test_paused_second_stop_reset_lost_ack_completes_without_resend(self):
        self.applied_replacement('PAUSED_PLAYBACK', True)

    def test_playing_second_stop_reset_lost_ack_completes_without_resend(self):
        self.applied_replacement('PLAYING', True)

    def test_lost_stop_ack_then_unavailable_readback_recovers_without_another_stop(self):
        old = self.second(); observed = self.at_stop(old, lost=True)
        on_stop = self.renderer.before; failed = []
        def unavailable(action, values):
            on_stop(action, values)
            if action == 'GetPositionInfo' and observed and not failed:
                failed.append(True)
                raise OSError('The bounded receiver read is unavailable.')
        self.renderer.before = unavailable
        self.assertTrue(self.selection()['control_unconfirmed'])
        pending = self.bridge.load_routes()[0]
        self.assertTrue(failed)
        self.assertEqual(pending['preparation']['phase'], 'stop')
        self.assertIs(pending['preparation']['stop_intent']['sent'], True)
        self.assertEqual([action for action, _ in self.writes()], ['Stop'])
        self.renderer.before = None; self.restart(); before = list(self.renderer.calls)
        self.bridge.tick(); self.bridge.tick(); self.selection()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][0]['occurrence'])
        self.assertEqual(route['offset'], 0)
        self.assertEqual(route['mode'], 'stopped')
        self.assertEqual(self.renderer.calls, before)

    def test_stop_moving_to_another_retained_item_is_not_the_licensed_first_reset(self):
        self.second()
        self.bridge.tick()  # Commit a third item without changing current Track2.
        old = self.bridge.load_routes()[0]
        self.assertEqual(len(old['entries']), 3)
        self.start_calls = len(self.renderer.calls)
        self.at_stop(old, after=lambda route: setattr(self.renderer, 'current', 3))
        self.assertTrue(self.selection()['control_unconfirmed'])
        self.assertEqual([action for action, _ in self.writes()], ['Stop'])
        self.renderer.before = None; self.bridge.tick(); self.restart(); self.bridge.tick()
        self.selection()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][2]['occurrence'])
        self.assertEqual(self.renderer.state, 'STOPPED')
        self.assertEqual(sum(action == 'Stop' for action, _ in self.writes()), 1)
        self.assertFalse(any(action in ('RemoveTrackRange', 'Seek', 'Play', 'SetAVTransportURI')
                             for action, _ in self.writes()))

    def test_actual_first_occurrence_and_stop_marker_are_saved_before_clear(self):
        old = self.second(); self.at_stop(old)
        result, route = self.checkpoint_clear(self.selection)
        self.assertTrue(result['control_pending'])
        self.assert_reset_checkpoint(old, route)

    def test_applied_lost_ack_saves_actual_first_before_clear(self):
        old = self.second('PLAYING'); self.at_stop(old, lost=True)
        result, route = self.checkpoint_clear(self.selection)
        self.assertTrue(result['control_pending'])
        self.assert_reset_checkpoint(old, route)

    def test_unapplied_stop_is_never_resent_by_poll_restart_or_same_request(self):
        old = self.second(); observed = self.at_stop(old, apply=False)
        self.assertTrue(self.selection()['control_unconfirmed'])
        self.assertTrue(observed)
        self.assertEqual(self.renderer.current, 2)
        self.assertEqual(self.renderer.position, 19)
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertEqual(self.writes(), [])  # the fake before-wire loss did not apply Stop
        self.renderer.before = None
        self.bridge.tick(); self.restart(); self.bridge.tick()
        self.selection(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][1]['occurrence'])
        self.assert_no_compensation()
        self.assertEqual(len(observed), 1)

    def test_restart_at_stop_marker_after_unapplied_rpc_never_stops_or_clears(self):
        old = self.second(); self.at_stop(old, apply=False)
        self.selection()
        self.renderer.before = None; self.restart()
        self.bridge.tick(); self.bridge.tick(); self.selection()
        self.assert_no_compensation()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.renderer.calls), 1)
        self.assertEqual(self.renderer.current, 2)
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')

    def test_restart_after_applied_reset_restores_actual_first_without_compensation(self):
        old = self.second(); self.at_stop(old, lost=True)
        _, pending = self.checkpoint_clear(self.selection)
        self.assert_reset_checkpoint(old, pending)
        self.renderer.before = None; self.restart(); before = list(self.renderer.calls)
        self.bridge.tick(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][0]['occurrence'])
        self.assertEqual(route['offset'], 0)
        self.assertEqual(route['mode'], 'stopped')
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.renderer.state, 'STOPPED')

    def test_expiry_after_applied_reset_restores_actual_first_without_clear(self):
        old = self.second(); self.at_stop(old)
        self.checkpoint_clear(self.selection)
        self.clock += 31; self.renderer.before = None; before = list(self.renderer.calls)
        self.bridge.tick(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][0]['occurrence'])
        self.assertEqual(route['offset'], 0)
        self.assertEqual(route['mode'], 'stopped')
        self.assertEqual(self.renderer.calls, before)

    def test_fresh_stop_cancels_preboundary_reset_and_restores_actual_first(self):
        old = self.second(); self.at_stop(old)
        self.checkpoint_clear(self.selection)
        self.renderer.before = None; before = list(self.renderer.calls)
        self.assertNotIn('control_unconfirmed', self.command('stop'))
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['current'], old['entries'][0]['occurrence'])
        self.assertEqual(route['offset'], 0)
        self.assertEqual(self.renderer.calls, before)
        self.bridge.tick(); self.assertEqual(self.renderer.calls, before)

    def denied_reset(self, mutate, *, revoked=False):
        old = self.second(); self.at_stop(old, after=lambda route: mutate(route, old))
        self.assertTrue(self.selection()['control_unconfirmed'])
        self.assertEqual([action for action, _ in self.writes()], ['Stop'])
        self.renderer.before = None; before = list(self.renderer.calls)
        self.bridge.tick(); self.restart(); self.bridge.tick()
        if revoked:
            with self.assertRaises(OAuthError):
                self.selection()
        else:
            self.selection()
        self.assertEqual(self.renderer.calls, before)
        self.assertFalse(any(action in ('RemoveTrackRange', 'AddURI', 'Seek', 'Play', 'SetAVTransportURI')
                             for action, _ in self.writes()))

    def test_reset_first_with_nonzero_offset_does_not_clear(self):
        self.denied_reset(lambda route, old: setattr(self.renderer, 'position', 1))

    def test_unrecognized_source_after_stop_does_not_clear_or_restore(self):
        self.denied_reset(lambda route, old: setattr(self.renderer, 'source', 'https://foreign.invalid/source'))

    def test_changed_owner_after_stop_does_not_clear(self):
        self.denied_reset(lambda route, old: self.renderer.queues[old['native']].update(owner='foreign-owner'))

    def test_changed_context_after_stop_does_not_clear(self):
        self.denied_reset(lambda route, old: self.renderer.queues[old['native']].update(context='foreign-context'))

    def test_changed_update_after_stop_does_not_clear(self):
        self.denied_reset(lambda route, old: self.renderer.queues[old['native']].update(update=old['update'] + 1))

    def test_changed_content_after_stop_does_not_clear(self):
        def mutate(route, old):
            items = self.renderer.queues[old['native']]['items']
            items[0] = ('https://foreign.invalid/track', items[0][1])
        self.denied_reset(mutate)

    def test_revoked_family_after_stop_does_not_clear(self):
        self.denied_reset(lambda route, old: self.a.db.execute(
            'DELETE FROM sessions WHERE user_id=?', (self.uid,)), revoked=True)

    def test_expired_marker_at_stop_result_does_not_clear(self):
        def expire(route, old):
            self.clock += 31
        self.denied_reset(expire)

    def assert_durable_marker_edit_rejected(self, edit, *, memory=False):
        old = self.second(); save = self.bridge.save; tampered = []
        def tamper_after_save(route):
            save(route)
            if (not tampered and route.get('preparation', {}).get('stop_intent')
                    and route.get('pending') is None):
                durable = route if memory else copy.deepcopy(route)
                edit(durable['preparation']['stop_intent'])
                save(durable); tampered.append(True)
        with patch.object(self.bridge, 'save', tamper_after_save):
            result = self.selection()
        self.assertTrue(tampered)
        self.assertTrue(result['control_unconfirmed'])
        self.assertEqual(self.writes(), [])
        self.bridge.tick(); self.restart(); self.bridge.tick(); self.selection()
        self.assert_no_compensation()
        self.assertEqual(self.renderer.current, 2)
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertEqual(self.bridge.load_routes()[0]['epoch'], old['epoch'])

    def test_durable_marker_generation_tamper_does_not_clear(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(epoch='different-generation'))

    def test_integer_one_is_not_a_boolean_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(sent=1))

    def test_float_one_is_not_a_durable_boolean_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(sent=1.0))

    def test_integer_one_is_not_a_local_and_durable_boolean_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(sent=1), memory=True)

    def test_float_one_is_not_a_local_and_durable_boolean_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(sent=1.0), memory=True)

    def test_false_is_not_a_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.update(sent=False))

    def test_missing_sent_flag_is_not_a_stop_send_permission(self):
        self.assert_durable_marker_edit_rejected(lambda marker: marker.pop('sent'))

    def test_marker_runtime_mismatch_does_not_clear(self):
        def changed_runtime(route, old):
            self.bridge.runtime = 'new-process-runtime'
        self.denied_reset(changed_runtime)


if __name__ == '__main__':
    unittest.main()
