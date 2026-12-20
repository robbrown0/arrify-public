"""Finite realistic LAN timing and durable/cancelled handoff regressions."""
from app.alexa_sonos_owned import OwnedSonosQueues
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_queue_client import QueueWriteUncertain, READ_ACTIONS
from test_alexa import Fixture, CONFIG
import test_alexa_sonos_owned as owned_fixture
from types import SimpleNamespace


class StagedQueueTests(Fixture):
    def command(self, action, **values):
        return owned_fixture.OwnedQueueTests.command(self, action, **values)

    def setUp(self):
        super().setUp()
        self.linked()
        self.library.technical = lambda tid: {'duration': 60}
        self.renderer = owned_fixture.Renderer()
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
        route = self.complete()
        self.assertEqual(route['mode'], 'stopped')
        self.assertEqual(sum(a == 'SetAVTransportURI' for a, _ in self.renderer.calls), 1)
        self.assertFalse(any(a == 'Play' for a, _ in self.renderer.calls))
        self.assertFalse(any(a == 'Seek' for a, _ in self.renderer.calls[len(before_restart):]))
        self.assertEqual(self.renderer.position, 0)
        self.assertNotIn('control_unconfirmed', self.command('resume'))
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
