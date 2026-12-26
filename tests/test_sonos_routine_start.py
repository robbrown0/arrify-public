"""Actual signed-item receiver evidence when routine lifecycle callbacks vanish."""
import json
import unittest

from app.alexa_sonos_native_handoff import NativeProgramController
from app.alexa_sonos_owned import OwnedSonosQueues
import test_sonos_finite_handoffs as finite_fixture


class RoutineStartTests(unittest.TestCase):
    reference = finite_fixture.FiniteReceiverTests.reference
    bind = finite_fixture.FiniteReceiverTests.bind
    save_state = finite_fixture.FiniteReceiverTests.save_state
    record = finite_fixture.FiniteReceiverTests.record

    def setUp(self):
        finite_fixture.FiniteReceiverTests.setUp(self)
        finite_fixture.FiniteReceiverTests.finite(self)
        self.state.update(ids=[21], original=[21], label='Rain', queued=None,
                          events=[], playing=False, renderer_device='routine-renderer')
        self.save_state()
        self.before['duration'] = 0
        self.before.update(source='x-rincon-queue:' + self.coordinator + '#54',
            cloud_source={'coordinator': self.coordinator, 'native': 54, 'context_sha256': 'a' * 64})
        self.current_media['CurrentURI'] = self.before['source']
        self.durations[21] = 11118
        self.observed['seen'] = self.now
        self.owner.legacy_state = lambda claims: json.loads(json.dumps(self.state))
        self.owner.native_programs = self.controller
        self.owner.load_routes = lambda: self.fail('Routine handoff reached private queues')
        original = self.owner.rpc
        self.legacy_transport = {'CurrentTransportState': 'PLAYING', 'CurrentTransportStatus': 'OK'}
        def rpc(route, action, values):
            if action == 'GetTransportInfo' and self.current_media['CurrentURI'] == self.before['source']:
                return dict(self.legacy_transport)
            return original(route, action, values)
        self.owner.rpc = rpc

    def receipt(self):
        return self.controller.warm_after_play({'id': 7, 'family': self.family},
            {'action': 'play', 'kind': 'playlist', 'request_id': 'original-alexa-play'},
            {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}}, newly_accepted=True)

    def delayed_speaker_reads(self, source_seconds=.9):
        elapsed = [100.0]
        self.owner.monotonic = self.controller.monotonic = lambda: elapsed[0]
        def delay(seconds, deadline):
            elapsed[0] += seconds
            self.now += seconds
            if elapsed[0] >= deadline:
                raise TimeoutError('Speaker read exceeded its aggregate deadline')
        before = self.before_read
        def read():
            # Three individually timely AVTransport reads.
            delay(source_seconds, self.owner.local.deadline)
            return before()
        self.before_read = read
        def household(ip, deadline):
            delay(.3, deadline)
            return self.base
        def registration(ip, service, origin, deadline):
            delay(1, deadline)
            return True
        self.controller.get_household = household
        self.controller.get_registration = registration
        return elapsed

    def test_slow_complete_source_snapshots_finish_without_duplicate_reads(self):
        for started in (False, True):
            with self.subTest(started=started):
                case = RoutineStartTests()
                case.setUp()
                try:
                    if started:
                        case.state.update(playing=True, events=[{'type': 'started', 'at': case.now,
                            'item': case.service.a.digest(case.token)[:12]}])
                        case.save_state()
                    case.receipt()
                    elapsed = case.delayed_speaker_reads(source_seconds=1.6)
                    case.controller.admit(case.player, case.observed)
                    self.assertLess(elapsed[0], 106)
                    self.assertEqual(case.record()['phase'], 'confirmed')
                    self.assertEqual(case.actions, ['SetAVTransportURI', 'Play'])
                finally:
                    case.doCleanups()

    def test_final_source_and_authority_checks_survive_physical_proof_reuse(self):
        for change in ('source', 'pause', 'item', 'control', 'revoked'):
            with self.subTest(change=change):
                case = RoutineStartTests()
                case.setUp()
                try:
                    case.receipt()
                    def registration(*args):
                        if change == 'source':
                            case.before['source'] = 'foreign-source'
                        elif change == 'pause':
                            case.before['state'] = 'PAUSED_PLAYBACK'
                        elif change == 'item':
                            case.state['current']['token'] = 'replacement-item'
                        elif change == 'control':
                            case.state['control_count'] += 1
                        else:
                            case.legacy_valid = False
                        case.save_state()
                        return True
                    case.controller.get_registration = registration
                    try:
                        case.controller.admit(case.player, case.observed)
                    except PermissionError:
                        pass
                    self.assertEqual(case.actions, [])
                    self.assertEqual(case.record()['phase'], 'failed')
                finally:
                    case.doCleanups()

    def test_timely_individual_reads_can_complete_when_total_exceeds_three_seconds(self):
        self.receipt()
        elapsed = self.delayed_speaker_reads()
        self.controller.admit(self.player, self.observed)
        self.assertGreater(elapsed[0], 103)
        self.assertLess(elapsed[0], 106)
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        self.assertEqual(self.record()['admit_until'], self.state['last_control']['at'] + 30)

    def test_background_tick_preserves_native_read_budget_and_does_not_duplicate_writes(self):
        self.receipt()
        self.delayed_speaker_reads()
        self.owner.polls = {}
        self.owner.load_routes = lambda: []
        self.owner.adopt = lambda player, observed: OwnedSonosQueues.adopt(self.owner, player, observed)
        self.observed['address'] = self.player['address']
        self.owner.observer = type('Observer', (), {
            'observations': lambda _, **kwargs: [self.observed]})()
        self.owner.device_lock = lambda *args: __import__('threading').RLock()
        self.controller.refresh = lambda: None
        OwnedSonosQueues.tick(self.owner)
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_extended_background_budget_requires_fresh_native_selection(self):
        self.assertEqual(self.controller.admission_budget(self.observed), 6)
        self.state['last_control']['action'] = 'resume'
        self.assertEqual(self.controller.admission_budget(self.observed), 3)
        self.state['last_control']['action'] = 'play'
        self.now += 30
        self.assertEqual(self.controller.admission_budget(self.observed), 3)
        self.now -= 30
        self.state['current']['token'] = 'different-occurrence'
        self.assertEqual(self.controller.admission_budget(self.observed), 3)
        self.state['current']['token'] = self.token
        self.controller.store = lambda: None
        self.assertEqual(self.controller.admission_budget(self.observed), 3)

    def test_shorter_caller_deadline_still_prevents_native_write(self):
        self.receipt()
        self.delayed_speaker_reads()
        self.owner.local.deadline = 103
        with self.assertRaises(TimeoutError):
            self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'armed')

    def test_longer_read_budget_does_not_extend_original_play_deadline(self):
        self.state.update(playing=True, events=[{'type': 'started', 'at': self.now,
            'item': self.service.a.digest(self.token)[:12]}])
        self.save_state()
        self.now += 27
        self.observed['seen'] = self.now
        self.delayed_speaker_reads()
        with self.assertRaises(PermissionError):
            self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'failed')
        self.assertEqual(self.record()['admit_until'], self.state['last_control']['at'] + 30)

    def test_missing_started_long_single_item_routine_hands_off_once_without_fabricating_callback(self):
        self.assertTrue(self.receipt())
        original = json.loads(json.dumps(self.state))
        OwnedSonosQueues.adopt(self.owner, self.player, self.observed)
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        self.assertEqual(self.record()['phase'], 'confirmed')
        evidence = json.loads(self.record()['evidence'])
        self.assertEqual(evidence['selection'], {'kind': 'playlist', 'ids': [21], 'label': 'Rain'})
        self.assertEqual(evidence['physical_start']['coordinator'], self.coordinator)
        self.assertEqual(self.record()['admit_until'], self.now + 30)
        persisted = json.loads(self.db.execute('SELECT state FROM alexa_playback').fetchone()[0])
        self.assertEqual(persisted.get('events'), original['events'])
        self.assertEqual(persisted['playing'], original['playing'])
        self.controller.admit(self.player, self.observed)
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_no_command_receipt_or_restart_cannot_infer_permission_from_current_audio(self):
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.receipt()
        restarted = NativeProgramController(self.owner, get_household=lambda *args: self.base,
                                            get_registration=lambda *args: True)
        restarted.warm_after_play({'id': 7, 'family': self.family},
            {'action': 'play', 'kind': 'playlist', 'request_id': 'original-alexa-play'},
            {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}})
        self.assertFalse(restarted.admit(self.player, self.observed))
        self.assertIsNone(self.record())
        self.assertEqual(self.actions, [])

    def test_duplicate_command_receipt_keeps_original_deadline(self):
        self.receipt()
        self.now += 29
        self.assertTrue(self.receipt())
        self.now += 1
        self.observed['seen'] = self.now
        self.assertIsNone(self.controller.fresh_play_receipt(self.claims))
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.actions, [])

    def test_execute_cached_response_cannot_create_receipt_but_new_command_can(self):
        self.owner.load_routes = lambda: []
        self.owner.transport_record = lambda *args: None
        reply = {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}}
        def command(token, data):
            self.state['requests'][self.service.a.digest(data['request_id'])] = reply
            self.save_state()
            return reply
        self.legacy.command = command
        data = {'action': 'play', 'kind': 'playlist', 'request_id': 'original-alexa-play'}
        user = {'id': 7, 'family': self.family}
        OwnedSonosQueues.execute_locked(self.owner, 'verified', data, user, self.device)
        self.assertIsNone(self.controller.fresh_play_receipt(self.claims))
        data['request_id'] = 'genuinely-new-request'
        OwnedSonosQueues.execute_locked(self.owner, 'verified', data, user, self.device)
        self.assertIsNotNone(self.controller.fresh_play_receipt(self.claims))

    def test_lifecycle_terminal_for_same_item_cancels_receipt_but_old_item_failure_does_not(self):
        self.receipt()
        for action in ('stopped', 'finished', 'failed'):
            self.state['events'] = [{'type': action, 'at': self.now,
                                    'item': self.service.a.digest(self.token)[:12]}]
            self.save_state()
            self.assertFalse(self.controller.admit(self.player, self.observed))
            self.assertIsNone(self.record())
        self.state['events'][0]['item'] = 'older-item'
        self.save_state()
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_changed_item_control_source_stale_observation_or_unhealthy_transport_cannot_admit(self):
        cases = ('item', 'control', 'source', 'stale', 'stopped', 'transport-error', 'revoked')
        for change in cases:
            with self.subTest(change=change):
                case = RoutineStartTests()
                case.setUp()
                try:
                    case.receipt()
                    if change == 'item':
                        case.state['current']['token'] = 'newer-item'
                    elif change == 'control':
                        case.state['control_count'] += 1
                    elif change == 'source':
                        case.before['source'] = 'foreign-source'
                    elif change == 'stale':
                        case.observed['seen'] -= 3
                    elif change == 'stopped':
                        case.legacy_transport['CurrentTransportState'] = 'STOPPED'
                    elif change == 'transport-error':
                        case.legacy_transport['CurrentTransportStatus'] = 'ERROR_OCCURRED'
                    else:
                        case.legacy_valid = False
                    case.save_state()
                    self.assertFalse(case.controller.admit(case.player, case.observed))
                    self.assertIsNone(case.record())
                    self.assertEqual(case.actions, [])
                finally:
                    case.doCleanups()

    def test_interrupted_prewrite_physical_start_cannot_resume_after_process_restart(self):
        self.receipt()
        def interrupted(*args):
            raise TimeoutError('Read-only registration timed out')
        self.controller.get_registration = interrupted
        with self.assertRaises(TimeoutError):
            self.controller.admit(self.player, self.observed)
        self.assertEqual(self.record()['phase'], 'armed')
        restarted = NativeProgramController(self.owner, get_household=lambda *args: self.base,
                                            get_registration=lambda *args: True)
        restarted.observer = lambda: self.observer
        restarted.settle()
        self.assertFalse(restarted.admit(self.player, self.observed))
        self.assertEqual(self.actions, [])

    def test_evicted_audioplayer_stop_after_native_selection_does_not_cancel_native_play(self):
        self.receipt()
        original = self.owner.rpc
        def rpc(route, action, values):
            result = original(route, action, values)
            if action == 'SetAVTransportURI':
                self.state['events'] = [{'type': 'stopped', 'at': self.now,
                                        'item': self.service.a.digest(self.token)[:12]}]
                self.save_state()
            return result
        self.owner.rpc = rpc
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])


if __name__ == '__main__':
    unittest.main()
