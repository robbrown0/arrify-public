"""Two persistent non-default Sonos queues per linked family/device/coordinator.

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
MAX_ALLOCATIONS = 4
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

    def _inspect(self, route, proof, row):
        reply = self._call(route, proof, 'AttachQueue', {'QueueOwnerID': row['owner']}, row)
        native = _number(reply.get('QueueID'), positive=True)
        if reply.get('QueueOwnerContext') != row['context'] or row['native'] not in (0, native):
            raise PermissionError('The Sonos slot owner changed.')
        if not row['native']:
            row = self._save(route, row, native=native)
        hashes, update = self._browse(route, proof, row)
        return row, hashes, update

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
        if (type(route.get('slot')) is not int or route['slot'] != row['slot']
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
                or not isinstance(route.get('epoch'), str) or not HEX.fullmatch(route['epoch'])):
            raise PermissionError('The durable Sonos generation changed.')
        return current

    def record_aborted(self, route, proof):
        """Audit a confirmed unselected preparation before its route is removed.

        This is SQL only. The controller supplies a just-observed exact source;
        retirement later still requires two independently parsed lookup faults.
        """
        if (not isinstance(proof, dict) or any(not isinstance(proof.get(key), str)
                or not 1 <= len(proof[key]) <= 8192 for key in ('source', 'uri'))):
            raise PermissionError('Invalid aborted Sonos source proof.')
        with self._lock(route), self.a.transaction():
            current = self._durable(route)
            prep = current.get('preparation', {})
            if (current.get('mode') != 'detached' or current.get('intent', {}).get('phase') != 'staging'
                    or prep.get('phase') not in ('slots', 'items', 'spare', 'preflight-spare', 'select')
                    or prep.get('selected_runtime') or current.get('pending')
                    or proof.get('source') != prep.get('proof', {}).get('source')
                    or proof.get('uri') != prep.get('proof', {}).get('uri')):
                raise PermissionError('Only an unselected aborted Sonos preparation may be retired.')
            row = self._reserved(current)
            if (row['pending'] or row['update_id'] != current.get('update')
                    or proof.get('source') == 'x-rincon-queue:' + current['coordinator'] + '#' + str(row['native'])):
                raise PermissionError('The aborted Sonos slot is not confirmed inactive.')
            evidence = {key: row[key] for key in ('native', 'owner', 'context', 'reservation', 'hashes', 'update_id')}
            evidence.update(epoch=current['epoch'], source=hashlib.sha256(str(proof.get('source', '')).encode()).hexdigest(),
                            uri=hashlib.sha256(str(proof.get('uri', '')).encode()).hexdigest())
            old = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_aborts WHERE family=? AND device=? AND coordinator=? AND native=?',
                                   (*self._key(current), row['native'])).fetchone()
            encoded = json.dumps(evidence, sort_keys=True)
            if old and old['evidence'] != encoded:
                raise PermissionError('The aborted Sonos evidence changed.')
            self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_slot_aborts VALUES(?,?,?,?,?)',
                              (*self._key(current), row['native'], encoded))
            return True

    def _selected(self, route, proof):
        if not isinstance(proof, dict):
            raise PermissionError('A confirmed selected stopped Sonos queue is required.')
        row = self._reserved(route)
        hashes = json.loads(row['hashes'])
        fence = proof.get('queue_fence', {}) if isinstance(proof, dict) else {}
        track = proof.get('track') if isinstance(proof, dict) else None
        if (not hashes or row['pending'] or proof.get('state') != 'STOPPED'
                or proof.get('source') != 'x-rincon-queue:' + route['coordinator'] + '#' + str(row['native'])
                or type(track) is not int or not 1 <= track <= len(hashes)
                or not isinstance(proof.get('uri'), str) or hashlib.sha256(proof['uri'].encode()).hexdigest() != hashes[track - 1]
                or any(fence.get(key) != row[key] for key in ('native', 'owner', 'context'))
                or fence.get('update') != row['update_id'] or fence.get('digests') != hashes):
            raise PermissionError('A confirmed selected stopped Sonos queue is required.')
        entries = route.get('entries', [])
        if (not isinstance(entries, list) or len(entries) != len(hashes)
                or not isinstance(entries[track - 1], dict)
                or entries[track - 1].get('occurrence') != route.get('current')
                or route.get('intent', {}).get('occurrence') != route.get('current')):
            raise PermissionError('The selected Sonos logical occurrence changed.')
        return row

    def authorize_initial_spare(self, route, proof, *, request, until, runtime):
        """Mint/renew one initial allocation ticket from an authenticated intent."""
        if (not isinstance(request, str) or not 1 <= len(request) <= 512
                or type(until) not in (int, float) or not self.now() < until <= self.now() + 30
                or not isinstance(runtime, str) or not HEX.fullmatch(runtime)):
            raise PermissionError('A fresh initial Sonos intent is required.')
        with self._lock(route), self.a.transaction():
            current = self._durable(route)
            prep = current.get('preparation', {})
            if (current.get('mode') not in ('preparing', 'uncertain')
                    or current.get('intent', {}).get('phase') != 'selected'
                    or prep.get('phase') != 'initial-spare'
                    or not isinstance(current.get('legacy_claims'), dict)
                    or prep.get('runtime') != runtime or prep.get('selected_runtime') != runtime
                    or prep.get('request') != request or until > prep.get('authorized_until', 0)
                    or current.get('pending') or prep.get('previous')):
                raise PermissionError('Only the initial selected Sonos handoff may allocate a spare.')
            row = self._selected(current, proof)
            found = self.a.db.execute('SELECT * FROM alexa_sonos_slot_tickets WHERE family=? AND device=? AND coordinator=? AND logical=?',
                                     (*self._key(current), current['queue'])).fetchone()
            if found and (found['epoch'] != current['epoch'] or any(found[key] != row[key]
                         for key in ('slot', 'native', 'owner', 'context'))):
                raise PermissionError('The initial Sonos allocation generation changed.')
            if found and found['spent']:
                return False
            self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_slot_tickets VALUES(?,?,?,?,?,?,?,?,?,?,?,?,0)',
                (*self._key(current), current['queue'], current['epoch'], row['slot'], row['native'], row['owner'],
                 row['context'], hashlib.sha256(request.encode()).hexdigest(), until, runtime))
            return True

    def refresh_preparation_source(self, route, proof, *, request, runtime):
        """Rebind transport state only after a durable authenticated Resume.

        Source/URI, generation, slot versions and the exact allocation/write
        stage stay unchanged. In particular a creating slot never becomes new.
        """
        if (not isinstance(proof, dict) or proof.get('state') not in
                ('PLAYING', 'PAUSED_PLAYBACK', 'STOPPED', 'TRANSITIONING')
                or not isinstance(runtime, str) or not HEX.fullmatch(runtime)
                or not isinstance(request, str) or not 1 <= len(request) <= 512):
            raise PermissionError('A fresh speaker Resume intent is required.')
        with self._lock(route), self.a.transaction():
            current = self._durable(route)
            prep = current.get('preparation', {})
            if (current.get('mode') not in ('preparing', 'uncertain')
                    or current.get('intent', {}).get('phase') != 'staging'
                    or prep.get('phase') not in ('slots', 'preflight-spare', 'select') or prep.get('selected_runtime')
                    or prep.get('runtime') != runtime or prep.get('request') != request
                    or not self.now() < prep.get('authorized_until', 0) <= self.now() + 30
                    or any(prep.get('proof', {}).get(key) != proof.get(key) for key in ('source', 'uri', 'state'))):
                raise PermissionError('The durable speaker Resume intent changed.')
            found = self.a.db.execute('SELECT * FROM alexa_sonos_slot_steps WHERE family=? AND device=? AND coordinator=?',
                                      self._key(current)).fetchone()
            if not found or found['logical'] != current['queue']:
                return False
            state = json.loads(found['state']); state['_revision'] = found['revision']
            fingerprint = [hashlib.sha256(str(proof.get(key, '')).encode()).hexdigest()
                           for key in ('source', 'uri', 'state')]
            expected = 'candidate' if prep['phase'] == 'slots' else 'preflight-spare'
            if expected == 'preflight-spare' and found['kind'] == 'candidate' and state.get('stage') == 'done':
                # The controller may have saved the preflight phase after its
                # confirmed Adds but before its first spare read. Candidate's
                # old versions deliberately predate those Adds; prove today's
                # complete primary instead and start new read-only progress.
                primary = self._reserved(current)
                if (state['fingerprint'][:2] != fingerprint[:2] or state['slot'] != primary['slot']
                        or primary['pending'] or current.get('pending') or not json.loads(primary['hashes'])
                        or primary['update_id'] != current.get('update')):
                    raise PermissionError('The confirmed speaker candidate changed before preflight.')
                state = {'kind': expected, 'target': 1 - primary['slot'], 'slot': 1 - primary['slot'],
                         'stage': 'attach', 'purpose': expected, 'direct': state['direct'],
                         'fingerprint': fingerprint, '_revision': found['revision']}
                self._step_put(current, state)
                return True
            if (found['kind'] != expected or state['fingerprint'][:2] != fingerprint[:2]
                    or state['versions'] != [row['version'] for row in self._rows(current)]):
                raise PermissionError('The interrupted speaker source or slot generation changed.')
            state['fingerprint'][2] = fingerprint[2]
            if expected == 'preflight-spare':
                state['stage'] = 'attach'
                state.pop('checked_at', None)
                state.pop('observed_native', None)
            self._step_put(current, state)
            return True

    def release_empty(self, route, proof):
        """Release only a cancelled, unselected, confirmed-empty reservation.

        The controller must durably detach the logical generation first. This
        never clears the receiver or releases an ambiguous/nonempty journal.
        """
        if route.get('mode') != 'detached' or not isinstance(proof, dict):
            raise PermissionError('Cancel the logical Sonos generation before releasing its slot.')
        with self._lock(route):
            row = self._reserved(route)
            if row['pending'] or json.loads(row['hashes']):
                raise PermissionError('Only a confirmed empty Sonos reservation may be released.')
            source = proof.get('source')
            if source == 'x-rincon-queue:' + route['coordinator'] + '#' + str(row['native']):
                raise PermissionError('The selected Sonos reservation cannot be released.')
            if source == proof.get('uri'):
                self._direct(route, proof)
            elif not any(source == 'x-rincon-queue:' + route['coordinator'] + '#' + str(other['native'])
                         and other['native'] > 0 and other['slot'] != row['slot'] for other in self._rows(route)):
                raise PermissionError('The cancelled Sonos source is outside this slot pair.')
            self.guard(route, proof)
            self.guard(route, proof)
            self._same(route, row)
            self._save(route, row, reservation='')

    def begin(self, route, action, before_uris, after_uris, update):
        if action not in ('AddURI', 'RemoveTrackRange'):
            raise ValueError('Unsupported Sonos slot journal action.')
        before, after, update = _hashes(before_uris), _hashes(after_uris), _number(update)
        removed = len(before) - len(after)
        if (action == 'AddURI' and (len(after) != len(before) + 1 or after[:-1] != before)
                or action == 'RemoveTrackRange' and (removed <= 0 or not any(
                    before[:index] + before[index + removed:] == after for index in range(len(after) + 1)))):
            raise ValueError('Invalid Sonos slot journal transition.')
        with self._lock(route):
            row = self._reserved(route)
            if row['pending'] or before != json.loads(row['hashes']) or update != row['update_id']:
                raise PermissionError('The Sonos slot journal changed.')
            pending = {'logical': route['queue'], 'action': action, 'before': before, 'after': after, 'update': update}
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

    def _step_pair(self, route, proof, direct):
        self._family(route)
        if direct:
            self._direct(route, proof)
        self.guard(route, proof)
        rows = self._rows(route)
        if not rows:
            if not direct:
                raise PermissionError('The Sonos slot pair has not been allocated.')
            with self.a.transaction():
                self._family(route)
                for slot in (0, 1):
                    self.a.db.execute('''INSERT OR IGNORE INTO alexa_sonos_slots(
                        family,device,coordinator,slot,owner,context) VALUES(?,?,?,?,?,?)''',
                        (*self._key(route), slot, 'arrify-alexa-slot-' + secrets.token_hex(16), secrets.token_urlsafe(24)))
            rows = self._rows(route)
        if len(rows) != 2:
            raise PermissionError('The Sonos slot pair is incomplete.')
        with self.a.transaction():
            # Existing installations predate this audit row. Every non-new
            # slot has already consumed its one initial allocation attempt.
            self.a.db.execute('''INSERT OR IGNORE INTO alexa_sonos_slot_budgets
                VALUES(?,?,?,?,?)''', (*self._key(route), sum(row['phase'] != 'new' for row in rows), '[]'))
        return rows

    def _allocation_attempt(self, route):
        self._family(route)
        rows = self._rows(route)
        self.a.db.execute('''INSERT OR IGNORE INTO alexa_sonos_slot_budgets VALUES(?,?,?,?,?)''',
            (*self._key(route), sum(row['phase'] != 'new' for row in rows), '[]'))
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                   self._key(route)).fetchone()
        if budget['attempts'] >= min(MAX_ALLOCATIONS, 2 + len(json.loads(budget['retired']))):
            raise PermissionError('No additional Sonos allocation is authorized.')
        self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET attempts=attempts+1 WHERE family=? AND device=? AND coordinator=?',
                          self._key(route))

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
                (*self._key(route), route['queue'], state['kind'], json.dumps(stored), revision))
            state['_revision'] = revision

    def _step_get(self, route, proof, direct, kind, target):
        rows = self._step_pair(route, proof, direct)
        if route.get('native', 0) or any(key in route for key in ('slot', 'owner', 'context')):
            self._reserved(route)
        fingerprint = [hashlib.sha256(str(proof.get(key, '')).encode()).hexdigest() for key in ('source', 'uri', 'state')]
        with self.a.lock:
            old = self.a.db.execute('SELECT * FROM alexa_sonos_slot_steps WHERE family=? AND device=? AND coordinator=?',
                                    self._key(route)).fetchone()
        if old and old['logical'] == route['queue'] and old['kind'] == kind:
            state = json.loads(old['state']); state['_revision'] = old['revision']
            if state['fingerprint'] != fingerprint or state['target'] != target or state['direct'] != direct:
                raise PermissionError('The Sonos preparation source changed.')
            if state['versions'] != [row['version'] for row in rows]:
                raise PermissionError('The Sonos preparation slot reservation changed.')
            return state
        state = {'kind': kind, 'target': target, 'slot': target, 'stage': 'attach', 'purpose': kind,
                 'direct': direct, 'fingerprint': fingerprint, '_revision': old['revision'] if old else None}
        self._step_put(route, state)
        return state

    def _step_row(self, route, state):
        rows = self._rows(route)
        if [row['version'] for row in rows] != state['versions']:
            raise PermissionError('The Sonos preparation slot reservation changed.')
        return rows[state['slot']]

    def _retirement_audit(self, route, row, proof, *, allow_absent=False):
        if (row['phase'] not in (('ready', 'absent') if allow_absent else ('ready',)) or not row['native'] or row['pending']
                or proof.get('source') == 'x-rincon-queue:' + route['coordinator'] + '#' + str(row['native'])):
            raise PermissionError('Only a confirmed absent inactive Sonos handle may be retired.')
        audit = None
        if json.loads(row['hashes']) or row['reservation']:
            aborted = self.a.db.execute('SELECT evidence FROM alexa_sonos_slot_aborts WHERE family=? AND device=? AND coordinator=? AND native=?',
                                       (*self._key(route), row['native'])).fetchone()
            audit = json.loads(aborted['evidence']) if aborted else None
            if not audit or any(audit.get(key) != row[key] for key in
                    ('native', 'owner', 'context', 'reservation', 'hashes', 'update_id')):
                raise PermissionError('The populated Sonos handle has no exact aborted preparation audit.')
        return audit

    def _step_absent(self, route, row, proof):
        audit = self._retirement_audit(route, row, proof)
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                   self._key(route)).fetchone()
        retired = json.loads(budget['retired'])
        if not any(item['native'] == row['native'] for item in retired):
            evidence = {'native': row['native'], 'owner': row['owner'], 'context': row['context'],
                        'hashes': json.loads(row['hashes']), 'logical': row['reservation'],
                        'update': row['update_id'], 'attach': 718, 'browse': 701,
                        'kind': 'unselected-aborted' if audit else 'empty-unreserved'}
            if audit:
                evidence.update(aborted=audit)
            retired.append(evidence)
            self.a.db.execute('UPDATE alexa_sonos_slot_budgets SET retired=? WHERE family=? AND device=? AND coordinator=?',
                              (json.dumps(retired), *self._key(route)))
        return self._save(route, row, phase='absent')

    def _preflight_room(self, route, row, proof, *, direct, fresh_intent, absent=False):
        if not direct or not fresh_intent:
            raise PermissionError('Only a fresh initial direct handoff may replace a missing Sonos spare.')
        self._direct(route, proof)
        budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                   self._key(route)).fetchone()
        retired = json.loads(budget['retired'])
        extra = 0
        if absent:
            self._retirement_audit(route, row, proof, allow_absent=True)
            previous = [item for item in retired if item['native'] == row['native']]
            if previous and any(item.get(key) != row[key] for item in previous for key in ('owner', 'context')):
                raise PermissionError('The missing Sonos retirement identity changed.')
            extra = 0 if previous else 1
        if budget['attempts'] >= min(MAX_ALLOCATIONS, 2 + len(retired) + extra):
            raise PermissionError('No Sonos allocation remains for the prepared spare.')

    @staticmethod
    def _preflight_content(row, hashes, update):
        if row['phase'] == 'creating':
            if hashes or row['pending']:
                raise PermissionError('The unconfirmed Sonos allocation is not an empty reusable spare.')
            return
        if row['phase'] != 'ready':
            raise PermissionError('A retired Sonos handle unexpectedly reappeared.')
        pending = json.loads(row['pending']) if row['pending'] else None
        if pending:
            before = hashes == pending['before'] and update == pending['update']
            after = hashes == pending['after'] and (update == (pending['update'] + 1) % 4294967296
                or type(pending.get('acknowledged_update')) is int and update == pending['acknowledged_update'])
            if not (before or after):
                raise PermissionError('The interrupted Sonos spare cannot be reconciled.')
        elif hashes != json.loads(row['hashes']) or update != row['update_id']:
            raise PermissionError('The Sonos spare was edited.')

    def _step_create(self, route, proof, state, row, fresh_intent, runtime):
        if not fresh_intent:
            raise PermissionError('A fresh Alexa intent is required for a Sonos allocation.')
        initial = state['kind'] == 'initial-spare'
        if not initial:
            if state['kind'] != 'candidate' or not state['direct']:
                raise PermissionError('Select the initial Sonos source before allocating a spare.')
            self._direct(route, proof)
            if any(other['slot'] != row['slot'] and other['phase'] not in ('new', 'absent')
                   for other in self._rows(route)):
                raise PermissionError('Reuse the surviving Sonos handle before another allocation.')
        # An unavailable preflight proves no request was transmitted. Do not
        # consume the one allocation permission until that guard succeeds.
        self._same(route, row)
        self.guard(route, proof)
        self._same(route, row)
        with self.a.transaction():
            self._family(route)
            if initial:
                current = self._durable(route)
                primary = self._selected(current, proof)
                ticket = self.a.db.execute('SELECT * FROM alexa_sonos_slot_tickets WHERE family=? AND device=? AND coordinator=? AND logical=?',
                                          (*self._key(route), route['queue'])).fetchone()
                if (not ticket or ticket['spent'] or ticket['runtime'] != runtime or ticket['until'] <= self.now()
                        or ticket['epoch'] != current['epoch'] or current.get('mode') not in ('preparing', 'uncertain')
                        or current.get('intent', {}).get('phase') != 'selected'
                        or current.get('preparation', {}).get('phase') != 'initial-spare'
                        or current.get('preparation', {}).get('runtime') != runtime
                        or current.get('preparation', {}).get('selected_runtime') != runtime
                        or ticket['request'] != hashlib.sha256(str(current.get('preparation', {}).get('request', '')).encode()).hexdigest()
                        or self.now() >= current.get('preparation', {}).get('authorized_until', 0)
                        or current.get('pending')
                        or any(ticket[key] != primary[key] for key in ('slot', 'native', 'owner', 'context'))):
                    raise PermissionError('The initial Sonos allocation permission is unavailable.')
            budget = self.a.db.execute('SELECT * FROM alexa_sonos_slot_budgets WHERE family=? AND device=? AND coordinator=?',
                                       self._key(route)).fetchone()
            retired = json.loads(budget['retired'])
            if row['phase'] not in ('new', 'absent') or budget['attempts'] >= min(MAX_ALLOCATIONS, 2 + len(retired)):
                raise PermissionError('No additional Sonos allocation is authorized.')
            changes = {'phase': 'creating'}
            if row['phase'] == 'absent':
                if not any(item['native'] == row['native'] for item in retired):
                    raise PermissionError('The missing Sonos handle has no verified absence proof.')
                changes.update(native=0, owner='arrify-alexa-slot-' + secrets.token_hex(16),
                               context=secrets.token_urlsafe(24), update_id=0, hashes='[]', pending=None, reservation='')
            row = self._save(route, row, **changes)
            self._allocation_attempt(route)
            if initial:
                self.a.db.execute('UPDATE alexa_sonos_slot_tickets SET spent=1 WHERE family=? AND device=? AND coordinator=? AND logical=?',
                                  (*self._key(route), route['queue']))
            state.update(stage='attach', purpose='created-' + state['kind'])
            self._step_put(route, state)
        try:
            try:
                reply = self.rpc(route, 'CreateQueue', {'QueueOwnerID': row['owner'],
                    'QueueOwnerContext': row['context'], 'QueuePolicy': ''}, queue=True)
            except QueueWriteUncertain:
                return None
            # Preserve a validated acknowledgement even when the following
            # physical source check detects a destructive receiver side effect.
            # Creating remains unverified: only fresh Attach/Browse/source proof
            # can later make this handle ready or usable.
            with self.a.transaction():
                row = self._save(route, row, native=_number(reply.get('QueueID'), positive=True))
                self._step_put(route, state)
        finally:
            self.guard(route, proof)
            self._same(route, row)
        return None

    def _step_attach(self, route, proof, state, row):
        try:
            reply = self._call(route, proof, 'AttachQueue', {'QueueOwnerID': row['owner']}, row)
        except QueueActionRejected as error:
            if error.action == 'AttachQueue' and error.code == 718 and row['phase'] == 'ready':
                state.update(stage='absence-browse')
                self._step_put(route, state)
                return None
            raise
        native = _number(reply.get('QueueID'), positive=True)
        if reply.get('QueueOwnerContext') != row['context'] or row['native'] not in (0, native):
            raise PermissionError('The Sonos slot owner changed.')
        with self.a.transaction():
            if not row['native']:
                row = self._save(route, row, native=native)
            state['stage'] = 'browse'
            self._step_put(route, state)
        return None

    def _step_absence_browse(self, route, proof, state, row, fresh_intent):
        try:
            self._call(route, proof, 'Browse', {'QueueID': row['native'], 'StartingIndex': 0, 'RequestedCount': 1}, row)
        except QueueActionRejected as error:
            if error.action != 'Browse' or error.code != 701:
                raise
            if not fresh_intent:
                raise PermissionError('A fresh intent is required to retire an absent Sonos handle.')
            with self.a.transaction():
                row = self._step_absent(route, row, proof)
                if state['kind'] == 'candidate' and state.get('fallback') is not None:
                    state.update(slot=state.pop('fallback'), stage='attach', purpose='candidate')
                elif state['kind'] in ('spare', 'initial-spare'):
                    state['stage'] = 'create'
                else:
                    raise PermissionError('The requested Sonos candidate is absent.')
                self._step_put(route, state)
            return None
        raise PermissionError('The Sonos handle absence was not jointly verified.')

    def _step_browse(self, route, proof, state, row):
        hashes, update = self._browse(route, proof, row)
        with self.a.transaction():
            if row['phase'] == 'creating':
                if hashes:
                    raise PermissionError('A newly allocated Sonos slot is not empty.')
                row = self._save(route, row, phase='ready', hashes='[]', update_id=update)
            else:
                row = self._reconcile(route, row, hashes, update)
            if state['purpose'] == 'clear-result' and hashes:
                # Readback proved the old contents/update: the previous clear
                # did not apply. A later freshly guarded step may try once more.
                state.update(stage='clear', purpose='candidate')
                self._step_put(route, state)
                return None
            if state['purpose'] == 'primary-check':
                if not hashes or row['reservation'] != route['queue']:
                    raise PermissionError('Populate and confirm the primary Sonos slot before allocating a spare.')
                state.update(slot=1 - row['slot'], stage='attach', purpose='spare')
            elif state['purpose'] == 'primary-final':
                if not hashes or row['reservation'] != route['queue']:
                    raise PermissionError('The populated primary Sonos slot did not survive spare preparation.')
                state['stage'] = 'done'
            elif state['kind'] in ('spare', 'initial-spare'):
                state.update(slot=route['slot'], stage='attach', purpose='primary-final')
            else:
                same = row['reservation'] == route['queue']
                if any(item['reservation'] == route['queue'] and item['slot'] != row['slot'] for item in self._rows(route)):
                    raise PermissionError('The logical queue already owns another Sonos slot.')
                row = self._save(route, row, reservation=route['queue'])
                if hashes and not same:
                    pending = {'logical': route['queue'], 'action': 'RemoveAllTracks', 'before': hashes,
                               'after': [], 'update': update}
                    row = self._save(route, row, pending=json.dumps(pending))
                    state['stage'] = 'clear'
                else:
                    state['stage'] = 'done'
            self._step_put(route, state)
        return self._public(row) if state['kind'] == 'candidate' and state['stage'] == 'done' else None

    def _step_clear(self, route, proof, state, row):
        # Recheck the inactive owner in the same bounded step as the mutation;
        # its saved content/update remains protected by Queue's UpdateID CAS.
        with self.a.transaction():
            pending = json.loads(row['pending']) if row['pending'] else None
            if pending is None:
                pending = {'logical': route['queue'], 'action': 'RemoveAllTracks',
                           'before': json.loads(row['hashes']), 'after': [], 'update': row['update_id']}
                row = self._save(route, row, pending=json.dumps(pending))
                self._step_put(route, state)
            if (pending['logical'] != route['queue'] or pending['action'] != 'RemoveAllTracks'
                    or pending['before'] != json.loads(row['hashes']) or pending['after']
                    or pending['update'] != row['update_id']):
                raise PermissionError('The inactive Sonos clear journal changed.')
        reply = self._call(route, proof, 'AttachQueue', {'QueueOwnerID': row['owner']}, row)
        if _number(reply.get('QueueID'), positive=True) != row['native'] or reply.get('QueueOwnerContext') != row['context']:
            raise PermissionError('The inactive Sonos slot owner changed.')
        state.update(stage='attach', purpose='clear-result')
        self._step_put(route, state)
        try:
            reply = self._call(route, proof, 'RemoveAllTracks', {'QueueID': row['native'], 'UpdateID': row['update_id']}, row)
        except QueueWriteUncertain:
            return None
        with self.a.transaction():
            pending = json.loads(row['pending']); pending['acknowledged_update'] = _number(reply.get('NewUpdateID'))
            row = self._save(route, row, pending=json.dumps(pending))
            self._step_put(route, state)
        return None

    def prepare_step(self, route, proof, *, direct, target_slot=None, fresh_intent=False):
        """Advance one durable candidate phase; return its slot or None.

        Ordinary phases use one Queue RPC, including guarded reads. Clearing a
        reused inactive slot uses exact Attach plus RemoveAll in one bounded
        phase. No ambiguous/missing existing handle is ever blindly recreated.
        """
        if type(direct) is not bool or type(fresh_intent) is not bool or not isinstance(proof, dict):
            raise PermissionError('Invalid incremental Sonos preparation.')
        with self._lock(route):
            rows = self._step_pair(route, proof, direct)
            active = [] if direct else [row for row in rows if row['native'] > 0 and
                proof.get('source') == 'x-rincon-queue:' + route['coordinator'] + '#' + str(row['native'])]
            if not direct and len(active) != 1:
                raise PermissionError('The selected Sonos queue is outside this slot pair.')
            if target_slot is None:
                if direct:
                    target = 0
                else:
                    target = 1 - active[0]['slot']
            elif type(target_slot) is int and target_slot in (0, 1):
                target = target_slot
            else:
                raise PermissionError('Choose one bounded Sonos candidate slot.')
            if not direct and target == active[0]['slot']:
                raise PermissionError('The selected Sonos slot cannot be prepared as an inactive candidate.')
            state = self._step_get(route, proof, direct, 'candidate', target)
            if target_slot is None and direct and 'fallback' not in state and state['slot'] == target:
                state['fallback'] = 1 - target; self._step_put(route, state)
            return self._advance_step(route, proof, state, fresh_intent)

    def ensure_spare_step(self, route, proof, *, direct, fresh_intent=False, initial=False, runtime=None):
        """Inspect a spare; only a selected initial handoff ticket permits Create."""
        if (type(direct) is not bool or type(fresh_intent) is not bool or type(initial) is not bool
                or not isinstance(proof, dict) or initial and direct):
            raise PermissionError('Invalid incremental Sonos spare preparation.')
        with self._lock(route):
            self._reserved(route)
            if initial:
                self._selected(route, proof)
            kind = 'initial-spare' if initial else 'spare'
            state = self._step_get(route, proof, direct, kind, route['slot'])
            if state['purpose'] == kind and state['stage'] == 'attach' and state['slot'] == route['slot']:
                state['purpose'] = 'primary-check'; self._step_put(route, state)
            result = self._advance_step(route, proof, state, fresh_intent, runtime)
            return True if state['stage'] == 'done' else result

    def check_spare_step(self, route, proof, *, direct, fresh_intent=True):
        """Prove spare feasibility before selection, without changing any slot.

        Only the bounded read checkpoint changes. Missing handles are not
        retired, permissions are not minted/spent, and no Queue write occurs.
        """
        if type(direct) is not bool or type(fresh_intent) is not bool or not isinstance(proof, dict):
            raise PermissionError('Invalid Sonos spare preflight.')
        with self._lock(route):
            primary = self._reserved(route)
            if primary['pending'] or not json.loads(primary['hashes']) or primary['update_id'] != route.get('update'):
                raise PermissionError('Confirm the populated candidate before checking its spare.')
            state = self._step_get(route, proof, direct, 'preflight-spare', 1 - primary['slot'])
            row = self._step_row(route, state)
            if state['stage'] == 'done':
                if 0 <= self.now() - state.get('checked_at', 0) <= 3:
                    if state.get('feasibility') in ('new', 'absent'):
                        self._preflight_room(route, row, proof, direct=direct, fresh_intent=fresh_intent,
                                             absent=state['feasibility'] == 'absent')
                    return True
                state.update(stage='attach'); state.pop('observed_native', None)
                self._step_put(route, state)
            if row['phase'] == 'new':
                self._preflight_room(route, row, proof, direct=direct, fresh_intent=fresh_intent)
                state['feasibility'] = 'new'
            elif state['stage'] == 'attach':
                try:
                    reply = self._call(route, proof, 'AttachQueue', {'QueueOwnerID': row['owner']}, row)
                except QueueActionRejected as error:
                    if error.action != 'AttachQueue' or error.code != 718 or row['phase'] not in ('ready', 'absent'):
                        raise
                    state['stage'] = 'absence-browse'; self._step_put(route, state)
                    return None
                native = _number(reply.get('QueueID'), positive=True)
                if reply.get('QueueOwnerContext') != row['context'] or row['native'] not in (0, native):
                    raise PermissionError('The Sonos spare owner changed.')
                state.update(stage='browse', observed_native=native)
                self._step_put(route, state)
                return None
            elif state['stage'] == 'absence-browse':
                try:
                    self._call(route, proof, 'Browse', {'QueueID': row['native'], 'StartingIndex': 0, 'RequestedCount': 1}, row)
                except QueueActionRejected as error:
                    if error.action != 'Browse' or error.code != 701:
                        raise
                    self._preflight_room(route, row, proof, direct=direct, fresh_intent=fresh_intent, absent=True)
                    state['feasibility'] = 'absent'
                else:
                    raise PermissionError('The Sonos spare absence was not jointly verified.')
            elif state['stage'] == 'browse':
                hashes, update = self._browse(route, proof, dict(row, native=state['observed_native']))
                self._preflight_content(row, hashes, update)
                state['feasibility'] = 'existing'
            else:
                raise PermissionError('The Sonos spare preflight phase changed.')
            state.update(stage='done', checked_at=self.now())
            self._step_put(route, state)
            return True

    def _advance_step(self, route, proof, state, fresh_intent, runtime=None):
        row = self._step_row(route, state)
        if state['stage'] == 'done':
            return self._public(row) if state['kind'] == 'candidate' else True
        if row['phase'] in ('new', 'absent') and state['stage'] == 'attach':
            state['stage'] = 'create'; self._step_put(route, state)
        if state['stage'] == 'create':
            if state['kind'] == 'spare':
                raise PermissionError('Select and authorize the initial Sonos handoff before allocating a spare.')
            # Initial selected proof contains the exact primary queue fence.
            # The full guard around Create already proves it before/after;
            # repeating Attach/Browse here can exhaust the send deadline.
            return self._step_create(route, proof, state, row, fresh_intent, runtime)
        if state['stage'] == 'attach':
            return self._step_attach(route, proof, state, row)
        if state['stage'] == 'absence-browse':
            return self._step_absence_browse(route, proof, state, row, fresh_intent)
        if state['stage'] == 'browse':
            return self._step_browse(route, proof, state, row)
        if state['stage'] == 'clear':
            return self._step_clear(route, proof, state, row)
        raise PermissionError('Unknown Sonos preparation phase.')
