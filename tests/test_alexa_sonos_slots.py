"""Persistent two-slot pool with fake allocation and no physical/network calls."""
import json
import secrets
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as ET
from app.alexa_sonos_slots import OwnedQueueSlots
from app.alexa_sonos_queue_client import QueueWriteUncertain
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

    def guard(self, route, proof):
        self.guards += 1
        if self.source != proof['source'] or self.uri != proof['uri']:
            raise PermissionError('The fake source changed.')

    def call(self, route, action, values, *, queue):
        assert queue is True
        self.calls.append((action, dict(values)))
        if self.unapplied == action:
            self.unapplied = None
            raise QueueWriteUncertain(action)
        if action == 'CreateQueue':
            assert values['QueuePolicy'] == ''
            native = max(self.queues, default=99) + 1
            self.queues[native] = {'owner': values['QueueOwnerID'], 'context': values['QueueOwnerContext'],
                                   'items': list(self.initial), 'update': 1}
            result = {'QueueID': str(native)}
        elif action == 'AttachQueue':
            matches = [(native, row) for native, row in self.queues.items() if row['owner'] == values['QueueOwnerID']]
            if len(matches) != 1:
                raise ValueError('The fake owner does not exist.')
            native, row = matches[0]
            result = {'QueueID': str(native), 'QueueOwnerContext': row['context']}
        elif action == 'Browse':
            if self.fail_browse:
                self.fail_browse = False
                raise OSError('Fake readback unavailable.')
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
                      'coordinator': COORDINATOR, 'queue': secrets.token_hex(16), 'legacy_claims': claims}
        self.receiver = Receiver()
        self.receiver.source = self.receiver.uri = item['url']
        self.proof = {'source': item['url'], 'uri': item['url']}
        self.pool = self.restart()

    def restart(self):
        return OwnedQueueSlots(self.a, rpc=self.receiver.call, guard=self.receiver.guard, now=lambda: self.clock)

    def prepare(self, *, route=None, proof=None, direct=True):
        route = self.route if route is None else route
        selected = self.pool.prepare(route, self.proof if proof is None else proof, direct=direct)
        route.update(selected)
        return selected

    def selected(self, native):
        self.receiver.source = 'x-rincon-queue:' + COORDINATOR + '#' + str(native)
        self.receiver.uri = 'https://music.example.com/retained-current'
        return {'source': self.receiver.source, 'uri': self.receiver.uri}

    def new_route(self, old=None):
        old = self.route if old is None else old
        return {**{key: value for key, value in old.items()
                   if key not in ('slot', 'owner', 'context', 'native', 'update')},
                'queue': secrets.token_hex(16), 'legacy_claims': None}

    def append(self, route, uri='https://music.example.com/owned?grant=private'):
        row = self.receiver.queues[route['native']]
        before, update = list(row['items']), row['update']
        after = before + [uri]
        self.pool.begin(route, 'AddURI', before, after, update)
        row.update(items=after, update=(update + 1) % 4294967296)
        selected = self.pool.confirm(route, after, row['update'])
        route.update(selected)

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
        self.assertEqual(self.receiver.guards, 2 * len(self.receiver.calls) + 1)

    def test_lost_create_is_recovered_immediately_by_attach_without_create_retry(self):
        self.receiver.lose = 'CreateQueue'
        self.prepare()
        self.assertEqual(sum(action == 'CreateQueue' for action, _ in self.receiver.calls), 2)
        self.assertEqual(len(self.receiver.queues), 2)
        self.assertEqual(self.route['update'], 1)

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
