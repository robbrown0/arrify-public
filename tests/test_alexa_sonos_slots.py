"""Persistent two-slot pool with fake allocation and no physical/network calls."""
import hashlib
import json
import secrets
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as ET
from app.alexa_sonos_slots import OwnedQueueSlots
from app.alexa_sonos_queue_client import QueueWriteUncertain, QueueActionRejected
from app.native_auth import NativeSessions
from app.speaker_queues import SpeakerQueues
from test_alexa import Fixture

COORDINATOR = 'RINCON_00112233445501400'


class Receiver:
    def __init__(self):
        self.source, self.uri = '', ''
        self.queues, self.calls, self.guards = {}, [], 0
        self.lose, self.unapplied, self.change, self.initial = None, None, None, []
        self.fail_browse = False
        self.fail_after_clear, self.browse_extra = False, None
        self.next_native, self.gc_empty, self.gc_unselected = 100, False, False
        self.elapsed, self.latency, self.read_latency, self.deadline = 0, 0, 0, float('inf')

    def guard(self, route, proof):
        self.guards += 1
        self.elapsed += self.read_latency
        if self.elapsed >= self.deadline:
            raise TimeoutError('The fake phase deadline elapsed.')
        if self.source != proof['source'] or self.uri != proof['uri']:
            raise PermissionError('The fake source changed.')
        fence = proof.get('queue_fence')
        if fence:
            row = self.queues.get(fence['native'])
            if (not row or any(row[key] != fence[key] for key in ('owner', 'context'))
                    or row['update'] != fence['update']
                    or [hashlib.sha256(uri.encode()).hexdigest() for uri in row['items']] != fence['digests']):
                raise PermissionError('The fake selected queue fence changed.')

    def call(self, route, action, values, *, queue):
        assert queue is True
        self.calls.append((action, dict(values)))
        self.elapsed += self.latency
        if self.elapsed >= self.deadline:
            raise TimeoutError('The fake phase deadline elapsed.')
        if self.unapplied == action:
            self.unapplied = None
            raise QueueWriteUncertain(action)
        if action == 'CreateQueue':
            assert values['QueuePolicy'] == ''
            native = self.next_native; self.next_native += 1
            if self.gc_empty or self.gc_unselected:
                for qid, old in list(self.queues.items()):
                    selected = self.source.endswith('#' + str(qid))
                    if not selected and (self.gc_unselected or not old['items']):
                        del self.queues[qid]
            self.queues[native] = {'owner': values['QueueOwnerID'], 'context': values['QueueOwnerContext'],
                                   'items': list(self.initial), 'update': 1}
            result = {'QueueID': str(native)}
        elif action == 'AttachQueue':
            matches = [(native, row) for native, row in self.queues.items() if row['owner'] == values['QueueOwnerID']]
            if len(matches) != 1:
                raise QueueActionRejected('AttachQueue', 718)
            native, row = matches[0]
            result = {'QueueID': str(native), 'QueueOwnerContext': row['context']}
        elif action == 'Browse':
            if self.fail_browse:
                self.fail_browse = False
                raise OSError('Fake readback unavailable.')
            if values['QueueID'] not in self.queues:
                raise QueueActionRejected('Browse', 701)
            row = self.queues[values['QueueID']]
            tree = ET.Element('DIDL-Lite')
            for uri in row['items']:
                ET.SubElement(ET.SubElement(tree, 'item'), 'res').text = uri
            result = {'Result': ET.tostring(tree, encoding='unicode'), 'NumberReturned': str(len(row['items'])),
                      'TotalMatches': str(len(row['items'])), 'UpdateID': str(row['update'])}
            if self.browse_extra:
                result.update(self.browse_extra)
        elif action == 'RemoveAllTracks':
            row = self.queues[values['QueueID']]
            if row['update'] != values['UpdateID']:
                raise PermissionError('The fake update changed.')
            row['items'] = []; row['update'] = (row['update'] + 1) % 4294967296
            result = {'NewUpdateID': str(row['update'])}
            if self.fail_after_clear:
                self.fail_after_clear = False
                self.fail_browse = True
        else:
            raise AssertionError(action)
        if self.change == action:
            self.change = None
            self.source = 'https://other.example.com/changed'
        if self.lose == action:
            self.lose = None
            raise QueueWriteUncertain(action)
        return result


class OwnedQueueSlotTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        user = self.auth.identity(self.tokens['access_token'])
        item = self.play('play', kind='song', query='First song')['play']
        token = parse_qs(urlsplit(item['url']).query)['grant'][0]
        claims = self.playback.stream_claims(token, 1, 'audio')
        self.route = {'uid': self.uid, 'family': user['family'], 'device': claims['d'],
                      'coordinator': COORDINATOR, 'queue': secrets.token_hex(16), 'legacy_claims': claims,
                      'epoch': secrets.token_hex(16), 'mode': 'preparing', 'intent': {'phase': 'staging'}}
        self.runtime = 'b' * 32
        self.receiver = Receiver()
        self.receiver.source = self.receiver.uri = item['url']
        self.proof = {'source': item['url'], 'uri': item['url']}
        self.route['preparation'] = {'phase': 'items', 'proof': self.proof, 'runtime': self.runtime,
                                     'request': 'initial-slot-test', 'authorized_until': self.clock + 30}
        self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_sonos_owned_routes(
            family TEXT,device TEXT,queue TEXT,coordinator TEXT,state TEXT,PRIMARY KEY(family,device))''')
        self.persist(self.route)
        self.pool = self.restart()

    def persist(self, route):
        self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_owned_routes VALUES(?,?,?,?,?)',
            (route['family'], route['device'], route['queue'], route['coordinator'], json.dumps(route)))

    def restart(self):
        return OwnedQueueSlots(self.a, rpc=self.receiver.call, guard=self.receiver.guard, now=lambda: self.clock)

    def prepare(self, *, route=None, proof=None, direct=True):
        route = self.route if route is None else route
        proof = self.proof if proof is None else proof
        selected = self.step_candidate(route=route, proof=proof, direct=direct)
        if direct and any(row['phase'] == 'new' for row in self.pool._rows(route)):
            # Test setup follows the production contract: preserve one known
            # item in the first handle while allocating the second. Clear the
            # fixture only through the same durable journal used by controls.
            self.append(route, 'https://music.example.com/setup-fixture')
            self.step_spare(route=route, proof=proof, direct=True)
            physical = self.receiver.queues[route['native']]
            self.pool.begin(route, 'RemoveTrackRange', list(physical['items']), [], physical['update'])
            physical.update(items=[], update=physical['update'] + 1)
            route.update(self.pool.confirm(route, [], physical['update']))
        return selected

    def selected(self, native):
        self.receiver.source = 'x-rincon-queue:' + COORDINATOR + '#' + str(native)
        self.receiver.uri = 'https://music.example.com/retained-current'
        return {'source': self.receiver.source, 'uri': self.receiver.uri}

    def new_route(self, old=None):
        old = self.route if old is None else old
        result = {**{key: value for key, value in json.loads(json.dumps(old)).items()
                   if key not in ('slot', 'owner', 'context', 'native', 'update')},
                'queue': secrets.token_hex(16), 'epoch': secrets.token_hex(16), 'legacy_claims': None,
                'mode': 'preparing', 'intent': {'phase': 'staging'}}
        result['preparation'].pop('selected_runtime', None)
        return result

    def append(self, route, uri='https://music.example.com/owned?grant=private'):
        row = self.receiver.queues[route['native']]
        before, update = list(row['items']), row['update']
        after = before + [uri]
        self.pool.begin(route, 'AddURI', before, after, update)
        row.update(items=after, update=(update + 1) % 4294967296)
        selected = self.pool.confirm(route, after, row['update'])
        route.update(selected)
        entries = route.get('entries', [])[:len(after)]
        entries.extend({'occurrence': secrets.token_hex(16)} for _ in range(len(after) - len(entries)))
        route.update(entries=entries, current=entries[0]['occurrence'])
        route['intent']['occurrence'] = route['current']

    def test_pair_is_reused_for_over_one_hundred_generations_without_more_creates(self):
        self.prepare()
        for index in range(105):
            self.append(self.route, 'https://music.example.com/owned?grant=private-' + str(index))
            proof = self.selected(self.route['native'])
            self.route = self.new_route()
            self.prepare(proof=proof, direct=False)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slots').fetchone()[0], 2)
        stored = json.dumps([dict(row) for row in self.a.db.execute('SELECT * FROM alexa_sonos_slots')])
        self.assertNotIn('https://', stored); self.assertNotIn('private-', stored)
        self.assertGreaterEqual(self.receiver.guards, 2 * len(self.receiver.calls))

    def test_lost_create_is_recovered_immediately_by_attach_without_create_retry(self):
        self.receiver.lose = 'CreateQueue'
        self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertEqual(self.route['update'], 3)

    def test_lost_create_and_failed_readback_recover_after_restart_without_create_retry(self):
        self.receiver.lose = 'CreateQueue'
        self.receiver.fail_browse = True
        with self.assertRaises(OSError):
            self.prepare()
        self.assertEqual(len(self.receiver.queues), 1)
        self.pool = self.restart()
        self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 2)

    def test_unapplied_create_is_never_retried_and_no_third_slot_is_allocated(self):
        self.receiver.unapplied = 'CreateQueue'
        with self.assertRaises(ValueError):
            self.prepare()
        for _ in range(3):
            self.pool = self.restart()
            with self.assertRaises(ValueError):
                self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(len(self.receiver.queues), 0)

    def test_create_is_forbidden_while_owned_source_selected_even_with_direct_flag(self):
        proof = self.selected(123)
        for direct in (True, False):
            with self.assertRaises(PermissionError):
                self.prepare(proof=proof, direct=direct)
        self.assertEqual(self.receiver.calls, [])

    def test_unknown_initial_content_is_never_cleared(self):
        self.receiver.initial = ['https://other.example.com/unknown']
        with self.assertRaises(PermissionError):
            self.prepare()
        self.pool = self.restart()
        with self.assertRaises(PermissionError):
            self.prepare()
        self.assertFalse(any(action == 'RemoveAllTracks' for action, _ in self.receiver.calls))
        self.assertEqual(len(self.receiver.queues), 1)

    def test_source_change_after_rpc_stops_pair_allocation(self):
        self.receiver.change = 'CreateQueue'
        with self.assertRaises(PermissionError):
            self.prepare()
        self.assertEqual(len(self.receiver.queues), 1)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(self.a.db.execute("SELECT phase FROM alexa_sonos_slots WHERE slot=0").fetchone()[0], 'creating')

    def test_successful_spare_ack_is_durable_before_postguard_failure_but_stays_unverified(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        self.receiver.change = 'CreateQueue'
        with self.assertRaises(PermissionError):
            self.step_spare(direct=False, initial=True, proof=proof)
        row = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots WHERE slot=1').fetchone())
        self.assertEqual((row['native'], row['phase']), (101, 'creating'))
        self.assertEqual(row['reservation'], '')
        self.assertEqual(json.loads(row['hashes']), [])
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT attempts FROM alexa_sonos_slot_budgets').fetchone()[0], 2)
        with self.assertRaises(PermissionError):
            self.pool.check(dict(self.route, slot=1, native=101, owner=row['owner'], context=row['context']))
        before = len(self.receiver.calls)
        self.receiver.source, self.receiver.uri = proof['source'], proof['uri']
        self.pool = self.restart()
        self.step_spare(direct=False, initial=True, proof=proof, runtime='c' * 32, fresh_intent=False)
        self.assertTrue(all(action in ('AttachQueue', 'Browse') for action, _ in self.receiver.calls[before:]))
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(self.a.db.execute('SELECT phase FROM alexa_sonos_slots WHERE slot=1').fetchone()[0], 'ready')

    def test_uncertain_no_ack_with_postguard_failure_keeps_unknown_id_and_never_recreates(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        self.receiver.change = self.receiver.lose = 'CreateQueue'
        with self.assertRaises(PermissionError):
            self.step_spare(direct=False, initial=True, proof=proof)
        row = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots WHERE slot=1').fetchone())
        self.assertEqual((row['native'], row['phase']), (0, 'creating'))
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 1)
        before = len(self.receiver.calls)
        self.receiver.source, self.receiver.uri = proof['source'], proof['uri']
        self.pool = self.restart()
        self.step_spare(direct=False, initial=True, proof=proof, runtime='c' * 32, fresh_intent=False)
        self.assertTrue(all(action in ('AttachQueue', 'Browse') for action, _ in self.receiver.calls[before:]))
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_reuse_checks_context_content_and_update_before_any_clear(self):
        self.prepare(); self.append(self.route)
        old = dict(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof = self.selected(other)
        for changed in ('context', 'items', 'update'):
            row = self.receiver.queues[old['native']]
            saved = dict(row, items=list(row['items']))
            if changed == 'context': row['context'] = 'foreign-context'
            elif changed == 'items': row['items'] = ['https://other.example.com/foreign']
            else: row['update'] += 1
            route = self.new_route(old)
            count = sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls)
            with self.subTest(changed=changed), self.assertRaises(PermissionError):
                self.prepare(route=route, proof=proof, direct=False)
            self.assertEqual(sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls), count)
            self.receiver.queues[old['native']] = saved

    def test_stale_logical_reservation_cannot_begin_confirm_or_select_newer_slot(self):
        self.prepare(); self.append(self.route)
        old = dict(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof = self.selected(other)
        newer = self.new_route(old)
        self.prepare(route=newer, proof=proof, direct=False)
        with self.assertRaises(PermissionError): self.pool.begin(old, 'AddURI', [], ['https://x.example/a'], old['update'])
        with self.assertRaises(PermissionError): self.pool.confirm(old, [], newer['update'])
        wrong = dict(newer, native=other)
        with self.assertRaises(PermissionError): self.pool.confirm(wrong, [], newer['update'])
        with self.assertRaises(PermissionError): self.prepare(route=old, proof=proof, direct=False)

    def test_pending_retired_generation_is_reconciled_from_hashes_then_cleared(self):
        queues = SpeakerQueues(self.s, self.auth, 'alexa-sonos', now=lambda: self.clock)
        self.route['queue'] = queues.create({'id': self.uid, 'family': self.route['family']}, [1],
            label='Retired selection', request='retired', content_id='retired')
        self.prepare()
        old = dict(self.route)
        uri = 'https://music.example.com/old?grant=not-persisted'
        self.pool.begin(old, 'AddURI', [], [uri], old['update'])
        physical = self.receiver.queues[old['native']]
        physical.update(items=[uri], update=old['update'] + 1)
        # No base-queue FK exists: retired logical rows may already be gone.
        self.a.db.execute('DELETE FROM speaker_queues WHERE id=?', (old['queue'],))
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof = self.selected(other)
        newer = self.new_route(old)
        self.pool = self.restart()
        self.prepare(route=newer, proof=proof, direct=False)
        self.assertEqual(physical['items'], [])
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_lost_clear_is_read_back_without_repeating_the_mutation(self):
        self.prepare(); self.append(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof = self.selected(other)
        newer = self.new_route()
        self.receiver.lose = 'RemoveAllTracks'
        self.prepare(route=newer, proof=proof, direct=False)
        self.assertEqual(self.receiver.queues[newer['native']]['items'], [])
        self.assertEqual(sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls), 1)

    def test_lost_clear_and_failed_readback_reconcile_after_restart_without_repeating_clear(self):
        self.prepare(); self.append(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof, newer = self.selected(other), self.new_route()
        self.receiver.lose = 'RemoveAllTracks'; self.receiver.fail_after_clear = True
        with self.assertRaises(OSError): self.prepare(route=newer, proof=proof, direct=False)
        self.pool = self.restart()
        self.prepare(route=newer, proof=proof, direct=False)
        self.assertEqual(self.receiver.queues[newer['native']]['items'], [])
        self.assertEqual(sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls), 1)

    def test_confirm_requires_exact_journal_or_explicit_validated_acknowledgement(self):
        self.prepare()
        uri = 'https://music.example.com/next'
        self.pool.begin(self.route, 'AddURI', [], [uri], self.route['update'])
        with self.assertRaises(PermissionError): self.pool.confirm(self.route, [uri], 17)
        with self.assertRaises(PermissionError): self.pool.confirm(self.route, ['https://other.example.com/edited'], 2)
        self.pool.confirm(self.route, [uri], 17, acknowledged=True)
        with self.assertRaises(PermissionError): self.pool.begin(self.route, 'AddURI', [], [uri], 17)

    def test_account_freeze_wrong_family_and_revocation_block_slot_use(self):
        self.prepare()
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError): self.pool.confirm(self.route, [], self.route['update'])
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError): self.pool.confirm(dict(self.route, uid=self.other), [], self.route['update'])
        NativeSessions(self.a).revoke(self.uid, self.route['family'])
        with self.assertRaises(PermissionError): self.pool.confirm(self.route, [], self.route['update'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slots').fetchone()[0], 0)
        self.assertEqual(len(self.receiver.queues), 2)

    def test_check_is_pure_sql_and_requires_all_returned_identity_fields(self):
        self.prepare()
        calls, changes = len(self.receiver.calls), self.a.db.total_changes
        self.pool.check(self.route)
        self.assertEqual(len(self.receiver.calls), calls)
        self.assertEqual(self.a.db.total_changes, changes)
        for key, value in (('slot', 1), ('native', 0), ('owner', 'foreign-owner'), ('context', 'foreign-context')):
            with self.subTest(key=key), self.assertRaises(PermissionError):
                self.pool.check(dict(self.route, **{key: value}))

    def test_invalid_or_oversized_browse_never_authorizes_slot_clear(self):
        self.prepare()
        for raw in ('<!DOCTYPE x><DIDL-Lite/>', '<!ENTITY x "private"><DIDL-Lite/>',
                    '<DIDL-Lite/>\x00', '<broken', 'x' * 131073,
                    '<DIDL-Lite><item><res>https://other.example.com/unknown</res></item></DIDL-Lite>'):
            self.receiver.browse_extra = {'Result': raw}
            with self.subTest(raw=raw[:40]), self.assertRaises(PermissionError): self.prepare()
        self.receiver.browse_extra = {'Result': '<DIDL-Lite/>', 'TotalMatches': '11', 'NumberReturned': '11'}
        with self.assertRaises(PermissionError): self.prepare()
        self.assertFalse(any(action == 'RemoveAllTracks' for action, _ in self.receiver.calls))

    def test_journal_rejects_nonappend_add_and_noncontiguous_removal(self):
        self.prepare()
        with self.assertRaises(ValueError):
            self.pool.begin(self.route, 'AddURI', [], ['https://x.example/one', 'https://x.example/two'], self.route['update'])
        with self.assertRaises(ValueError):
            self.pool.begin(self.route, 'RemoveTrackRange', ['https://x.example/one'],
                            ['https://x.example/two'], self.route['update'])

    def step_candidate(self, route=None, *, direct=True, proof=None, restart=False, target_slot=None):
        route = self.route if route is None else route
        proof = self.proof if proof is None else proof
        for _ in range(30):
            if restart:
                self.pool = self.restart()
            before, started = len(self.receiver.calls), self.receiver.elapsed
            self.receiver.deadline = started + 3
            result = self.pool.prepare_step(route, proof, direct=direct, fresh_intent=True, target_slot=target_slot)
            self.assertLessEqual(self.receiver.elapsed - started, 3)
            self.assertLessEqual(len(self.receiver.calls) - before, 2)
            if result is not None:
                route.update(result)
                return result
        self.fail('Candidate preparation did not complete within bounded fake steps.')

    def selected_proof(self, route):
        physical = self.receiver.queues[route['native']]
        self.receiver.source = 'x-rincon-queue:' + COORDINATOR + '#' + str(route['native'])
        self.receiver.uri = physical['items'][0]
        return {'source': self.receiver.source, 'uri': self.receiver.uri, 'state': 'STOPPED', 'track': 1,
                'queue_fence': {'native': route['native'], 'owner': route['owner'], 'context': route['context'],
                    'update': physical['update'], 'digests': [hashlib.sha256(uri.encode()).hexdigest() for uri in physical['items']]}}

    def authorize(self, route, proof=None, *, runtime=None, request='fresh-slot-test'):
        proof = self.selected_proof(route) if proof is None else proof
        route.update(mode='preparing', intent={'phase': 'selected', 'occurrence': route['current']})
        route['preparation'].update(phase='initial-spare', selected_runtime=runtime or self.runtime,
            runtime=runtime or self.runtime, request=request, authorized_until=self.clock + 30)
        self.persist(route)
        self.last_authorized = self.pool.authorize_initial_spare(route, proof, request=request, until=self.clock + 30,
                                                               runtime=runtime or self.runtime)
        return proof

    def step_spare(self, route=None, *, direct=True, proof=None, restart=False, initial=None, runtime=None,
                   fresh_intent=True):
        route = self.route if route is None else route
        proof = self.proof if proof is None else proof
        converted = direct if initial is None else False
        if converted:
            saved = (self.receiver.source, self.receiver.uri, json.loads(json.dumps(route['intent'])),
                     json.loads(json.dumps(route['preparation'])))
            proof = self.authorize(route)
            direct, initial = False, True
        initial = False if initial is None else initial
        for _ in range(30):
            if restart:
                self.pool = self.restart()
            before, started = len(self.receiver.calls), self.receiver.elapsed
            self.receiver.deadline = started + 3
            result = self.pool.ensure_spare_step(route, proof, direct=direct, fresh_intent=fresh_intent,
                                                 initial=initial, runtime=runtime or self.runtime)
            self.assertLessEqual(self.receiver.elapsed - started, 3)
            self.assertLessEqual(len(self.receiver.calls) - before, 3)
            if result is True:
                if converted:
                    self.receiver.source, self.receiver.uri, route['intent'], route['preparation'] = saved
                    self.persist(route)
                return
        self.fail('Spare preparation did not complete within bounded fake steps.')

    def test_slow_incremental_preparation_survives_restart_and_never_creates_two_empty_queues(self):
        self.receiver.latency, self.receiver.read_latency, self.receiver.gc_empty = 0.05, 0.15, True
        self.step_candidate(restart=True)
        self.assertEqual(len(self.receiver.queues), 1)
        self.append(self.route)
        self.step_spare(restart=True)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertTrue(self.receiver.queues[self.route['native']]['items'])

    def test_incremental_lost_create_uses_attach_without_another_create(self):
        self.receiver.lose = 'CreateQueue'
        self.assertIsNone(self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True))
        self.pool = self.restart()
        self.step_candidate(restart=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_incremental_unapplied_create_never_retries(self):
        self.receiver.unapplied = 'CreateQueue'
        self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        for _ in range(3):
            self.pool = self.restart()
            with self.assertRaises(QueueActionRejected):
                self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_incremental_source_change_and_missing_fresh_intent_cannot_allocate(self):
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=False)
        self.assertEqual(self.receiver.calls, [])
        self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        self.receiver.source = 'https://other.example.com/changed'
        before = len(self.receiver.calls)
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        self.assertEqual(len(self.receiver.calls), before)

    def test_existing_ready_missing_handle_is_not_recreated_after_ambiguous_failure(self):
        self.prepare()
        with self.a.transaction():
            self.a.db.execute('UPDATE alexa_sonos_slots SET reservation=?', ('',))
        route = {key: value for key, value in self.route.items() if key not in ('native', 'slot', 'owner', 'context', 'update')}
        self.receiver.unapplied = 'AttachQueue'
        with self.assertRaises(QueueWriteUncertain):
            self.pool.prepare_step(route, self.proof, direct=True, fresh_intent=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(self.a.db.execute("SELECT count(*) FROM alexa_sonos_slots WHERE phase='absent'").fetchone()[0], 0)

    def test_dual_verified_absence_reuses_survivor_then_replaces_only_empty_spare(self):
        self.prepare()
        missing = self.route['native']
        with self.a.transaction():
            self.a.db.execute('UPDATE alexa_sonos_slots SET reservation=?', ('',))
        del self.receiver.queues[missing]
        claims = self.route['legacy_claims']
        self.route = self.new_route()
        self.route['legacy_claims'] = claims
        self.step_candidate(restart=True)
        self.assertNotEqual(self.route['native'], missing)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.append(self.route)
        self.step_spare(restart=True)
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()
        self.assertEqual(budget['attempts'], 3)
        self.assertEqual(json.loads(budget['retired'])[0]['native'], missing)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertFalse(any(values.get('QueueID') == missing and action != 'Browse' for action, values in self.receiver.calls))

    def test_spare_create_is_forbidden_from_selected_owned_source(self):
        self.step_candidate(); self.append(self.route)
        proof = self.selected(self.route['native'])
        with self.assertRaises(PermissionError):
            for _ in range(10):
                self.pool.ensure_spare_step(self.route, proof, direct=False, fresh_intent=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_missing_nonempty_or_reserved_handle_never_gets_absence_replacement(self):
        self.prepare(); self.append(self.route)
        missing = self.route['native']; del self.receiver.queues[missing]
        route = {key: value for key, value in self.route.items() if key not in ('native', 'slot', 'owner', 'context', 'update')}
        self.pool.prepare_step(route, self.proof, direct=True, fresh_intent=True)
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(route, self.proof, direct=True, fresh_intent=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_incremental_unapplied_clear_rearms_journal_before_guarded_retry_after_restart(self):
        self.prepare(); self.append(self.route)
        old = dict(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof, newer = self.selected(other), self.new_route()
        self.receiver.unapplied = 'RemoveAllTracks'
        self.step_candidate(route=newer, proof=proof, direct=False, restart=True)
        self.assertEqual(self.receiver.queues[old['native']]['items'], [])
        self.assertEqual(sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls), 2)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertIsNone(self.a.db.execute('SELECT pending FROM alexa_sonos_slots WHERE native=?', (old['native'],)).fetchone()[0])

    def test_incremental_lost_applied_clear_is_reconciled_without_retry_after_restart(self):
        self.prepare(); self.append(self.route)
        other = self.a.db.execute('SELECT native FROM alexa_sonos_slots WHERE slot=1').fetchone()[0]
        proof, newer = self.selected(other), self.new_route()
        self.receiver.lose = 'RemoveAllTracks'
        self.step_candidate(route=newer, proof=proof, direct=False, restart=True)
        self.assertEqual(self.receiver.queues[newer['native']]['items'], [])
        self.assertEqual(sum(action == 'RemoveAllTracks' for action, _ in self.receiver.calls), 1)

    def test_cancelled_empty_reservation_can_be_released_and_absent_handle_replaced(self):
        self.step_candidate()
        old = dict(self.route, mode='detached')
        calls = len(self.receiver.calls)
        self.pool.release_empty(old, self.proof)
        self.assertEqual(len(self.receiver.calls), calls)
        with self.assertRaises(PermissionError): self.pool.check(old)
        # A receiver/external actor can collect the cancelled empty queue. Its
        # two-rejection proof permits replacement on a fresh intent, without
        # production allocating a second unselected candidate to cause GC.
        del self.receiver.queues[old['native']]
        newer = self.new_route(old)
        newer.update(legacy_claims=old['legacy_claims']); newer.pop('mode', None)
        self.step_candidate(route=newer, restart=True)
        self.append(newer)
        self.step_spare(route=newer, restart=True)
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()
        self.assertEqual(budget['attempts'], 3)
        self.assertEqual(json.loads(budget['retired'])[0]['native'], old['native'])
        self.assertEqual(len(self.receiver.queues), 2)

    def test_release_empty_requires_detachment_source_and_exact_reservation(self):
        self.step_candidate()
        old = dict(self.route, mode='detached')
        with self.assertRaises(PermissionError): self.pool.release_empty(self.route, self.proof)
        proof = self.selected(old['native'])
        with self.assertRaises(PermissionError): self.pool.release_empty(old, proof)
        self.receiver.source = self.receiver.uri = self.proof['source']
        with self.assertRaises(PermissionError): self.pool.release_empty(dict(old, queue=secrets.token_hex(16)), self.proof)
        self.receiver.source = 'https://other.example.com/changed'
        with self.assertRaises(PermissionError): self.pool.release_empty(old, self.proof)
        self.pool.check(old)

    def test_release_empty_never_releases_pending_or_nonempty_content(self):
        self.step_candidate()
        old = dict(self.route, mode='detached')
        self.pool.begin(self.route, 'AddURI', [], ['https://music.example.com/pending'], old['update'])
        with self.assertRaises(PermissionError): self.pool.release_empty(old, self.proof)
        self.pool.confirm(self.route, [], old['update'])
        self.append(self.route)
        with self.assertRaises(PermissionError): self.pool.release_empty(old, self.proof)
        self.pool.check(old)

    def test_explicit_incremental_target_cannot_clear_selected_or_foreign_source(self):
        self.prepare(); self.append(self.route)
        proof, newer = self.selected(self.route['native']), self.new_route()
        count = len(self.receiver.calls)
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(newer, proof, direct=False, target_slot=self.route['slot'], fresh_intent=True)
        self.receiver.source = 'x-rincon-queue:' + COORDINATOR + '#999'
        foreign = dict(proof, source=self.receiver.source)
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(newer, foreign, direct=False, target_slot=1 - self.route['slot'], fresh_intent=True)
        self.assertEqual(len(self.receiver.calls), count)

    def test_selected_first_spare_preserves_populated_primary_under_unselected_gc(self):
        self.receiver.gc_unselected = True
        self.step_candidate(); self.append(self.route); self.append(self.route, 'https://music.example.com/lookahead')
        primary = self.route['native']
        with self.assertRaises(PermissionError):
            self.step_spare(direct=True, initial=False)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        proof = self.authorize(self.route)
        self.step_spare(direct=False, initial=True, proof=proof, restart=True)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertEqual(len(self.receiver.queues[primary]['items']), 2)
        self.assertEqual(self.receiver.source, proof['source'])
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 1)

    def test_initial_ticket_wrong_runtime_or_no_fresh_intent_cannot_allocate_but_resume_can_renew(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        for runtime, fresh in (('c' * 32, True), (self.runtime, False)):
            with self.assertRaises(PermissionError):
                self.step_spare(direct=False, initial=True, proof=proof, runtime=runtime, fresh_intent=fresh)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 0)
        self.authorize(self.route, proof, request='fresh-resume', runtime='c' * 32)
        self.assertTrue(self.last_authorized)
        self.step_spare(direct=False, initial=True, proof=proof, runtime='c' * 32)
        self.authorize(self.route, proof, request='duplicate-resume', runtime='c' * 32)
        self.assertFalse(self.last_authorized)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_lost_initial_spare_create_is_spent_before_write_and_recovers_readonly_after_restart(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        self.receiver.lose = 'CreateQueue'
        for _ in range(10):
            self.pool.ensure_spare_step(self.route, proof, direct=False, initial=True,
                fresh_intent=True, runtime=self.runtime)
            if self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0]:
                break
        else:
            self.fail('Initial spare allocation was not reached.')
        self.pool = self.restart()
        self.step_spare(direct=False, initial=True, proof=proof, runtime='c' * 32,
                        fresh_intent=False, restart=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 2)

    def test_unapplied_initial_spare_create_never_retries_or_resets_spent_ticket(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        self.receiver.unapplied = 'CreateQueue'
        with self.assertRaises(QueueActionRejected):
            self.step_spare(direct=False, initial=True, proof=proof)
        self.authorize(self.route, proof, request='fresh-resume', runtime='c' * 32)
        self.assertFalse(self.last_authorized)
        self.pool = self.restart()
        with self.assertRaises(QueueActionRejected):
            self.step_spare(direct=False, initial=True, proof=proof, runtime='c' * 32)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 1)

    def test_selected_initial_capability_rejects_wrong_proof_expiry_source_and_revocation(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        for changed in (dict(proof, state='PLAYING'), dict(proof, track=0),
                        dict(proof, uri='https://other.example.com/foreign'),
                        dict(proof, queue_fence={**proof['queue_fence'], 'update': 999})):
            with self.assertRaises(PermissionError):
                self.pool.authorize_initial_spare(self.route, changed, request='fresh-slot-test',
                    until=self.clock + 30, runtime=self.runtime)
        self.clock += 31
        with self.assertRaises(PermissionError):
            self.step_spare(direct=False, initial=True, proof=proof)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.receiver.source = 'https://other.example.com/new-source'
        with self.assertRaises(PermissionError):
            self.pool.ensure_spare_step(self.route, proof, direct=False, initial=True,
                fresh_intent=True, runtime=self.runtime)
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError):
            self.pool.authorize_initial_spare(self.route, proof, request='frozen',
                until=self.clock + 30, runtime=self.runtime)

    def test_audited_populated_aborted_absence_funds_only_fourth_historical_allocation(self):
        self.prepare(); self.append(self.route); self.append(self.route, 'https://music.example.com/lookahead')
        aborted = dict(self.route, mode='detached')
        aborted['preparation'] = {**aborted['preparation'], 'phase': 'spare'}
        self.persist(aborted)
        calls, guards = len(self.receiver.calls), self.receiver.guards
        self.assertTrue(self.pool.record_aborted(aborted, self.proof))
        self.assertEqual((len(self.receiver.calls), self.receiver.guards), (calls, guards))
        missing = aborted['native']; del self.receiver.queues[missing]
        # Migration fixture: the earlier empty-handle retirement funded the
        # existing third historical allocation, just as the live 37/38/39 case.
        retired = [{'native': 99, 'owner': 'old-empty-owner', 'context': 'old-empty-context',
                    'hashes': [], 'logical': '', 'update': 1, 'attach': 718, 'browse': 701}]
        self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=3,retired=?', (json.dumps(retired),))
        newer = self.new_route(aborted); newer['legacy_claims'] = aborted['legacy_claims']
        self.step_candidate(route=newer, restart=True)
        self.append(newer); self.append(newer, 'https://music.example.com/new-lookahead')
        self.receiver.gc_unselected = True
        proof = self.authorize(newer)
        self.step_spare(route=newer, direct=False, initial=True, proof=proof, restart=True)
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()
        evidence = json.loads(budget['retired'])[-1]
        self.assertEqual(budget['attempts'], 4)
        self.assertEqual(evidence['native'], missing)
        self.assertEqual(evidence['kind'], 'unselected-aborted')
        self.assertEqual(evidence['aborted']['epoch'], aborted['epoch'])
        self.assertEqual(evidence['logical'], aborted['queue'])
        self.assertEqual(len(evidence['hashes']), 2)
        self.assertEqual(len(self.receiver.queues), 2)
        with self.a.transaction(), self.assertRaises(PermissionError): self.pool._allocation_attempt(newer)
        self.assertFalse(any(action != 'Browse' and values.get('QueueID') == missing
                             for action, values in self.receiver.calls))

    def test_aborted_audit_rejects_active_selected_changed_or_pending_generations(self):
        self.step_candidate(); self.append(self.route)
        old = json.loads(json.dumps(self.route)); old['mode'] = 'detached'
        self.persist(old)
        for key, value in (('mode', 'active'), ('epoch', secrets.token_hex(16))):
            changed = dict(old, **{key: value})
            self.persist(changed)
            with self.assertRaises(PermissionError): self.pool.record_aborted(old, self.proof)
        self.persist(old)
        selected = json.loads(json.dumps(old)); selected['preparation']['selected_runtime'] = self.runtime
        self.persist(selected)
        with self.assertRaises(PermissionError): self.pool.record_aborted(selected, self.proof)
        self.persist(old)
        with self.assertRaises(PermissionError):
            self.pool.record_aborted(old, dict(self.proof, uri='https://other.example.com/changed'))
        physical = self.receiver.queues[old['native']]
        self.pool.begin(old, 'AddURI', physical['items'], physical['items'] + ['https://music.example.com/pending'], old['update'])
        with self.assertRaises(PermissionError): self.pool.record_aborted(old, self.proof)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_aborts').fetchone()[0], 0)

    def test_initial_ticket_cannot_outlive_or_differ_from_durable_authenticated_intent(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        original = json.loads(json.dumps(self.route))
        for field, value in (('request', 'different-request'), ('runtime', 'c' * 32),
                             ('selected_runtime', 'c' * 32), ('authorized_until', self.clock + 1)):
            changed = json.loads(json.dumps(original)); changed['preparation'][field] = value
            self.persist(changed)
            with self.subTest(field=field), self.assertRaises(PermissionError):
                self.pool.authorize_initial_spare(original, proof, request='fresh-slot-test',
                    until=self.clock + 30, runtime=self.runtime)
        for field, value in (('pending', {'action': 'SetAVTransportURI'}), ('current', secrets.token_hex(16))):
            changed = json.loads(json.dumps(original)); changed[field] = value
            self.persist(changed)
            with self.subTest(field=field), self.assertRaises(PermissionError):
                self.pool.authorize_initial_spare(original, proof, request='fresh-slot-test',
                    until=self.clock + 30, runtime=self.runtime)
        self.persist(original)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 0)

    def test_authenticated_resume_rebinds_preselection_pause_without_retrying_lost_create(self):
        self.proof['state'] = 'PLAYING'
        self.route['preparation'].update(phase='slots', proof=dict(self.proof))
        self.persist(self.route)
        self.receiver.lose = 'CreateQueue'
        self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        old = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots WHERE slot=0').fetchone())
        self.assertEqual(old['phase'], 'creating')
        self.pool = self.restart()
        paused = dict(self.proof, state='PAUSED_PLAYBACK')
        self.route['preparation'].update(proof=paused, runtime='c' * 32, request='authenticated-resume',
                                          authorized_until=self.clock + 30)
        self.persist(self.route)
        calls = len(self.receiver.calls)
        self.assertTrue(self.pool.refresh_preparation_source(self.route, paused,
            request='authenticated-resume', runtime='c' * 32))
        self.assertEqual(len(self.receiver.calls), calls)
        refreshed = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slots WHERE slot=0').fetchone())
        self.assertEqual(refreshed, old)
        self.step_candidate(proof=paused, restart=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_resume_rebind_rejects_changed_source_generation_or_stale_intent(self):
        self.proof['state'] = 'PLAYING'
        self.route['preparation'].update(phase='slots', proof=dict(self.proof))
        self.persist(self.route)
        self.pool.prepare_step(self.route, self.proof, direct=True, fresh_intent=True)
        original = json.loads(json.dumps(self.route))
        paused = dict(self.proof, state='PAUSED_PLAYBACK')
        for field, value in (('runtime', 'd' * 32), ('request', 'different'), ('authorized_until', self.clock)):
            changed = json.loads(json.dumps(original)); changed['preparation'].update(proof=paused)
            changed['preparation'][field] = value
            self.persist(changed)
            with self.subTest(field=field), self.assertRaises(PermissionError):
                self.pool.refresh_preparation_source(original, paused, request='initial-slot-test', runtime=self.runtime)
        changed = json.loads(json.dumps(original))
        altered = dict(paused, source='https://other.example.com/source', uri='https://other.example.com/source')
        changed['preparation'].update(proof=altered)
        self.persist(changed)
        with self.assertRaises(PermissionError):
            self.pool.refresh_preparation_source(original, altered, request='initial-slot-test', runtime=self.runtime)
        changed['preparation']['proof'] = paused
        self.persist(changed)
        self.a.db.execute('UPDATE alexa_sonos_slots SET version=version+1 WHERE slot=0')
        with self.assertRaises(PermissionError):
            self.pool.refresh_preparation_source(original, paused, request='initial-slot-test', runtime=self.runtime)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_fresh_direct_candidate_cannot_allocate_over_a_surviving_unselected_handle(self):
        self.step_candidate(); self.append(self.route)
        newer = self.new_route(); newer['legacy_claims'] = self.route['legacy_claims']
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(newer, self.proof, direct=True, target_slot=1, fresh_intent=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(len(self.receiver.queues), 1)

    def test_initial_create_preguard_timeout_leaves_ticket_unspent_and_allocation_unattempted(self):
        self.step_candidate(); self.append(self.route)
        proof = self.authorize(self.route)
        for _ in range(2):
            self.pool.ensure_spare_step(self.route, proof, direct=False, initial=True,
                fresh_intent=True, runtime=self.runtime)
        fail_at = self.receiver.guards + 2
        def timeout(route, observed):
            self.receiver.guard(route, observed)
            if self.receiver.guards == fail_at:
                raise TimeoutError('The fake final preflight timed out.')
        self.pool.guard = timeout
        calls = len(self.receiver.calls)
        with self.assertRaises(TimeoutError):
            self.pool.ensure_spare_step(self.route, proof, direct=False, initial=True,
                fresh_intent=True, runtime=self.runtime)
        self.assertEqual(len(self.receiver.calls), calls)
        self.assertEqual(self.a.db.execute('SELECT spent FROM alexa_sonos_slot_tickets').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT phase FROM alexa_sonos_slots WHERE slot=1').fetchone()[0], 'new')
        self.assertEqual(self.a.db.execute('SELECT attempts FROM alexa_sonos_slot_budgets').fetchone()[0], 1)
        self.pool = self.restart()
        self.pool.ensure_spare_step(self.route, proof, direct=False, initial=True,
            fresh_intent=True, runtime=self.runtime)
        self.assertEqual(len(self.receiver.calls) - calls, 1, 'Create phase repeated primary Queue reads.')
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def preflight(self, *, route=None, proof=None, direct=True, fresh_intent=True):
        route = self.route if route is None else route
        proof = self.proof if proof is None else proof
        for _ in range(5):
            before = len(self.receiver.calls)
            result = self.pool.check_spare_step(route, proof, direct=direct, fresh_intent=fresh_intent)
            self.assertLessEqual(len(self.receiver.calls) - before, 1)
            if result is True:
                return
        self.fail('The bounded spare preflight did not complete.')

    def slot_state(self):
        return [dict(row) for row in self.a.db.execute('SELECT * FROM alexa_sonos_slots ORDER BY slot')]

    def test_preflight_rejects_inverse_missing_populated_unaudited_spare_without_mutations(self):
        self.prepare(); self.append(self.route)
        spare = self.pool._rows(self.route)[1]
        self.pool._save(self.route, spare, hashes=json.dumps([hashlib.sha256(b'known-old-item').hexdigest()]),
            update_id=7, reservation=secrets.token_hex(16), phase='absent')
        del self.receiver.queues[spare['native']]
        before = self.slot_state()
        budget = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone())
        calls, source = len(self.receiver.calls), self.receiver.source
        with self.assertRaises(PermissionError): self.preflight()
        self.assertEqual(self.slot_state(), before)
        self.assertEqual(dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()), budget)
        self.assertEqual(self.receiver.source, source)
        self.assertEqual({action for action, _ in self.receiver.calls[calls:]}, {'AttachQueue', 'Browse'})
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_aborts').fetchone()[0], 0)

    def test_preflight_new_spare_requires_fresh_direct_intent_and_does_not_spend_or_allocate(self):
        self.step_candidate(); self.append(self.route)
        before = self.slot_state()
        budget = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone())
        calls = len(self.receiver.calls)
        self.preflight()
        self.assertEqual(len(self.receiver.calls), calls)
        with self.assertRaises(PermissionError): self.preflight(fresh_intent=False)
        self.assertEqual(self.slot_state(), before)
        self.assertEqual(dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()), budget)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_tickets').fetchone()[0], 0)

    def test_preflight_licensed_missing_empty_spare_checks_hypothetical_room_without_retirement(self):
        self.prepare(); self.append(self.route)
        spare = self.pool._rows(self.route)[1]
        del self.receiver.queues[spare['native']]
        before = self.slot_state()
        budget = dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone())
        self.preflight()
        self.assertEqual(self.slot_state(), before)
        self.assertEqual(dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone()), budget)
        self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=4')
        with self.assertRaises(PermissionError): self.preflight()

    def test_preflight_existing_and_creating_spares_preserve_unconfirmed_journal_and_native(self):
        self.prepare(); self.append(self.route)
        spare = self.pool._rows(self.route)[1]
        uri = 'https://music.example.com/pending-spare'
        after = [hashlib.sha256(uri.encode()).hexdigest()]
        pending = {'logical': 'old-generation', 'action': 'AddURI', 'before': [], 'after': after, 'update': spare['update_id']}
        spare = self.pool._save(self.route, spare, pending=json.dumps(pending))
        physical = self.receiver.queues[spare['native']]
        physical.update(items=[uri], update=spare['update_id'] + 1)
        before = self.slot_state()
        self.preflight()
        self.assertEqual(self.slot_state(), before)
        physical.update(items=[], update=1)
        self.pool._save(self.route, spare, phase='creating', native=0, update_id=0, pending=None)
        self.a.db.execute('DELETE FROM alexa_sonos_slot_steps')
        before = self.slot_state()
        self.preflight(fresh_intent=False)
        self.assertEqual(self.slot_state(), before)
        self.assertEqual(self.pool._rows(self.route)[1]['native'], 0)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_preflight_owned_rotation_rejects_missing_replacement_and_expired_read_cache_rechecks(self):
        self.prepare(); self.append(self.route)
        self.preflight()
        spare = self.pool._rows(self.route)[1]
        self.clock += 4
        self.receiver.queues[spare['native']]['update'] += 1
        with self.assertRaises(PermissionError): self.preflight()
        self.receiver.queues[spare['native']]['update'] -= 1
        del self.receiver.queues[spare['native']]
        self.a.db.execute('DELETE FROM alexa_sonos_slot_steps')
        proof = self.selected_proof(self.route)
        with self.assertRaises(PermissionError): self.preflight(proof=proof, direct=False)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_authenticated_preflight_state_rebind_forces_reprobe_and_aborted_phase_is_auditable(self):
        self.prepare(); self.append(self.route)
        self.proof['state'] = 'PLAYING'
        self.preflight()
        paused = dict(self.proof, state='PAUSED_PLAYBACK')
        self.route['preparation'].update(phase='preflight-spare', proof=paused, runtime='c' * 32,
            request='fresh-preflight-resume', authorized_until=self.clock + 30)
        self.persist(self.route)
        calls = len(self.receiver.calls)
        self.assertTrue(self.pool.refresh_preparation_source(self.route, paused,
            request='fresh-preflight-resume', runtime='c' * 32))
        self.preflight(proof=paused)
        self.assertEqual(len(self.receiver.calls) - calls, 2)
        self.route['mode'] = 'detached'; self.persist(self.route)
        self.assertTrue(self.pool.record_aborted(self.route, paused))

    def test_fresh_resume_after_preflight_before_selection_rebinds_and_reprobes(self):
        self.prepare(); self.append(self.route)
        self.proof['state'] = 'PLAYING'; self.preflight()
        paused = dict(self.proof, state='PAUSED_PLAYBACK')
        self.route['preparation'].update(phase='select', proof=paused, runtime='c' * 32,
            request='resume-before-select', authorized_until=self.clock + 30)
        self.persist(self.route)
        self.assertTrue(self.pool.refresh_preparation_source(self.route, paused,
            request='resume-before-select', runtime='c' * 32))
        calls = len(self.receiver.calls)
        self.preflight(proof=paused)
        self.assertEqual(len(self.receiver.calls) - calls, 2)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)

    def test_resume_after_adds_before_first_preflight_discards_only_obsolete_candidate_read_progress(self):
        for phase in ('preflight-spare', 'select'):
            with self.subTest(phase=phase):
                if phase == 'select':
                    self.doCleanups(); self.setUp()
                self.proof['state'] = 'PLAYING'
                self.step_candidate(); self.append(self.route)
                old_step = self.a.db.execute('SELECT state FROM alexa_sonos_slot_steps').fetchone()[0]
                old = json.loads(old_step)
                self.assertEqual(old['kind'], 'candidate'); self.assertEqual(old['stage'], 'done')
                self.assertNotEqual(old['versions'], [row['version'] for row in self.pool._rows(self.route)])
                paused = dict(self.proof, state='PAUSED_PLAYBACK')
                self.route['preparation'].update(phase=phase, proof=paused, runtime='c' * 32,
                    request='fresh-before-first-preflight', authorized_until=self.clock + 30)
                self.persist(self.route)
                before, calls = self.slot_state(), len(self.receiver.calls)
                self.assertTrue(self.pool.refresh_preparation_source(self.route, paused,
                    request='fresh-before-first-preflight', runtime='c' * 32))
                self.assertEqual(self.slot_state(), before)
                self.assertEqual(len(self.receiver.calls), calls)
                new = json.loads(self.a.db.execute('SELECT state FROM alexa_sonos_slot_steps').fetchone()[0])
                self.assertEqual(new['kind'], 'preflight-spare'); self.assertEqual(new['stage'], 'attach')
                self.preflight(proof=paused)
                self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
