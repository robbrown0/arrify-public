"""Single-private-queue lifecycle and irreversible selection boundaries."""
import json
from unittest.mock import patch

from app.alexa_sonos_owned import OwnedSonosQueues
from app.alexa_sonos_queue_client import QueueWriteUncertain
from test_alexa import Fixture
import test_alexa_sonos_owned as owned


class OneQueueTests(Fixture):
    setUp = owned.OwnedQueueTests.setUp
    activate = owned.OwnedQueueTests.activate
    command = owned.OwnedQueueTests.command
    uri_claims = owned.OwnedQueueTests.uri_claims

    def restart(self):
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call,
                                       clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)

    def new_selection_checkpoint(self, phase):
        save = self.bridge.save
        def checkpoint(route):
            save(route)
            if route.get('preparation', {}).get('phase') == phase:
                self.bridge.local.deadline = self.bridge.monotonic()
        with patch.object(self.bridge, 'save', checkpoint):
            reply = self.command('play', kind='song', query='Other song')
        self.assertTrue(reply['control_pending'])
        return self.bridge.load_routes()[0]

    def test_old_media_survives_stop_and_preboundary_cancel_uses_actual_readback(self):
        old = self.activate(); uri = self.renderer.queues[old['native']]['items'][0][0]
        new = self.new_selection_checkpoint('clear')
        self.assertEqual(self.renderer.state, 'STOPPED')
        self.uri_claims(uri)
        self.renderer.current = 2; self.renderer.position = 17; self.renderer.state = 'PAUSED_PLAYBACK'
        before = list(self.renderer.calls)
        self.assertNotIn('control_unconfirmed', self.command('pause'))
        restored = self.bridge.load_routes()[0]
        self.assertEqual(restored['queue'], old['queue'])
        self.assertEqual(restored['current'], old['entries'][1]['occurrence'])
        self.assertEqual(restored['offset'], 17)
        self.assertEqual(self.renderer.calls, before)
        self.uri_claims(uri)

    def test_old_media_is_revoked_before_first_destructive_transmission_even_if_not_applied(self):
        old = self.activate(); uri = self.renderer.queues[old['native']]['items'][0][0]
        old_items = list(self.renderer.queues[old['native']]['items'])
        checked = []
        def fail_before_apply(action, values):
            if action == 'RemoveTrackRange' and not checked:
                current = self.bridge.load_routes()[0]
                self.assertTrue(current['preparation']['irreversible'])
                self.assertEqual(self.renderer.state, 'STOPPED')
                with self.assertRaises(PermissionError): self.uri_claims(uri)
                checked.append(True)
                raise QueueWriteUncertain(action)
        self.renderer.before = fail_before_apply
        self.assertTrue(self.command('play', kind='song', query='Other song')['control_unconfirmed'])
        self.assertTrue(checked)
        self.assertEqual(self.renderer.queues[old['native']]['items'], old_items)
        self.renderer.before = None
        self.restart(); before = list(self.renderer.calls); self.bridge.tick()
        self.assertEqual(self.renderer.calls, before)
        with self.assertRaises(PermissionError): self.uri_claims(uri)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        route = self.bridge.load_routes()[0]
        self.assertNotEqual(route['epoch'], old['epoch'])
        self.assertEqual(route['native'], old['native'])
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 1)

    def test_unapplied_stop_ack_loss_restores_proven_old_source_and_never_retries_failed_selection(self):
        old = self.activate(); uri = self.renderer.queues[old['native']]['items'][0][0]
        attempts = []
        def lost_before_apply(action, values):
            if action == 'Stop' and not attempts:
                attempts.append(action); raise QueueWriteUncertain(action)
        self.renderer.before = lost_before_apply
        self.assertTrue(self.command('play', kind='song', query='Other song')['control_unconfirmed'])
        self.assertEqual(self.renderer.state, 'PLAYING'); self.uri_claims(uri)
        before = list(self.renderer.calls)
        self.renderer.before = None; self.bridge.tick()
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.bridge.load_routes()[0]['epoch'], old['epoch'])
        self.assertFalse(any(a == 'RemoveTrackRange' for a, _ in self.renderer.calls))
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(self.renderer.calls, before)
        self.assertNotIn('control_unconfirmed', self.command('play', kind='song', query='Other song'))
        self.assertEqual(sum(a == 'Stop' for a, _ in self.renderer.calls), 1)

    def test_expired_intent_after_stop_restores_actual_stopped_old_scope_without_clear(self):
        old = self.activate(); uri = self.renderer.queues[old['native']]['items'][0][0]
        self.new_selection_checkpoint('clear'); self.clock += 31
        before = list(self.renderer.calls); self.bridge.tick()
        self.assertEqual(self.bridge.load_routes()[0]['epoch'], old['epoch'])
        self.assertEqual(self.renderer.calls, before); self.assertEqual(self.renderer.state, 'STOPPED')
        self.uri_claims(uri)

    def test_non_unit_clear_ack_survives_unavailable_postread_and_fresh_resume(self):
        self.activate(); self.renderer.update_step = 4; failed = []
        def unavailable_after_clear(action, values):
            if action == 'Browse' and self.renderer.calls[-1][0] == 'RemoveTrackRange' and not failed:
                failed.append(True); raise OSError('Receiver read unavailable.')
        self.renderer.before = unavailable_after_clear
        self.assertTrue(self.command('play', kind='song', query='Other song')['control_unconfirmed'])
        self.renderer.before = None; self.restart(); self.bridge.tick()
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(sum(a == 'RemoveTrackRange' for a, _ in self.renderer.calls), 1)

    def test_source_change_after_clear_never_rolls_back_or_compensates(self):
        old = self.activate(); uri = self.renderer.queues[old['native']]['items'][0][0]
        changed = []
        def source_after_clear(action, values):
            if action == 'Browse' and self.renderer.calls[-1][0] == 'RemoveTrackRange' and not changed:
                changed.append(True); self.renderer.source = 'https://other.example/choice'
        self.renderer.before = source_after_clear
        self.assertTrue(self.command('play', kind='song', query='Other song')['control_unconfirmed'])
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        before = list(self.renderer.calls)
        self.renderer.source = self.bridge.queue_uri(old)
        for action in ('pause', 'resume', 'next', 'previous'):
            self.assertTrue(self.command(action)['control_unconfirmed'])
        self.assertEqual(self.renderer.calls, before)
        with self.assertRaises(PermissionError): self.uri_claims(uri)

    def test_loop_off_freezes_cycle_and_committed_ordinal_across_restart_and_duplicate(self):
        self.activate(); self.command('play', kind='album', query='First album'); self.command('loop_on')
        self.renderer.advance(); self.bridge.tick()  # B, next A is committed
        data = {'action': 'loop_off', 'device_id': 'echo-one', 'request_id': 'loop-off-once'}
        first = self.bridge.execute(self.tokens['access_token'], data)
        self.assertTrue(first['mode_pending'])
        self.assertEqual(self.bridge.load_routes()[0]['finite_horizon'], 2)
        self.renderer.advance(); self.bridge.tick(); self.restart(); self.bridge.tick()
        self.assertEqual(self.bridge.execute(self.tokens['access_token'], data), first)
        self.command('loop_off')
        self.assertEqual(self.bridge.load_routes()[0]['finite_horizon'], 2)
        before = list(self.renderer.calls)
        self.renderer.advance(); self.bridge.tick(); self.bridge.tick()
        self.assertEqual(self.renderer.state, 'STOPPED'); self.assertEqual(self.renderer.calls, before)
        self.assertEqual(len(self.renderer.queues[self.renderer.native]['items']), 3)

    def test_loop_off_finishes_cycle_already_started_at_acceptance(self):
        self.activate(); self.command('play', kind='album', query='First album'); self.command('loop_on')
        for _ in range(2): self.renderer.advance(); self.bridge.tick()  # repeated A, cycle has started
        self.command('loop_off')
        self.assertEqual(self.bridge.load_routes()[0]['finite_horizon'], 3)
        self.renderer.advance(); self.bridge.tick(); self.renderer.advance(); self.bridge.tick()
        self.assertEqual(self.renderer.state, 'STOPPED')

    def test_mode_acceptance_uses_fresh_current_when_physical_next_follows_request_cache_save(self):
        self.activate(); self.command('play', kind='album', query='First album'); self.command('loop_on')
        self.renderer.advance(); self.bridge.tick()  # B with next A committed
        save = self.bridge.save; changed = []
        def next_before_accept(route):
            save(route)
            if (not changed and route['loop'] and not route.get('preparation')
                    and any(reply.get('control_pending') for reply in route['requests'].values())):
                changed.append(True); self.renderer.advance()
        with patch.object(self.bridge, 'save', next_before_accept):
            self.command('loop_off')
        route = self.bridge.load_routes()[0]
        self.assertTrue(changed)
        self.assertEqual(route['finite_horizon'], 3)  # repeated A cycle actually started
        self.assertEqual(route['finite_horizon_ordinal'], 2)
        self.assertEqual(route['finite_horizon_occurrence'], route['entries'][self.renderer.current - 1]['occurrence'])

    def test_unshuffle_preserves_played_before_multiplicities_and_final_unheard_item(self):
        self.activate()
        for original, prior, initial in (([1, 2, 3, 4, 5], [1], [2, 3, 4, 5]),
                                          ([1, 1, 2, 3, 4, 5], [1], [1, 2, 3, 4, 5])):
            with self.subTest(original=original):
                old = self.bridge.load_routes()[0]; actual, _ = self.bridge.verify(old)
                route = self.bridge.install(self.bridge.user(old), old['device'], old['coordinator'],
                    {'ids': initial, 'original': original, 'played_before': prior, 'shuffle': True,
                     'label': 'Partial cycle'}, actual, request='partial-' + str(len(original)), play=True, offset=0)
                identity = (route['queue'], route['epoch']); physical = list(self.renderer.queues[route['native']]['items'])
                self.command('shuffle_off'); route = self.bridge.load_routes()[0]
                self.assertEqual(route['initial_ids'], initial)
                self.assertEqual((route['queue'], route['epoch']), identity)
                self.assertEqual(self.renderer.queues[route['native']]['items'], physical)
                heard = [route['entries'][0]['track']]
                for _ in range(len(initial) - 1):
                    self.renderer.advance(); self.bridge.tick(); route = self.bridge.load_routes()[0]
                    heard.append(route['entries'][self.renderer.current - 1]['track'])
                self.assertEqual(heard, initial)
                self.renderer.advance(); self.bridge.tick()
                self.assertEqual(self.renderer.state, 'STOPPED')

    def test_deep_previous_rebuilds_same_handle_preserving_paused_intent(self):
        old = self.activate()
        for _ in range(15): self.renderer.advance(); self.bridge.tick()
        self.command('pause'); route = self.bridge.load_routes()[0]
        # Receiver controls reach its first retained item; authenticated API
        # Previous can then request the next older logical occurrence.
        self.renderer.current, self.renderer.position = 1, 0
        target = self.a.db.execute('SELECT track FROM speaker_queue_items WHERE queue=? AND ordinal=?',
            (route['queue'], route['entries'][0]['ordinal'] - 1)).fetchone()[0]
        self.assertNotIn('control_unconfirmed', self.command('previous'))
        rebuilt = self.bridge.load_routes()[0]
        self.assertNotEqual(rebuilt['epoch'], route['epoch']); self.assertEqual(rebuilt['native'], old['native'])
        self.assertEqual(rebuilt['entries'][0]['track'], target)
        self.assertEqual(self.renderer.state, 'STOPPED')
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 1)

    def test_head_prune_is_one_based_and_preserves_current_when_previous_arrives_before_proof(self):
        self.activate()
        for _ in range(8): self.renderer.advance(); self.bridge.tick()
        self.renderer.advance()
        changed = []
        def previous_before_proof(action, values):
            if action == 'GetPositionInfo' and not changed:
                self.renderer.current -= 1; changed.append(True)
        self.renderer.before = previous_before_proof
        self.bridge.tick()
        self.assertFalse(any(a == 'RemoveTrackRange' for a, _ in self.renderer.calls))
        self.renderer.before = None; self.renderer.advance(); self.bridge.tick()
        removals = [v for a, v in self.renderer.calls if a == 'RemoveTrackRange']
        self.assertEqual(removals[0]['StartingIndex'], 1)
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['entries'][self.renderer.current - 1]['occurrence'], route['current'])

    def test_physical_previous_into_deleted_prefix_between_rpc_and_readback_detaches_without_compensation(self):
        self.activate()
        for _ in range(8): self.renderer.advance(); self.bridge.tick()
        self.renderer.advance(); changed = []
        def previous_at_wire(action, values):
            if action == 'RemoveTrackRange' and not changed:
                self.renderer.current = 1; changed.append(True)
        self.renderer.before = previous_at_wire
        self.bridge.tick()
        self.assertTrue(changed)
        # Queue UpdateID cannot CAS transport position. We must detect the
        # changed/removed current item on the immediate post-write readback.
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertFalse(any(a in ('Seek', 'Play', 'SetAVTransportURI') for a, _ in self.renderer.calls[-1:]))

    def test_lost_head_prune_ack_preserves_current_proof_until_reconciliation(self):
        self.activate()
        for _ in range(8): self.renderer.advance(); self.bridge.tick()
        self.renderer.advance(); changed = []
        def previous_with_ack_loss(action, values):
            if action == 'RemoveTrackRange' and not changed:
                self.renderer.current = 1; self.renderer.lose = action; changed.append(True)
        self.renderer.before = previous_with_ack_loss
        self.bridge.tick()
        self.assertEqual(self.bridge.load_routes()[0]['pending']['action'], 'RemoveTrackRange')
        self.renderer.before = None
        before = list(self.renderer.calls); self.bridge.tick()
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertEqual(self.renderer.calls, before)
