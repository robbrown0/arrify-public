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
from .alexa_sonos_queue_client import QueueWriteUncertain

MAX_ITEMS = 10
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
        allowed = {'native', 'phase', 'hashes', 'update_id', 'reservation', 'pending'}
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
            if hashes == pending['after'] and (acknowledged or update == (pending['update'] + 1) % 4294967296):
                chosen = pending['after']
            elif hashes == pending['before'] and update == pending['update']:
                chosen = pending['before']
            else:
                raise PermissionError('The interrupted Sonos slot write is unconfirmed.')
            return self._save(route, row, hashes=json.dumps(chosen), update_id=update, pending=None)
        if hashes != json.loads(row['hashes']) or update != row['update_id']:
            raise PermissionError('The Sonos slot was edited.')
        return row

    def _allocate(self, route, proof, row, direct):
        if row['phase'] == 'new':
            if not direct:
                raise PermissionError('Sonos slots require a fresh direct Alexa source.')
            row = self._save(route, row, phase='creating')
            try:
                reply = self._call(route, proof, 'CreateQueue', {'QueueOwnerID': row['owner'],
                    'QueueOwnerContext': row['context'], 'QueuePolicy': ''}, row)
                row = self._save(route, row, native=_number(reply.get('QueueID'), positive=True))
            except QueueWriteUncertain:
                # Attach can identify an applied write in this same guarded
                # phase. An absent owner remains creating; never Create again.
                pass
        if row['phase'] == 'creating':
            row, hashes, update = self._inspect(route, proof, row)
            if hashes:
                raise PermissionError('A newly allocated Sonos slot is not empty.')
            row = self._save(route, row, phase='ready', hashes='[]', update_id=update)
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

    def prepare(self, route, proof, *, direct):
        if type(direct) is not bool or not isinstance(proof, dict):
            raise PermissionError('Invalid Sonos slot source proof.')
        with self._lock(route):
            self._family(route)
            if route.get('native', 0) or any(key in route for key in ('slot', 'owner', 'context')):
                # A returned slot marker is a reservation, not permission to
                # reclaim that slot after another logical generation reused it.
                self._reserved(route)
            if direct:
                self._direct(route, proof)
            rows = self._rows(route)
            if not rows:
                if not direct:
                    raise PermissionError('The Sonos slot pair has not been allocated.')
                self.guard(route, proof)
                with self.a.transaction():
                    self._family(route)
                    for slot in (0, 1):
                        self.a.db.execute('''INSERT OR IGNORE INTO alexa_sonos_slots(
                            family,device,coordinator,slot,owner,context) VALUES(?,?,?,?,?,?)''',
                            (*self._key(route), slot, 'arrify-alexa-slot-' + secrets.token_hex(16), secrets.token_urlsafe(24)))
                rows = self._rows(route)
            if len(rows) != 2:
                raise PermissionError('The Sonos slot pair is incomplete.')
            rows = [self._allocate(route, proof, row, direct) for row in rows]
            if any(row['phase'] != 'ready' or not row['native'] for row in rows):
                raise PermissionError('The Sonos slot allocation is unconfirmed.')
            if direct:
                selected = rows[0]
            else:
                source = proof.get('source')
                active = [row for row in rows if source == 'x-rincon-queue:' + route['coordinator'] + '#' + str(row['native'])]
                if len(active) != 1:
                    raise PermissionError('The selected Sonos queue is outside this slot pair.')
                selected = rows[1 - active[0]['slot']]
            selected, hashes, update = self._inspect(route, proof, selected)
            selected = self._reconcile(route, selected, hashes, update)
            if any(row['reservation'] == route['queue'] and row['slot'] != selected['slot'] for row in self._rows(route)):
                raise PermissionError('The logical queue already owns another Sonos slot.')
            selected = self._save(route, selected, reservation=route['queue'])
            if hashes:
                pending = {'logical': route['queue'], 'action': 'RemoveAllTracks',
                           'before': hashes, 'after': [], 'update': update}
                selected = self._save(route, selected, pending=json.dumps(pending))
                acknowledged, acknowledged_update = False, None
                try:
                    reply = self._call(route, proof, 'RemoveAllTracks',
                        {'QueueID': selected['native'], 'UpdateID': update}, selected)
                    acknowledged_update = _number(reply.get('NewUpdateID'))
                    acknowledged = True
                except QueueWriteUncertain:
                    pass
                selected, actual, actual_update = self._inspect(route, proof, selected)
                selected = self._reconcile(route, selected, actual, actual_update,
                    acknowledged=acknowledged and actual_update == acknowledged_update)
                if actual:
                    raise QueueWriteUncertain('RemoveAllTracks')
            return self._public(selected)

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
