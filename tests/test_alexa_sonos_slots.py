"""Persistent one-handle ledger with fake allocation and no physical/network calls."""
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
        elif action == 'RemoveTrackRange':
            row = self.queues[values['QueueID']]
            if row['update'] != values['UpdateID']:
                raise PermissionError('The fake update changed.')
            start, count = values['StartingIndex'], values['NumberOfTracks']
            if not start or not count or start - 1 + count > len(row['items']):
                raise PermissionError('The fake one-based range changed.')
            del row['items'][start - 1:start - 1 + count]
            row['update'] = (row['update'] + 1) % 4294967296
            result = {'NewUpdateID': str(row['update'])}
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
        self.runtime = 'b' * 32
        self.receiver = Receiver()
        self.receiver.source = self.receiver.uri = item['url']
        self.proof = {'source': item['url'], 'uri': item['url'], 'state': 'PLAYING'}
        self.route = {'uid': self.uid, 'family': user['family'], 'device': claims['d'],
            'coordinator': COORDINATOR, 'queue': secrets.token_hex(16), 'legacy_claims': claims,
            'epoch': secrets.token_hex(16), 'mode': 'preparing', 'intent': {'phase': 'staging'},
            'pending': None, 'entries': [], 'preparation': {'phase': 'slots', 'proof': self.proof,
            'runtime': self.runtime, 'request': 'initial-slot-test', 'authorized_until': self.clock + 30}}
        self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_sonos_owned_routes(
            family TEXT,device TEXT,queue TEXT,coordinator TEXT,state TEXT,PRIMARY KEY(family,device))''')
        self.persist(self.route)
        self.pool = self.restart()

    def persist(self, route):
        self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_owned_routes VALUES(?,?,?,?,?)',
            (route['family'], route['device'], route['queue'], route['coordinator'], json.dumps(route)))

    def restart(self):
        return OwnedQueueSlots(self.a, rpc=self.receiver.call, guard=self.receiver.guard, now=lambda: self.clock)

    def prepare(self, route=None, proof=None, *, restart=False):
        route, proof = route or self.route, proof or self.proof
        for _ in range(12):
            if restart:
                self.pool = self.restart()
            calls = len(self.receiver.calls)
            result = self.pool.prepare_step(route, proof, direct=True, fresh_intent=True)
            self.assertLessEqual(len(self.receiver.calls) - calls, 1)
            if result is not None:
                route.update(result); self.persist(route)
                return result
        self.fail('The bounded fake handle preparation did not finish.')

    def newer(self):
        result = json.loads(json.dumps(self.route))
        for key in ('native', 'slot', 'owner', 'context', 'update'):
            result.pop(key, None)
        result.update(queue=secrets.token_hex(16), epoch=secrets.token_hex(16), mode='preparing', pending=None)
        result['preparation'] = {'phase': 'slots', 'proof': self.proof, 'runtime': self.runtime,
            'request': 'new-request', 'authorized_until': self.clock + 30}
        self.persist(result)
        return result

    def append(self, uri='https://music.example.com/owned?grant=private', route=None):
        route = route or self.route
        physical = self.receiver.queues[route['native']]
        before, update = list(physical['items']), physical['update']
        after = before + [uri]
        self.pool.begin(route, 'AddURI', before, after, update)
        physical.update(items=after, update=(update + 1) % 4294967296)
        route.update(self.pool.confirm(route, after, physical['update']))
        self.persist(route)
        return after

    def values(self, route, *, start=1, count=1):
        return {'QueueID': route['native'], 'UpdateID': route['update'],
                'StartingIndex': start, 'NumberOfTracks': count}

    def budget(self):
        return dict(self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets').fetchone())

    def test_one_allocation_reused_across_over_one_hundred_generations_without_clear(self):
        self.prepare()
        self.append()
        native = self.route['native']
        for _ in range(105):
            old = dict(self.route)
            self.route = self.newer()
            self.prepare()
            self.assertEqual(self.route['native'], native)
            self.assertEqual(len(self.pool.ledger(self.route)['hashes']), 1)
            with self.assertRaises(PermissionError): self.pool.check(old)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(len(self.receiver.queues), 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slots').fetchone()[0], 1)
        self.assertFalse(any(action in ('RemoveAllTracks', 'RemoveTrackRange') for action, _ in self.receiver.calls))
        stored = json.dumps([dict(row) for row in self.a.db.execute('SELECT * FROM alexa_sonos_slots')])
        self.assertNotIn('https://', stored); self.assertNotIn('private', stored)

    def test_slow_steps_release_budget_and_survive_restart(self):
        self.receiver.latency, self.receiver.read_latency = .05, .04
        self.prepare(restart=True)
        self.assertLess(self.receiver.elapsed, 3)
        self.assertEqual(self.budget()['attempts'], 1)

    def test_lost_create_recovers_by_attach_without_another_create(self):
        self.receiver.lose = 'CreateQueue'
        self.prepare(restart=True)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_lost_create_and_failed_readback_recover_after_restart(self):
        self.receiver.lose, self.receiver.fail_browse = 'CreateQueue', True
        with self.assertRaises(OSError): self.prepare()
        self.pool = self.restart(); self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_unapplied_create_never_retries(self):
        self.receiver.unapplied = 'CreateQueue'
        with self.assertRaises(QueueActionRejected): self.prepare()
        for _ in range(3):
            self.pool = self.restart()
            with self.assertRaises(QueueActionRejected): self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)
        self.assertEqual(self.budget()['attempts'], 1)

    def test_create_ack_is_saved_before_destructive_postguard(self):
        self.receiver.change = 'CreateQueue'
        with self.assertRaises(PermissionError): self.prepare()
        row = self.pool._rows(self.route)[0]
        self.assertEqual(row['phase'], 'creating'); self.assertEqual(row['native'], 100)
        self.receiver.source = self.receiver.uri = self.proof['uri']
        self.pool = self.restart(); self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_preguard_timeout_never_spends_allocation(self):
        original = self.receiver.guard
        def timeout(route, proof): raise TimeoutError('Fake source unavailable.')
        self.pool.guard = timeout
        with self.assertRaises(TimeoutError): self.prepare()
        self.assertEqual(self.receiver.calls, [])
        self.assertEqual(self.pool._rows(self.route), [])
        self.pool.guard = original; self.prepare()
        self.assertEqual(self.budget()['attempts'], 1)

    def test_missing_known_handle_never_replaced_even_with_fresh_play(self):
        self.prepare(); self.receiver.queues.clear()
        self.route = self.newer()
        with self.assertRaises(QueueActionRejected): self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_unknown_initial_content_never_cleared_or_accepted(self):
        self.receiver.initial = ['https://other.example.com/unknown']
        with self.assertRaises(PermissionError): self.prepare()
        self.assertEqual(len(self.receiver.queues), 1)
        self.assertFalse(any(action.startswith('Remove') for action, _ in self.receiver.calls))

    def test_source_state_family_and_expired_intent_fence_preparation(self):
        for direct, fresh in ((False, True), (True, False)):
            with self.assertRaises(PermissionError): self.pool.prepare_step(self.route, self.proof, direct=direct, fresh_intent=fresh)
        changed = dict(self.proof, source='x-rincon-queue:' + COORDINATOR + '#1')
        with self.assertRaises(PermissionError): self.pool.prepare_step(self.route, changed, direct=True)
        expired = json.loads(json.dumps(self.route)); expired['preparation']['authorized_until'] = self.clock
        self.persist(expired)
        with self.assertRaises(PermissionError): self.pool.prepare_step(expired, self.proof, direct=True)
        self.assertEqual(self.receiver.calls, [])

    def cloud_proof(self):
        self.proof = dict(self.proof, source='x-rincon-queue:' + COORDINATOR + '#43', track=1,
            cloud_source={'coordinator': COORDINATOR, 'native': 43, 'context_sha256': 'c' * 64})
        self.receiver.source = self.proof['source']
        self.route['preparation']['proof'] = self.proof
        self.persist(self.route)
        return self.proof

    def test_cloud_wrapper_uses_one_handle_without_claiming_its_external_queue(self):
        self.cloud_proof()
        self.prepare()
        self.assertEqual(self.route['native'], 100)
        self.assertEqual(self.budget()['attempts'], 1)
        self.assertTrue(all(values.get('QueueID') != 43 for _, values in self.receiver.calls))

    def test_cloud_context_or_ordinal_must_match_the_durable_intent_before_allocation(self):
        proof = self.cloud_proof()
        context = dict(proof, cloud_source=dict(proof['cloud_source'], context_sha256='d' * 64))
        for changed in (context, dict(proof, track=2)):
            with self.subTest(changed=changed), self.assertRaises(PermissionError):
                self.pool.prepare_step(self.route, changed, direct=True)
        self.assertEqual(self.receiver.calls, [])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_budgets').fetchone()[0], 0)

    def test_expired_cloud_intent_cannot_allocate_a_handle(self):
        proof = self.cloud_proof()
        self.route['preparation']['authorized_until'] = self.clock
        self.persist(self.route)
        with self.assertRaises(PermissionError):
            self.pool.prepare_step(self.route, proof, direct=True)
        self.assertEqual(self.receiver.calls, [])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_budgets').fetchone()[0], 0)

    def test_explicit_resume_cannot_rebind_a_different_cloud_context_or_ordinal(self):
        proof = self.cloud_proof()
        self.pool.prepare_step(self.route, proof, direct=True)
        calls = list(self.receiver.calls)
        for changed in (dict(proof, track=2),
                        dict(proof, cloud_source=dict(proof['cloud_source'], context_sha256='d' * 64))):
            # A fresh authenticated Resume may rebind transport state only.
            # Changing its durable wrapper cannot turn it into a new source.
            self.route['preparation']['proof'] = changed
            self.persist(self.route)
            with self.subTest(changed=changed), self.assertRaises(PermissionError):
                self.pool.refresh_preparation_source(self.route, changed,
                    request=self.route['preparation']['request'], runtime=self.runtime)
        self.assertEqual(self.receiver.calls, calls)
        self.assertEqual(self.budget()['attempts'], 1)

    def test_explicit_resume_can_rebind_only_the_same_cloud_occurrence_transport_state(self):
        proof = self.cloud_proof()
        self.pool.prepare_step(self.route, proof, direct=True)
        changed = dict(proof, state='PAUSED_PLAYBACK')
        self.route['preparation']['proof'] = changed
        self.persist(self.route)
        self.assertTrue(self.pool.refresh_preparation_source(self.route, changed,
            request=self.route['preparation']['request'], runtime=self.runtime))
        self.assertEqual(self.budget()['attempts'], 1)

    def test_wrong_owner_context_content_update_and_foreign_edit_never_transfer(self):
        self.prepare(); self.append()
        original = json.loads(json.dumps(self.receiver.queues))
        for key, value in (('context', 'wrong'), ('items', ['https://other.example.com/changed']), ('update', 99)):
            self.receiver.queues = {int(q): dict(row) for q, row in original.items()}
            self.receiver.queues[self.route['native']][key] = value
            newer = self.newer()
            with self.assertRaises(PermissionError): self.prepare(newer)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_ledger_is_pure_sql_and_old_generation_loses_media_permission(self):
        self.prepare(); self.append()
        calls = len(self.receiver.calls)
        ledger = self.pool.ledger(self.route)
        self.assertEqual(len(self.receiver.calls), calls)
        self.assertEqual(ledger['update'], self.route['update']); self.assertIsNone(ledger['pending'])
        old = dict(self.route); self.route = self.newer(); self.prepare()
        with self.assertRaises(PermissionError): self.pool.ledger(old)
        with self.assertRaises(PermissionError): self.pool.check(dict(self.route, native=0))

    def test_journal_exact_one_based_clear_head_and_tail_and_zero_denied(self):
        self.prepare(); self.append('https://music.example.com/a'); self.append('https://music.example.com/b')
        before = list(self.receiver.queues[self.route['native']]['items'])
        with self.assertRaises(ValueError): self.pool.begin(self.route, 'RemoveTrackRange', before, before[1:], self.route['update'], values=self.values(self.route, start=0))
        with self.assertRaises(ValueError): self.pool.begin(self.route, 'RemoveTrackRange', before, before[:1], self.route['update'], values=self.values(self.route, start=1))
        values = self.values(self.route, start=2)
        self.pool.begin(self.route, 'RemoveTrackRange', before, before[:1], self.route['update'], values=values)
        result = self.receiver.call(self.route, 'RemoveTrackRange', values, queue=True)
        self.route.update(self.pool.confirm(self.route, before[:1], int(result['NewUpdateID'])))
        values = self.values(self.route)
        self.pool.begin(self.route, 'RemoveTrackRange', before[:1], [], self.route['update'], values=values)
        result = self.receiver.call(self.route, 'RemoveTrackRange', values, queue=True)
        self.pool.confirm(self.route, [], int(result['NewUpdateID']))
        self.assertEqual(self.receiver.queues[self.route['native']]['items'], [])

    def test_journal_lost_clear_reconciles_without_repeating_mutation(self):
        self.prepare(); before = self.append()
        values = self.values(self.route)
        self.pool.begin(self.route, 'RemoveTrackRange', before, [], self.route['update'], values=values)
        self.receiver.lose = 'RemoveTrackRange'
        with self.assertRaises(QueueWriteUncertain): self.receiver.call(self.route, 'RemoveTrackRange', values, queue=True)
        self.pool = self.restart()
        physical = self.receiver.queues[self.route['native']]
        self.pool.confirm(self.route, physical['items'], physical['update'])
        self.assertEqual(sum(action == 'RemoveTrackRange' for action, _ in self.receiver.calls), 1)

    def test_journal_unapplied_clear_and_acknowledged_nonincrement_update(self):
        self.prepare(); before = self.append()
        self.pool.begin(self.route, 'RemoveTrackRange', before, [], self.route['update'], values=self.values(self.route))
        self.pool = self.restart(); self.pool.confirm(self.route, before, self.route['update'])
        self.assertIsNone(self.pool.ledger(self.route)['pending'])
        self.pool.begin(self.route, 'RemoveTrackRange', before, [], self.route['update'], values=self.values(self.route))
        with self.assertRaises(PermissionError): self.pool.confirm(self.route, [], 57)
        self.pool.confirm(self.route, [], 57, acknowledged=True)
        self.assertEqual(self.pool.ledger(self.route)['update'], 57)

    def replacement(self):
        self.prepare(); before = self.append()
        previous = json.loads(json.dumps(self.route))
        newer = self.newer()
        newer.update({key: previous[key] for key in ('slot', 'native', 'owner', 'context', 'update')})
        newer['preparation'].update(phase='clear', irreversible=True, previous=previous, before_uris=before)
        self.persist(newer)
        return previous, newer

    def test_rebind_is_sql_only_idempotent_and_requires_irreversible_previous_snapshot(self):
        old, newer = self.replacement()
        calls = len(self.receiver.calls)
        self.pool.rebind(newer, old); self.pool.rebind(newer, old)
        self.assertEqual(len(self.receiver.calls), calls)
        self.pool.check(newer)
        with self.assertRaises(PermissionError): self.pool.check(old)
        self.assertEqual(self.pool.ledger(newer)['hashes'], [hashlib.sha256(newer['preparation']['before_uris'][0].encode()).hexdigest()])

    def test_rebind_rejects_stale_boundary_hash_epoch_owner_and_pending(self):
        old, newer = self.replacement()
        for change in ('irreversible', 'phase', 'before_uris', 'previous'):
            bad = json.loads(json.dumps(newer))
            bad['preparation'][change] = {'irreversible': False, 'phase': 'items', 'before_uris': [], 'previous': {}}[change]
            self.persist(bad)
            with self.assertRaises(PermissionError): self.pool.rebind(bad, old)
        self.persist(newer)
        with self.assertRaises(PermissionError): self.pool.rebind(dict(newer, epoch='f' * 32), old)
        with self.assertRaises(PermissionError): self.pool.rebind(newer, dict(old, owner='wrong'))
        self.pool.begin(old, 'AddURI', newer['preparation']['before_uris'], newer['preparation']['before_uris'] + ['https://music.example.com/b'], old['update'])
        with self.assertRaises(PermissionError): self.pool.rebind(newer, old)

    def migration(self, *, native_known=True):
        if not self.route.get('native'):
            self.prepare()
        if not self.pool.ledger(self.route)['hashes']:
            self.append()
        old = self.route
        old.update(mode='detached')
        old['preparation'].update(phase='initial-spare', selected_runtime=self.runtime)
        primary = self.pool._rows(old)[0]
        native, owner, context = 101, 'retained-owner', 'retained-context'
        self.a.db.execute('INSERT INTO alexa_sonos_slots(family,device,coordinator,slot,owner,context,native,phase) VALUES(?,?,?,?,?,?,?,?)',
            (*self.pool._key(old), 1, owner, context, native if native_known else 0, 'creating'))
        self.receiver.queues = {native: {'owner': owner, 'context': context, 'items': [], 'update': 1}}
        self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=4,retired=?',
                          (json.dumps([{'native': 98, 'kind': 'empty-unreserved'}, {'native': 99, 'kind': 'unselected-aborted'}]),))
        self.a.db.execute('INSERT INTO alexa_sonos_slot_tickets VALUES(?,?,?,?,?,?,?,?,?,?,?,?,1)',
            (*self.pool._key(old), old['queue'], old['epoch'], primary['slot'], primary['native'], primary['owner'],
             primary['context'], 'request-hash', self.clock + 30, self.runtime))
        self.persist(old); self.pool.preserve_migration(old)
        self.route = self.newer()
        return old, primary

    def test_exact_retained_migration_preserves_lost_selected_and_allocation_audit_zero_create(self):
        old, primary = self.migration()
        budget, calls = self.budget(), len(self.receiver.calls)
        self.prepare(restart=True)
        self.assertEqual(self.route['native'], 101)
        self.assertEqual(self.receiver.calls[calls:][0][0], 'AttachQueue')
        self.assertFalse(any(action == 'CreateQueue' for action, _ in self.receiver.calls[calls:]))
        self.assertEqual(self.budget(), budget)
        self.assertEqual(self.pool._rows(self.route)[0], primary)
        evidence = json.loads(self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_losses').fetchone()[0])
        self.assertEqual(evidence['kind'], 'lost-selected')
        self.assertEqual((evidence['attach'], evidence['browse']), (718, 701))
        self.assertEqual(evidence['selected']['hashes'], primary['hashes'])
        self.assertEqual(evidence['epoch'], old['epoch'])
        self.route = self.newer(); self.prepare(restart=True)
        self.assertEqual(self.route['native'], 101)
        self.assertEqual(self.budget(), budget)

    def test_retained_migration_unknown_ack_native_uses_exact_owner_lookup(self):
        self.migration(native_known=False)
        calls = len(self.receiver.calls); self.prepare(restart=True)
        self.assertEqual(self.route['native'], 101)
        self.assertFalse(any(action == 'CreateQueue' for action, _ in self.receiver.calls[calls:]))

    def test_migration_requires_dual_typed_faults_and_exact_empty_update(self):
        self.migration()
        original = self.receiver.call
        def ambiguous(route, action, values, *, queue):
            if action == 'AttachQueue': raise QueueWriteUncertain(action)
            return original(route, action, values, queue=queue)
        self.pool.rpc = ambiguous
        with self.assertRaises(QueueWriteUncertain): self.prepare()
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_slot_losses').fetchone()[0], 0)
        self.pool.rpc = original
        self.receiver.queues[101]['update'] = 2
        with self.assertRaises(PermissionError): self.prepare()
        self.assertEqual(self.budget()['attempts'], 4)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_migration_audit_cannot_be_inferred_from_selected_reservation_or_rewritten(self):
        self.prepare(); self.append()
        self.route['mode'] = 'detached'; self.persist(self.route)
        with self.assertRaises(PermissionError): self.pool.preserve_migration(self.route)
        old, _ = self.migration()
        self.persist(old)
        old['preparation']['selected_runtime'] = 'c' * 32
        self.persist(old)
        with self.assertRaises(PermissionError): self.pool.preserve_migration(old)

    def test_resume_rebinds_only_state_and_preserves_lost_create_journal(self):
        self.receiver.unapplied = 'CreateQueue'
        self.pool.prepare_step(self.route, self.proof, direct=True)
        row = self.pool._rows(self.route)[0]
        updated = dict(self.proof, state='PAUSED_PLAYBACK')
        self.route['preparation'].update(proof=updated, request='fresh-resume', runtime='c' * 32)
        self.persist(self.route)
        self.pool.refresh_preparation_source(self.route, updated, request='fresh-resume', runtime='c' * 32)
        self.assertEqual(self.pool._rows(self.route)[0], row)
        with self.assertRaises(QueueActionRejected): self.prepare(proof=updated)
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 1)

    def test_account_freeze_wrong_family_revocation_and_generation_fence_all_sql_use(self):
        self.prepare()
        with self.assertRaises(PermissionError): self.pool.check(dict(self.route, uid=self.other))
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError): self.pool.ledger(self.route)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        self.a.db.execute('DELETE FROM native_families WHERE id=?', (self.route['family'],))
        with self.assertRaises(PermissionError): self.pool.check(self.route)

    def test_malformed_oversized_or_unknown_browse_never_authorizes_handle(self):
        self.pool.prepare_step(self.route, self.proof, direct=True)
        self.pool.prepare_step(self.route, self.proof, direct=True)
        self.receiver.browse_extra = {'Result': '<!DOCTYPE foo [<!ENTITY x "bad">]><DIDL-Lite />'}
        with self.assertRaises(PermissionError): self.prepare()
        self.assertEqual(self.pool._rows(self.route)[0]['phase'], 'creating')
