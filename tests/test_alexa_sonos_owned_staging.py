"""Finite realistic LAN timing and durable/cancelled handoff regressions."""
from app.alexa_sonos_owned import OwnedSonosQueues
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_queue_client import QueueWriteUncertain, READ_ACTIONS
from test_alexa import Fixture, CONFIG
import test_alexa_sonos_owned as owned_fixture
from types import SimpleNamespace
from urllib.parse import urlsplit, parse_qs


class StagedQueueTests(Fixture):
    def command(self, action, **values):
        return owned_fixture.OwnedQueueTests.command(self, action, **values)

    def setUp(self):
        super().setUp()
        self.linked()
        self.library.technical = lambda tid: {'duration': 60}
        self.renderer = owned_fixture.Renderer()
        self.renderer.discard_unselected_on_create = True
        self.rooms = ({'address': '192.168.1.50', 'name': 'Any room label',
                       'coordinator': owned_fixture.COORDINATOR},)
        discovery = SimpleNamespace(snapshot=lambda: self.rooms, close=lambda: None)
        self.observer = SonosObserver(self.playback, CONFIG['origin'], None,
            get=self.renderer.observed, clock=lambda: self.clock, discovery=discovery)
        self.addCleanup(self.observer.close)
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)
        self.first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = self.first['url']
        self.elapsed, self.delay = 0.0, 0.05
        self.bridge.send = self.slow
        self.bridge.monotonic = lambda: self.elapsed

    def slow(self, address, action, values, deadline, **kw):
        if self.elapsed >= deadline:
            raise TimeoutError('Finite fake LAN deadline.')
        self.elapsed += self.delay
        if self.elapsed >= deadline:
            if action not in READ_ACTIONS:
                raise QueueWriteUncertain(action)
            raise TimeoutError('Finite fake LAN deadline.')
        return self.renderer.call(address, action, values, deadline, **kw)

    def turn(self):
        before = self.elapsed
        rows = self.bridge.load_routes()
        if rows:
            self.bridge.poll(rows[0])
        else:
            self.bridge.tick()
        self.assertLessEqual(self.elapsed - before, 3 + self.delay)
        # Real clocks advance between bounded turns, rather than one frozen
        # request silently receiving a fresh timeout for every SOAP call.
        self.clock += self.elapsed - before
        return self.bridge.load_routes()[0]

    def complete(self):
        for _ in range(80):
            route = self.turn()
            if not route.get('preparation'):
                self.assertNotEqual(route['mode'], 'detached')
                return route
        self.fail('Finite staged preparation did not complete.')

    def restart(self):
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.slow,
            clock=lambda: self.clock, monotonic=lambda: self.elapsed, start=False)
        self.addCleanup(self.bridge.close)

    def checkpoint(self, phase):
        original = self.bridge.save
        def save(route):
            original(route)
            if route.get('preparation', {}).get('phase') == phase:
                self.bridge.local.deadline = self.elapsed + 0.1
        self.bridge.save = save
        try:
            for _ in range(80):
                route = self.turn()
                if route.get('preparation', {}).get('phase') == phase:
                    return route
            self.fail('The requested durable phase was not reached.')
        finally:
            self.bridge.save = original

    def test_selected_primary_survives_receiver_discarding_all_unselected_queues_on_create(self):
        route = self.complete()
        actions = [a for a, _ in self.renderer.calls]
        creates = [i for i, action in enumerate(actions) if action == 'CreateQueue']
        self.assertEqual(len(creates), 2)
        self.assertLess(actions.index('SetAVTransportURI'), creates[1])
        self.assertLess(creates[1], actions.index('Seek'))
        self.assertLess(creates[1], actions.index('Play'))
        self.assertEqual(len(self.renderer.queues[route['native']]['items']), 2)
        self.assertEqual(len(self.renderer.queues), 3)  # default plus the two live handles

    def test_selected_initial_pause_and_stop_keep_checkpoint_until_fresh_resume(self):
        for action in ('pause', 'stop'):
            with self.subTest(action=action):
                if action == 'stop':
                    self.doCleanups(); self.setUp()
                route = self.checkpoint('initial-spare')
                generation = route['queue']; before = list(self.renderer.calls)
                self.assertNotIn('control_unconfirmed', self.command(action))
                for _ in range(3):
                    route = self.turn()
                self.assertEqual(route['queue'], generation)
                self.assertTrue(route['preparation']['waiting_for_intent'])
                self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 1)
                self.assertFalse(any(a in ('Seek', 'Play') for a, _ in self.renderer.calls[len(before):]))
                self.assertNotIn('control_unconfirmed', self.command('resume'))
                route = self.complete()
                self.assertEqual(route['queue'], generation)
                self.assertEqual(route['mode'], 'active')
                self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)

    def test_expired_position_intent_renews_only_after_explicit_resume(self):
        route = self.checkpoint('position')
        self.clock = route['preparation']['authorized_until'] + 31
        before = list(self.renderer.calls)
        route = self.turn()
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.renderer.position, 0)
        self.assertTrue(route['preparation']['waiting_for_intent'])
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.complete()
        self.assertEqual(self.renderer.position, 12)
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)

    def test_foreign_source_aborted_audit_cannot_block_a_fresh_ordinary_play(self):
        self.checkpoint('select')
        self.renderer.source = self.renderer.uri = 'https://other.example.com/new-user-choice'
        route = self.turn()
        self.assertEqual(route['mode'], 'detached')
        before = list(self.renderer.calls)
        response = self.command('play', kind='song', query='Other song')
        self.assertIn('play', response)
        self.assertEqual(self.renderer.calls, before)
        self.assertEqual(self.bridge.load_routes(), [])

    def test_unretirable_inverse_spare_fails_before_switching_away_from_valid_basic_audio(self):
        route = self.checkpoint('select')
        old, new = [dict(row) for row in self.a.db.execute('SELECT * FROM alexa_sonos_slots ORDER BY slot')]
        # Offline old-release layout: an empty survivor in slot0, an absent
        # populated slot1, and no legitimate original-source abort audit.
        self.a.db.execute("UPDATE alexa_sonos_slots SET native=0,owner='fixture-temporary',context='fixture',"
                          "reservation='',hashes='[]',phase='new',version=version+1 WHERE slot=0")
        keys = ('owner', 'context', 'native', 'phase', 'hashes', 'update_id', 'reservation', 'pending')
        self.a.db.execute('UPDATE alexa_sonos_slots SET ' + ','.join(key + '=?' for key in keys)
            + ',version=version+1 WHERE slot=1', tuple(old[key] for key in keys))
        survivor = dict(new, native=2, phase='ready', hashes='[]', update_id=1, reservation='', pending=None)
        self.a.db.execute('UPDATE alexa_sonos_slots SET ' + ','.join(key + '=?' for key in keys)
            + ',version=version+1 WHERE slot=0', tuple(survivor[key] for key in keys))
        self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=2')
        route['slot'] = 1; self.bridge.detach(route, 'offline-fixture-source-change')
        self.renderer.queues = {0: self.renderer.queues[0], 2: {'owner': new['owner'],
            'context': new['context'], 'items': [], 'update': 1}}
        self.renderer.last_native = 2; self.renderer.native = None
        self.renderer.source = self.renderer.uri = 'https://other.example.com/new-user-choice'
        response = self.command('play', kind='artist', query='Artist One')
        self.assertIn('play', response)
        basic = response['play']['url']
        self.renderer.source = self.renderer.uri = basic; self.renderer.state = 'PLAYING'
        before = len(self.renderer.calls)
        for _ in range(80):
            current = self.turn()
            if current['mode'] == 'detached':
                break
        self.assertEqual(current['mode'], 'detached')
        self.assertEqual(self.renderer.source, basic); self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertFalse(any(a in ('CreateQueue', 'SetAVTransportURI', 'Seek', 'Play')
                             for a, _ in self.renderer.calls[before:]))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_aborts').fetchone()[0], 0)
        grant = parse_qs(urlsplit(basic).query)['grant'][0]
        self.assertTrue(self.playback.item_valid(self.playback.stream_claims(grant, 1, 'audio')))
        before_event = list(self.renderer.calls)
        continued = self.bridge.execute(self.tokens['access_token'], {'action': 'nearly_finished',
            'device_id': 'echo-one', 'request_id': 'failed-basic-near-finish', 'token': response['play']['token']})
        self.assertEqual(continued['behavior'], 'ENQUEUE')
        self.assertEqual(continued['play']['expectedPreviousToken'], response['play']['token'])
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertEqual(self.renderer.calls, before_event)

    def test_selected_detached_epoch_still_fences_legacy_callbacks(self):
        route = self.complete()
        self.renderer.source = 'https://other.example.com/user-choice'
        self.bridge.poll(route)
        before = list(self.renderer.calls)
        reply = self.bridge.execute(self.tokens['access_token'], {'action': 'nearly_finished',
            'device_id': 'echo-one', 'request_id': 'late-owned-near-finish', 'token': self.first['token']})
        self.assertEqual(reply, {})
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertEqual(self.renderer.calls, before)

    def test_preselected_paused_resume_rebinds_readonly_receipt_without_another_candidate_create(self):
        route = self.checkpoint('select'); generation = route['queue']
        self.restart(); self.renderer.state = 'PAUSED_PLAYBACK'
        before = list(self.renderer.calls)
        self.turn()
        self.assertEqual(self.renderer.calls, before)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        route = self.complete()
        self.assertEqual(route['queue'], generation)
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)

    def test_automatic_play_rejects_pause_observed_during_its_immediate_preflight(self):
        self.checkpoint('play')
        reads = []
        def pause_during_preflight(action, values):
            if action == 'GetTransportInfo':
                reads.append(action)
                if len(reads) == 2:
                    self.renderer.state = 'PAUSED_PLAYBACK'
        self.renderer.before = pause_during_preflight
        before = list(self.renderer.calls)
        route = self.turn()
        self.assertEqual(route['mode'], 'paused')
        self.assertFalse(any(a == 'Play' for a, _ in self.renderer.calls[len(before):]))
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')

    def test_restart_after_spare_create_ack_loss_never_allocates_again(self):
        self.checkpoint('initial-spare')
        def unavailable_after_create(action, values):
            if action == 'CreateQueue':
                self.renderer.lose = 'CreateQueue'
            if (action == 'AttachQueue'
                    and sum(a == 'CreateQueue' for a, _ in self.renderer.calls) == 2):
                raise OSError('Readback unavailable after the only spare attempt.')
        self.renderer.before = unavailable_after_create
        for _ in range(80):
            route = self.turn()
            if sum(a == 'CreateQueue' for a, _ in self.renderer.calls) == 2:
                break
        self.renderer.before = None
        generation = route['queue']; self.restart()
        before = list(self.renderer.calls)
        route = self.turn()
        self.assertEqual(self.renderer.calls, before)
        self.assertTrue(route['preparation']['waiting_for_intent'])
        data = {'action': 'resume', 'device_id': 'echo-one', 'request_id': 'same-spent-spare-resume'}
        reply = self.bridge.execute(self.tokens['access_token'], data)
        self.assertNotIn('control_unconfirmed', reply)
        self.bridge.execute(self.tokens['access_token'], data)
        route = self.complete()
        self.assertEqual(route['queue'], generation)
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_normal_30_40_50ms_lan_yields_and_completes_same_generation_with_two_allocations(self):
        # Separate test stores keep each physical allocation count meaningful.
        for delay in (0.03, 0.04, 0.05):
            with self.subTest(delay=delay):
                if delay != 0.03:
                    self.doCleanups(); self.setUp()
                self.delay = delay
                route = self.turn()
                generation = route['queue']
                self.assertTrue(route.get('preparation'))
                route = self.complete()
                self.assertEqual(route['queue'], generation)
                self.assertEqual(route['mode'], 'active')
                self.assertEqual(self.renderer.state, 'PLAYING')
                self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)
                self.assertEqual(sum(a == 'SetAVTransportURI' for a, _ in self.renderer.calls), 1)
                self.assertEqual(self.renderer.queues[0]['update'], 7)

    def test_native_zero_checkpoint_survives_restart_without_another_generation_or_create(self):
        route = self.turn()
        self.assertEqual(route['native'], 0)
        queue = route['queue']
        self.restart()
        before = list(self.renderer.calls)
        self.turn()
        self.assertEqual(self.renderer.calls, before)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        route = self.complete()
        self.assertEqual(route['queue'], queue)
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)

    def test_pause_and_stop_between_steps_cancel_before_selection_or_play(self):
        for action in ('pause', 'stop'):
            with self.subTest(action=action):
                if action == 'stop':
                    self.doCleanups(); self.setUp()
                self.turn()
                self.assertNotIn('control_unconfirmed', self.command(action))
                for _ in range(3):
                    self.turn()
                self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
                self.assertFalse(any(a in ('SetAVTransportURI', 'Play') for a, _ in self.renderer.calls))

    def test_new_selection_between_steps_revokes_old_generation_and_keeps_same_slot_pool(self):
        first = self.turn()
        response = self.command('play', kind='song', query='Other song')
        self.assertIn('play', response)
        self.renderer.native = None
        self.renderer.source = self.renderer.uri = response['play']['url']
        route = self.complete()
        self.assertNotEqual(route['queue'], first['queue'])
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)

    def test_source_change_during_preparation_never_selects_or_plays(self):
        self.turn()
        self.renderer.source = self.renderer.uri = 'https://other.example.com/user-choice'
        self.turn()
        self.assertEqual(self.bridge.load_routes()[0]['mode'], 'detached')
        self.assertFalse(any(a in ('SetAVTransportURI', 'Play') for a, _ in self.renderer.calls))

    def test_revocation_between_steps_prevents_every_further_receiver_mutation(self):
        self.turn()
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        before = list(self.renderer.calls)
        self.turn()
        self.assertEqual(self.renderer.calls, before)

    def test_lost_selection_ack_then_restart_reconciles_without_reselection_or_autoplay(self):
        self.renderer.lose = 'SetAVTransportURI'
        for _ in range(80):
            route = self.turn()
            if self.renderer.native is not None:
                break
        else:
            self.fail('The selected-source checkpoint was not reached.')
        self.assertEqual(self.renderer.state, 'STOPPED')
        before_restart = list(self.renderer.calls)
        self.clock += 120  # intent and physical lease really expire before restart
        self.restart()
        route = self.turn()
        self.assertEqual(route['mode'], 'stopped')
        self.assertEqual(route['preparation']['phase'], 'initial-spare')
        self.assertEqual(sum(a == 'SetAVTransportURI' for a, _ in self.renderer.calls), 1)
        self.assertFalse(any(a == 'Play' for a, _ in self.renderer.calls))
        self.assertEqual(self.renderer.calls, before_restart)
        self.assertEqual(self.renderer.position, 0)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        route = self.complete()
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)
        self.assertEqual(self.renderer.position, 12)
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_crash_before_grant_mint_reconciles_atomic_add_intent_after_restart(self):
        original = self.bridge.item_uri
        failed = []
        def unavailable(route, entry, role='audio'):
            if not failed and isinstance(route.get('pending'), dict) and route['pending'].get('action') == 'AddURI':
                failed.append(True)
                raise OSError('Private media preparation unavailable.')
            return original(route, entry, role)
        self.bridge.item_uri = unavailable
        for _ in range(80):
            route = self.turn()
            if failed:
                break
        else:
            self.fail('The atomic Add intent checkpoint was not reached.')
        generation = route['queue']
        self.assertEqual(route['mode'], 'uncertain')
        self.restart()
        before = list(self.renderer.calls)
        self.turn()
        self.assertEqual(self.renderer.calls, before)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        route = self.complete()
        self.assertEqual(route['queue'], generation)
        self.assertEqual(route['mode'], 'active')
        self.assertEqual(sum(a == 'CreateQueue' for a, _ in self.renderer.calls), 2)
        self.assertEqual(sum(a == 'AddURI' for a, _ in self.renderer.calls), 2)

    def test_receiver_pause_between_positioning_and_pending_play_never_resumes_itself(self):
        def receiver_pause(action, values):
            if action == 'Seek' and values.get('Unit') == 'REL_TIME':
                self.renderer.state = 'PAUSED_PLAYBACK'
        self.renderer.before = receiver_pause
        route = self.complete()
        self.assertEqual(route['mode'], 'paused')
        self.assertEqual(self.renderer.state, 'PAUSED_PLAYBACK')
        self.assertFalse(any(a == 'Play' for a, _ in self.renderer.calls))
