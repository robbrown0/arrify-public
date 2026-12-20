"""One persistent non-default Sonos queue per linked family/device/coordinator.

CreateQueue is never retried: even the same owner can allocate another physical
queue. Slots live for the linked family's lifetime; Sonos has no destroy action,
so revoking a family cannot reclaim its physical allocations.
"""
import hashlib
import json
import re
import secrets
import threading
import time
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as ET
from .alexa_sonos_queue_client import QueueWriteUncertain, QueueActionRejected

MAX_ITEMS = 10
MAX_ALLOCATIONS = 1
XML_LIMIT = 131072
HEX = re.compile(r'[a-f0-9]{32}')
COORDINATOR = re.compile(r'RINCON_[A-Fa-f0-9]{12,24}')


def _number(value, *, positive=False):
    if isinstance(value, str) and re.fullmatch(r'[0-9]{1,10}', value):
        value = int(value)
    if type(value) is not int or not 0 <= value <= 4294967295 or positive and value == 0:
        raise ValueError('Invalid Sonos slot number.')
    return value


def _hashes(uris):
    if (not isinstance(uris, list) or len(uris) > MAX_ITEMS
            or any(not isinstance(uri, str) or not 1 <= len(uri) <= 8192
                   or any(ord(char) < 32 for char in uri) for uri in uris)):
        raise ValueError('Invalid bounded Sonos slot content.')
    return [hashlib.sha256(uri.encode()).hexdigest() for uri in uris]


class OwnedQueueSlots:
    def __init__(self, accounts, *, rpc, guard, now=time.time):
        self.a, self.rpc, self.guard, self.now = accounts, rpc, guard, now
        self.lock, self.locks = threading.RLock(), {}
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS alexa_sonos_slots(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, slot INTEGER NOT NULL CHECK(slot IN (0,1)),
                owner TEXT NOT NULL UNIQUE, context TEXT NOT NULL UNIQUE,
                native INTEGER NOT NULL DEFAULT 0, phase TEXT NOT NULL DEFAULT 'new',
                hashes TEXT NOT NULL DEFAULT '[]', update_id INTEGER NOT NULL DEFAULT 0,
                reservation TEXT NOT NULL DEFAULT '', pending TEXT, version INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(family,device,coordinator,slot));
              CREATE UNIQUE INDEX IF NOT EXISTS alexa_sonos_slot_native ON alexa_sonos_slots(
                family,device,coordinator,native) WHERE native>0;
              CREATE UNIQUE INDEX IF NOT EXISTS alexa_sonos_slot_reservation ON alexa_sonos_slots(
                family,device,coordinator,reservation) WHERE reservation<>'';
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_steps(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, logical TEXT NOT NULL,
                kind TEXT NOT NULL, state TEXT NOT NULL, revision INTEGER NOT NULL,
                PRIMARY KEY(family,device,coordinator));
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_budgets(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, attempts INTEGER NOT NULL,
                retired TEXT NOT NULL, PRIMARY KEY(family,device,coordinator));
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_aborts(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, native INTEGER NOT NULL,
                evidence TEXT NOT NULL, PRIMARY KEY(family,device,coordinator,native));
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_tickets(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, logical TEXT NOT NULL,
                epoch TEXT NOT NULL, slot INTEGER NOT NULL, native INTEGER NOT NULL,
                owner TEXT NOT NULL, context TEXT NOT NULL, request TEXT NOT NULL,
                until REAL NOT NULL, runtime TEXT NOT NULL, spent INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(family,device,coordinator,logical));
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_migrations(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, evidence TEXT NOT NULL,
                PRIMARY KEY(family,device,coordinator));
              CREATE TABLE IF NOT EXISTS alexa_sonos_slot_losses(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, coordinator TEXT NOT NULL, native INTEGER NOT NULL,
                evidence TEXT NOT NULL, PRIMARY KEY(family,device,coordinator,native));
            ''')

    def _key(self, route):
        if (type(route.get('uid')) is not int or route['uid'] <= 0
                or not isinstance(route.get('family'), str) or not route['family']
                or not isinstance(route.get('device'), str) or not 1 <= len(route['device']) <= 2048
                or not isinstance(route.get('coordinator'), str) or not COORDINATOR.fullmatch(route['coordinator'])
                or not isinstance(route.get('queue'), str) or not HEX.fullmatch(route['queue'])):
            raise PermissionError('Invalid Sonos slot identity.')
        return route['family'], route['device'], route['coordinator']

    def _family(self, route):
        self._key(route)
        now = int(self.now())
        with self.a.lock:
            row = self.a.db.execute('''SELECT 1 FROM native_families f JOIN sessions s ON s.digest=f.anchor
                JOIN users u ON u.id=f.user_id WHERE f.id=? AND f.user_id=? AND s.kind='alexa-refresh'
                AND f.expires>? AND s.expires>? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (route['family'], route['uid'], now, now)).fetchone()
        if not row:
            raise PermissionError('The linked Sonos account is unavailable.')

    def _lock(self, route):
        key = self._key(route)
        with self.lock:
            return self.locks.setdefault(key, threading.RLock())

    def _rows(self, route):
        with self.a.lock:
            return [dict(row) for row in self.a.db.execute('''SELECT * FROM alexa_sonos_slots
                WHERE family=? AND device=? AND coordinator=? ORDER BY slot''', self._key(route))]

    def _save(self, route, row, **changes):
        allowed = {'native', 'phase', 'hashes', 'update_id', 'reservation', 'pending', 'owner', 'context'}
        if not changes or set(changes) - allowed:
            raise ValueError('Invalid Sonos slot state.')
        with self.a.transaction():
            self._family(route)
            found = self.a.db.execute('''SELECT * FROM alexa_sonos_slots
                WHERE family=? AND device=? AND coordinator=? AND slot=?''',
                (*self._key(route), row['slot'])).fetchone()
            if not found or found['version'] != row['version']:
                raise PermissionError('The Sonos slot reservation changed.')
            if changes.get('native', 0) and self.a.db.execute('''SELECT 1 FROM alexa_sonos_slots
                WHERE family=? AND device=? AND coordinator=? AND native=? AND slot<>?''',
                (*self._key(route), changes['native'], row['slot'])).fetchone():
                raise PermissionError('The Sonos slot identity is ambiguous.')
            names = list(changes)
            self.a.db.execute('UPDATE alexa_sonos_slots SET ' + ','.join(name + '=?' for name in names)
                + ',version=version+1 WHERE family=? AND device=? AND coordinator=? AND slot=? AND version=?',
                (*[changes[name] for name in names], *self._key(route), row['slot'], row['version']))
        return dict(row, **changes, version=row['version'] + 1)

    def _same(self, route, row):
        self._family(route)
        latest = next((item for item in self._rows(route) if item['slot'] == row['slot']), None)
        if not latest or latest['version'] != row['version']:
            raise PermissionError('The Sonos slot reservation changed.')

    def _call(self, route, proof, action, values, row):
        self._same(route, row)
        self.guard(route, proof)
        try:
            return self.rpc(route, action, values, queue=True)
        finally:
            self.guard(route, proof)
            self._same(route, row)

    def _browse(self, route, proof, row):
        reply = self._call(route, proof, 'Browse', {'QueueID': row['native'],
            'StartingIndex': 0, 'RequestedCount': MAX_ITEMS + 1}, row)
        total = _number(reply.get('TotalMatches'))
        count = _number(reply.get('NumberReturned'))
        raw = reply.get('Result', '')
        if (not isinstance(raw, str) or len(raw) > XML_LIMIT or '\x00' in raw
                or '<!DOCTYPE' in raw.upper() or '<!ENTITY' in raw.upper()
                or count != total or count > MAX_ITEMS):
            raise PermissionError('Invalid Sonos slot content.')
        try:
            tree = ET.fromstring(raw) if raw else ET.Element('DIDL-Lite')
            if tree.tag.rsplit('}', 1)[-1] != 'DIDL-Lite' or len(tree) != count:
                raise ValueError()
            uris = []
            for item in tree:
                resources = item.findall('{*}res')
                if item.tag.rsplit('}', 1)[-1] != 'item' or len(resources) != 1 or len(resources[0]):
                    raise ValueError()
                uris.append(resources[0].text or '')
            hashes = _hashes(uris)
        except (ValueError, ET.ParseError):
            raise PermissionError('Invalid Sonos slot content.') from None
        return hashes, _number(reply.get('UpdateID'))

    @staticmethod
    def _public(row):
        return {'slot': row['slot'], 'owner': row['owner'], 'context': row['context'],
                'native': row['native'], 'update': row['update_id']}

    def _reconcile(self, route, row, hashes, update, *, acknowledged=False):
        pending = json.loads(row['pending']) if row['pending'] else None
        if pending:
            if hashes == pending['after'] and (acknowledged or update == (pending['update'] + 1) % 4294967296
                    or type(pending.get('acknowledged_update')) is int and update == pending['acknowledged_update']):
                chosen = pending['after']
            elif hashes == pending['before'] and update == pending['update']:
                chosen = pending['before']
            else:
                raise PermissionError('The interrupted Sonos slot write is unconfirmed.')
            return self._save(route, row, hashes=json.dumps(chosen), update_id=update, pending=None)
        if hashes != json.loads(row['hashes']) or update != row['update_id']:
            raise PermissionError('The Sonos slot was edited.')
        return row

    def _direct(self, route, proof):
        uri = urlsplit(proof.get('source', ''))
        claims = route.get('legacy_claims')
        if (proof.get('source') != proof.get('uri') or uri.scheme != 'https' or uri.username is not None
                or uri.password is not None or uri.fragment or not uri.hostname
                or not re.fullmatch(r'/api/v1/alexa/audio/[1-9][0-9]*\.mp3', uri.path)
                or set(parse_qs(uri.query, keep_blank_values=True)) != {'grant'}
                or len(parse_qs(uri.query, keep_blank_values=True)['grant']) != 1
                or not parse_qs(uri.query, keep_blank_values=True)['grant'][0]
                or not isinstance(claims, dict) or claims.get('u') != route['uid']
                or claims.get('f') != route['family'] or claims.get('d') != route['device']):
            raise PermissionError('A fresh signed direct Alexa source is required.')

    def _reserved(self, route):
        self._family(route)
        rows = [row for row in self._rows(route) if row['reservation'] == route['queue'] and row['phase'] == 'ready']
        if len(rows) != 1:
            raise PermissionError('The Sonos slot reservation changed.')
        row = rows[0]
        if (row['native'] <= 0 or type(route.get('slot')) is not int or route['slot'] != row['slot']
                or type(route.get('native')) is not int or route['native'] != row['native']
                or route.get('owner') != row['owner'] or route.get('context') != row['context']):
            raise PermissionError('The Sonos slot reservation changed.')
        return row

    def check(self, route):
        """Pure SQL lease fence; acquire no pool/controller lock or network."""
        with self.a.lock:
            self._reserved(route)

    def _durable(self, route):
        self._family(route)
        found = self.a.db.execute('SELECT state FROM alexa_sonos_owned_routes WHERE family=? AND device=? AND queue=?',
                                 (route['family'], route['device'], route['queue'])).fetchone()
        current = json.loads(found['state']) if found else {}
        if (not current or current.get('epoch') != route.get('epoch')
                or not isinstance(route.get('epoch'), str) or not HEX.fullmatch(route['epoch'])
                or any(current.get(key) != route.get(key) for key in ('uid', 'family', 'device', 'coordinator'))):
            raise PermissionError('The durable Sonos generation changed.')
        return current

    def ledger(self, route):
        """Return the exact SQL ledger, without receiver reads or authorization."""
        with self.a.lock:
            row = self._reserved(route)
            return {'hashes': json.loads(row['hashes']), 'update': row['update_id'],
                    'pending': json.loads(row['pending']) if row['pending'] else None}

    def rebind(self, route, previous):
        """Transfer one handle only after the controller's irreversible fence.

        The controller proves the old selected queue STOPPED immediately before
        saving this boundary. This method performs no receiver operation.
        """
        with self._lock(route), self.a.transaction():
            current = self._durable(route)
            prep = current.get('preparation', {})
            if (not isinstance(previous, dict) or prep.get('previous') != previous
                    or prep.get('irreversible') is not True or prep.get('phase') != 'clear'
                    or current.get('pending') or previous.get('pending')
                    or current['queue'] == previous.get('queue')
                    or any(current.get(key) != previous.get(key)
                           for key in ('uid', 'family', 'device', 'coordinator', 'slot', 'native', 'owner', 'context'))
                    or not isinstance(previous.get('epoch'), str) or not HEX.fullmatch(previous['epoch'])):
                raise PermissionError('The irreversible Sonos replacement boundary changed.')
            self._key(previous)
            rows = self._rows(current)
            row = next((item for item in rows if item['slot'] == current.get('slot')), None)
            if (not row or row['phase'] != 'ready' or row['pending']
                    or any(row[key] != current.get(key) for key in ('native', 'owner', 'context'))
                    or row['reservation'] not in (previous['queue'], current['queue'])
                    or row['update_id'] != previous.get('update') or current.get('update') != row['update_id']):
                raise PermissionError('The previous Sonos reservation changed.')
            # The controller persists its full old URI readback before fencing.
            # Hash comparison keeps raw URLs out of this durable slot ledger.
            if _hashes(prep.get('before_uris')) != json.loads(row['hashes']):
                raise PermissionError('The previous Sonos content changed.')
            if row['reservation'] != current['queue']:
                self._save(current, row, reservation=current['queue'])
            return self._public(row)

    def begin(self, route, action, before_uris, after_uris, update, *, values=None):
        if action not in ('AddURI', 'RemoveTrackRange'):
            raise ValueError('Unsupported Sonos slot journal action.')
        before, after, update = _hashes(before_uris), _hashes(after_uris), _number(update)
        removed = len(before) - len(after)
        if (action == 'AddURI' and (len(after) != len(before) + 1 or after[:-1] != before)
                or action == 'RemoveTrackRange' and (removed <= 0 or not any(
                    before[:index] + before[index + removed:] == after for index in range(len(after) + 1)))):
            raise ValueError('Invalid Sonos slot journal transition.')
        if values is not None:
            if action != 'RemoveTrackRange' or not isinstance(values, dict) or set(values) != {
                    'QueueID', 'UpdateID', 'StartingIndex', 'NumberOfTracks'}:
                raise ValueError('Invalid Sonos removal parameters.')
            values = {key: _number(value) for key, value in values.items()}
            start, count = values['StartingIndex'], values['NumberOfTracks']
            if (not start or not count or start > len(before) or start - 1 + count > len(before)
                    or count != removed or before[:start - 1] + before[start - 1 + count:] != after
                    or values['QueueID'] != route.get('native') or values['UpdateID'] != update):
                raise ValueError('The one-based Sonos removal does not match its journal.')
        with self._lock(route):
            row = self._reserved(route)
            if row['pending'] or before != json.loads(row['hashes']) or update != row['update_id']:
                raise PermissionError('The Sonos slot journal changed.')
            pending = {'logical': route['queue'], 'action': action, 'before': before, 'after': after, 'update': update}
            if values is not None:
                pending['values'] = values
            self._save(route, row, pending=json.dumps(pending))

    def confirm(self, route, uris, update, *, acknowledged=False):
        if type(acknowledged) is not bool:
            raise ValueError('Invalid Sonos slot acknowledgement.')
        hashes, update = _hashes(uris), _number(update)
        with self._lock(route):
            row = self._reserved(route)
            pending = json.loads(row['pending']) if row['pending'] else None
            if pending and pending['logical'] != route['queue']:
                raise PermissionError('The Sonos slot reservation changed.')
            return self._public(self._reconcile(route, row, hashes, update, acknowledged=acknowledged))

    def release_empty(self, route, proof):
        """Cancel only an empty, inactive reservation; never clear a receiver."""
        with self._lock(route):
            if route.get('mode') != 'detached':
                raise PermissionError('Cancel the logical Sonos generation first.')
            row = self._reserved(route)
            if row['pending'] or json.loads(row['hashes']):
                raise PermissionError('Only an empty Sonos reservation may be released.')
            self._direct(route, proof)
            self.guard(route, proof)
            self._same(route, row)
            self.guard(route, proof)
            self._save(route, row, reservation='')

    def preserve_migration(self, oldroute):
        """Keep the exact failed selected-first legacy transition before deletion.

        This is an audit, not permission to create, retire, clear or use a handle.
        Its two old physical rows, spent ticket and historical budget stay intact.
        """
        with self._lock(oldroute), self.a.transaction():
            current = self._durable(oldroute)
            prep = current.get('preparation', {})
            selected = self._reserved(current)
            rows = self._rows(current)
            survivors = [row for row in rows if row['slot'] != selected['slot']]
            ticket = self.a.db.execute('SELECT * FROM alexa_sonos_slot_tickets WHERE family=? AND device=? AND coordinator=? AND logical=?',
                                      (*self._key(current), current['queue'])).fetchone()
            budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                      self._key(current)).fetchone()
            if (current.get('mode') != 'detached' or prep.get('phase') != 'initial-spare'
                    or not isinstance(prep.get('selected_runtime'), str) or not HEX.fullmatch(prep['selected_runtime'])
                    or selected['pending'] or not json.loads(selected['hashes'])
                    or selected['update_id'] != current.get('update') or len(survivors) != 1
                    or survivors[0]['phase'] != 'creating' or survivors[0]['pending']
                    or json.loads(survivors[0]['hashes']) or survivors[0]['reservation']
                    or not ticket or ticket['spent'] != 1 or ticket['epoch'] != current['epoch']
                    or any(ticket[key] != selected[key] for key in ('slot', 'native', 'owner', 'context'))
                    or not budget or budget['attempts'] != 4):
                raise PermissionError('The retained Sonos migration is not the exact audited failed transition.')
            evidence = {'kind': 'one-handle-v1', 'selected': selected, 'survivor': survivors[0],
                'logical': current['queue'], 'epoch': current['epoch'], 'runtime': prep['selected_runtime'],
                'attempts': budget['attempts'], 'retired': json.loads(budget['retired'])}
            found = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_migrations WHERE family=? AND device=? AND coordinator=?',
                                     self._key(current)).fetchone()
            if found and json.loads(found['evidence']) != evidence:
                raise PermissionError('The retained Sonos migration audit changed.')
            self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_slot_migrations VALUES(?,?,?,?)',
                              (*self._key(current), json.dumps(evidence)))
            return True

    def _fresh_direct(self, route, proof, fresh_intent):
        if not fresh_intent:
            raise PermissionError('A fresh signed direct Alexa intent is required.')
        self._direct(route, proof)
        current = self._durable(route)
        prep = current.get('preparation', {})
        if (current.get('mode') not in ('preparing', 'uncertain') or prep.get('phase') != 'slots'
                or not isinstance(prep.get('request'), str) or not 1 <= len(prep['request']) <= 512
                or not isinstance(prep.get('runtime'), str) or not HEX.fullmatch(prep['runtime'])
                or not self.now() < prep.get('authorized_until', 0) <= self.now() + 30):
            raise PermissionError('The durable direct Alexa intent is unavailable.')
        self.guard(route, proof)

    def _pool(self, route):
        with self.a.transaction():
            self._family(route)
            rows = self._rows(route)
            if not rows:
                self.a.db.execute('INSERT INTO alexa_sonos_slots(family,device,coordinator,slot,owner,context) VALUES(?,?,?,?,?,?)',
                    (*self._key(route), 0, 'arrify-alexa-slot-' + secrets.token_hex(16), secrets.token_urlsafe(24)))
                rows = self._rows(route)
            if len(rows) > 2:
                raise PermissionError('The Sonos handle ledger is ambiguous.')
            self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_slot_budgets VALUES(?,?,?,?,?)',
                (*self._key(route), sum(row['phase'] != 'new' for row in rows), '[]'))
            return rows

    @staticmethod
    def _fingerprint(proof):
        return [hashlib.sha256(str(proof.get(key, '')).encode()).hexdigest() for key in ('source', 'uri', 'state')]

    def _step_put(self, route, state):
        with self.a.transaction():
            self._family(route)
            old = self.a.db.execute('SELECT * FROM alexa_sonos_slot_steps WHERE family=? AND device=? AND coordinator=?',
                                    self._key(route)).fetchone()
            if (old['revision'] if old else None) != state['_revision']:
                raise PermissionError('The Sonos preparation generation changed.')
            state['versions'] = [row['version'] for row in self._rows(route)]
            revision = 0 if old is None else old['revision'] + 1
            stored = {key: value for key, value in state.items() if key != '_revision'}
            self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_slot_steps VALUES(?,?,?,?,?,?,?)',
                (*self._key(route), route['queue'], 'single', json.dumps(stored), revision))
            state['_revision'] = revision

    def _migration(self, route):
        found = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_migrations WHERE family=? AND device=? AND coordinator=?',
                                 self._key(route)).fetchone()
        return json.loads(found['evidence']) if found else None

    def _step_get(self, route, proof):
        rows = self._pool(route)
        found = self.a.db.execute('SELECT * FROM alexa_sonos_slot_steps WHERE family=? AND device=? AND coordinator=?',
                                 self._key(route)).fetchone()
        if found and found['logical'] == route['queue'] and found['kind'] == 'single':
            state = json.loads(found['state']); state['_revision'] = found['revision']
            if (state['fingerprint'] != self._fingerprint(proof)
                    or state['versions'] != [row['version'] for row in rows]):
                raise PermissionError('The Sonos preparation source or ledger changed.')
            return state
        migration = self._migration(route)
        candidates = [row for row in rows if row['phase'] != 'new']
        if migration:
            selected, survivor = migration['selected'], migration['survivor']
            loss = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_losses WHERE family=? AND device=? AND coordinator=? AND native=?',
                                    (*self._key(route), selected['native'])).fetchone()
            target = survivor['slot'] if loss else selected['slot']
            evidence = json.loads(loss['evidence']) if loss else None
            if evidence and (evidence.get('kind') != 'lost-selected' or evidence.get('selected') != selected
                    or evidence.get('logical') != migration['logical'] or evidence.get('epoch') != migration['epoch']
                    or evidence.get('runtime') != migration['runtime']
                    or evidence.get('attach') != 718 or evidence.get('browse') != 701):
                raise PermissionError('The selected historical Sonos loss audit changed.')
            completed = evidence.get('survivor_verified') if evidence else None
            if completed:
                actual = next((row for row in rows if row['slot'] == survivor['slot']), {})
                if any(completed.get(key) != actual.get(key) for key in ('slot', 'native', 'owner', 'context')):
                    raise PermissionError('The verified retained Sonos handle changed.')
                migration = None
        elif len(candidates) == 1:
            target = candidates[0]['slot']
        elif len(candidates) > 1:
            raise PermissionError('The historical Sonos handles require an exact migration audit.')
        else:
            target = rows[0]['slot']
        state = {'slot': target, 'stage': 'attach', 'fingerprint': self._fingerprint(proof),
                 'migration': bool(migration), '_revision': found['revision'] if found else None}
        self._step_put(route, state)
        return state

    def _step_row(self, route, state):
        rows = self._rows(route)
        if state['versions'] != [row['version'] for row in rows]:
            raise PermissionError('The Sonos preparation reservation changed.')
        row = next((row for row in rows if row['slot'] == state['slot']), None)
        if row is None:
            raise PermissionError('The Sonos handle disappeared from its ledger.')
        return row

    def _migration_row(self, route, row, key):
        migration = self._migration(route)
        if not migration or row != migration[key]:
            raise PermissionError('The immutable retained Sonos migration changed.')
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                   self._key(route)).fetchone()
        if not budget or budget['attempts'] != migration['attempts'] or json.loads(budget['retired']) != migration['retired']:
            raise PermissionError('The historical Sonos allocation audit changed.')
        return migration

    def prepare_step(self, route, proof, *, direct, fresh_intent=True):
        """Resolve one exact handle under fresh LEGACY proof, one RPC per step.

        A new family/device/coordinator pool gets one lifetime Create attempt.
        Existing/ambiguous/missing handles are never replaced. Known contents
        remain intact: clearing belongs to the controller's explicit journal.
        """
        if direct is not True or type(fresh_intent) is not bool or not isinstance(proof, dict):
            raise PermissionError('Only a fresh legacy direct source may prepare a Sonos handle.')
        with self._lock(route):
            self._fresh_direct(route, proof, fresh_intent)
            state = self._step_get(route, proof)
            row = self._step_row(route, state)
            if state['stage'] == 'done':
                return self._public(self._reserved(route))
            if row['phase'] == 'new':
                # Historical rows and attempts can never fund a second Create.
                self._same(route, row)
                self.guard(route, proof)
                with self.a.transaction():
                    self._fresh_direct(route, proof, fresh_intent)
                    budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                               self._key(route)).fetchone()
                    if budget['attempts'] != 0 or any(other['phase'] != 'new' for other in self._rows(route)):
                        raise PermissionError('This Sonos pool has already spent its one allocation.')
                    row = self._save(route, row, phase='creating')
                    self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=attempts+1 WHERE family=? AND device=? AND coordinator=?',
                                      self._key(route))
                    state['stage'] = 'attach'; self._step_put(route, state)
                try:
                    try:
                        reply = self.rpc(route, 'CreateQueue', {'QueueOwnerID': row['owner'],
                            'QueueOwnerContext': row['context'], 'QueuePolicy': ''}, queue=True)
                    except QueueWriteUncertain:
                        return None
                    # Preserve the receiver's exact acknowledgement even if its
                    # side effect makes the following source guard fail.
                    with self.a.transaction():
                        row = self._save(route, row, native=_number(reply.get('QueueID'), positive=True))
                        self._step_put(route, state)
                finally:
                    self.guard(route, proof)
                    self._same(route, row)
                return None
            if state['stage'] == 'attach':
                try:
                    reply = self._call(route, proof, 'AttachQueue', {'QueueOwnerID': row['owner']}, row)
                except QueueActionRejected as error:
                    if (error.action != 'AttachQueue' or error.code != 718 or not state['migration']
                            or row['phase'] != 'ready'):
                        raise
                    self._migration_row(route, row, 'selected')
                    state['stage'] = 'lost-browse'; self._step_put(route, state)
                    return None
                native = _number(reply.get('QueueID'), positive=True)
                if reply.get('QueueOwnerContext') != row['context'] or row['native'] not in (0, native):
                    raise PermissionError('The Sonos handle owner changed.')
                if state['migration']:
                    migration = self._migration(route)
                    if row['slot'] == migration['selected']['slot']:
                        raise PermissionError('The selected historical Sonos handle unexpectedly remains live.')
                    self._migration_row(route, row, 'survivor')
                with self.a.transaction():
                    state.update(stage='browse', observed_native=native); self._step_put(route, state)
                return None
            if state['stage'] == 'lost-browse':
                migration = self._migration_row(route, row, 'selected')
                try:
                    self._call(route, proof, 'Browse', {'QueueID': row['native'], 'StartingIndex': 0, 'RequestedCount': 1}, row)
                except QueueActionRejected as error:
                    if error.action != 'Browse' or error.code != 701:
                        raise
                    with self.a.transaction():
                        evidence = {'kind': 'lost-selected', 'selected': migration['selected'],
                            'logical': migration['logical'], 'epoch': migration['epoch'], 'runtime': migration['runtime'],
                            'attach': 718, 'browse': 701}
                        self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_slot_losses VALUES(?,?,?,?,?)',
                                          (*self._key(route), row['native'], json.dumps(evidence)))
                        state.update(slot=migration['survivor']['slot'], stage='attach')
                        self._step_put(route, state)
                    return None
                raise PermissionError('The selected historical Sonos loss is not jointly verified.')
            if state['stage'] == 'browse':
                observed = dict(row, native=state.get('observed_native', row['native']))
                hashes, update = self._browse(route, proof, observed)
                with self.a.transaction():
                    if state['migration']:
                        self._migration_row(route, row, 'survivor')
                        if hashes or update != 1:
                            raise PermissionError('The audited retained Sonos handle is not its exact empty generation.')
                    if row['phase'] == 'creating':
                        if hashes or row['pending']:
                            raise PermissionError('The unconfirmed Sonos allocation is not empty.')
                        row = self._save(route, row, native=observed['native'], phase='ready', hashes='[]', update_id=update)
                    elif row['phase'] == 'ready':
                        row = self._reconcile(route, row, hashes, update)
                    else:
                        raise PermissionError('The historical Sonos handle cannot be reused.')
                    if any(other['slot'] != row['slot'] and other['reservation'] == route['queue'] for other in self._rows(route)):
                        raise PermissionError('The logical generation owns another physical handle.')
                    row = self._save(route, row, reservation=route['queue'])
                    if state['migration']:
                        migration = self._migration(route)
                        found = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_losses WHERE family=? AND device=? AND coordinator=? AND native=?',
                                                  (*self._key(route), migration['selected']['native'])).fetchone()
                        if not found:
                            raise PermissionError('The selected Sonos loss audit is unavailable.')
                        evidence = json.loads(found['evidence'])
                        evidence['survivor_verified'] = self._public(row)
                        self.a.db.execute('UPDATE alexa_sonos_slot_losses SET evidence=? WHERE family=? AND device=? AND coordinator=? AND native=?',
                                          (json.dumps(evidence), *self._key(route), migration['selected']['native']))
                    state['stage'] = 'done'; self._step_put(route, state)
                return self._public(row)
            raise PermissionError('The Sonos handle preparation phase changed.')

    def refresh_preparation_source(self, route, proof, *, request, runtime):
        """Rebind only transport state after a durable authenticated Resume."""
        with self._lock(route), self.a.transaction():
            current = self._durable(route)
            prep = current.get('preparation', {})
            if (prep.get('phase') != 'slots' or prep.get('request') != request or prep.get('runtime') != runtime
                    or not isinstance(runtime, str) or not HEX.fullmatch(runtime)
                    or not self.now() < prep.get('authorized_until', 0) <= self.now() + 30
                    or any(prep.get('proof', {}).get(key) != proof.get(key) for key in ('source', 'uri', 'state'))):
                raise PermissionError('The durable speaker Resume intent changed.')
            self._direct(current, proof)
            found = self.a.db.execute('SELECT * FROM alexa_sonos_slot_steps WHERE family=? AND device=? AND coordinator=?',
                                      self._key(current)).fetchone()
            if not found or found['logical'] != current['queue'] or found['kind'] != 'single':
                return False
            state = json.loads(found['state']); state['_revision'] = found['revision']
            fingerprint = self._fingerprint(proof)
            if (state['fingerprint'][:2] != fingerprint[:2]
                    or state['versions'] != [row['version'] for row in self._rows(current)]):
                raise PermissionError('The interrupted speaker source or handle changed.')
            state['fingerprint'][2] = fingerprint[2]
            self._step_put(current, state)
            return True
