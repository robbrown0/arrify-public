"""Durable account-scoped native programs created by fresh Alexa music Play.

Opaque containers are resolved on every request, including cached radio
sessions. A stored program never makes an external queue Arrify-owned.
"""
from dataclasses import asdict, dataclass
from collections import Counter
import json
import re
import secrets
import time

from .alexa_sonos_native_program import NativeProgramBinding, validate_reference

KIND = 'alexa-program'
PROGRAM_SECONDS = 24 * 3600
FRESH_SECONDS = 30
FINITE_KINDS = frozenset(('song', 'album', 'artist', 'playlist'))
PLAY_KINDS = FINITE_KINDS | {'channel'}
MAX_SELECTION = 10000
RESOLVABLE = ('uri_sent', 'play_sent', 'confirmed')


@dataclass(frozen=True)
class PhysicalStart:
    """Current-process Play receipt corroborated by actual receiver reads."""
    user_id: int
    family: str
    device: str
    track: int
    item: str
    request: str
    control_at: float
    control_count: int
    observed_at: float
    coordinator: str
    source: tuple


def scoped_program_label(canonical_name):
    """Factual origin belongs to the ephemeral programme, not track/service."""
    if not isinstance(canonical_name, str) or not canonical_name.strip():
        raise ValueError('A selection name is required.')
    suffix = ' · via Alexa'
    return canonical_name[:200 - len(suffix)] + suffix


class SonosProgramHandoffs:
    def __init__(self, service, *, clock=time.time):
        self.service, self.a, self.clock = service, service.a, clock
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS sonos_program_accounts(
                family TEXT PRIMARY KEY REFERENCES native_families(id) ON DELETE CASCADE,
                uid INTEGER NOT NULL,household TEXT NOT NULL,
                observed REAL NOT NULL,binding TEXT NOT NULL);
              CREATE TABLE IF NOT EXISTS sonos_program_handoffs(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, request TEXT NOT NULL, uid INTEGER NOT NULL,
                native_family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                household TEXT NOT NULL, channel TEXT NOT NULL, coordinator TEXT NOT NULL,
                created REAL NOT NULL, expires REAL NOT NULL, admit_until REAL NOT NULL,
                phase TEXT NOT NULL, evidence TEXT NOT NULL,
                UNIQUE(family,device,request));
              CREATE INDEX IF NOT EXISTS sonos_program_handoffs_native
                ON sonos_program_handoffs(native_family,uid,coordinator,expires);
              CREATE TABLE IF NOT EXISTS sonos_program_controls(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL,request TEXT NOT NULL,
                handoff TEXT NOT NULL REFERENCES sonos_program_handoffs(id) ON DELETE CASCADE,
                action TEXT NOT NULL,created REAL NOT NULL,until REAL NOT NULL,
                phase TEXT NOT NULL,evidence TEXT NOT NULL,
                PRIMARY KEY(family,device,request));
            ''')

    @property
    def legacy(self):
        return self.service.s.alexa.playback

    def remember_account(self, observer, binding, base_household):
        # Only a currently authenticated signed-media observation can create or
        # replace a receipt. Its original observation time is never renewed.
        validate_reference(observer, binding, base_household, user_id=binding.user_id)
        with self.a.transaction():
            self.a.db.execute('''INSERT INTO sonos_program_accounts VALUES(?,?,?,?,?)
                ON CONFLICT(family) DO UPDATE SET uid=excluded.uid,household=excluded.household,
                observed=excluded.observed,binding=excluded.binding WHERE excluded.observed>=sonos_program_accounts.observed''',
                (binding.family, binding.user_id, binding.household_digest, binding.seen,
                 json.dumps(asdict(binding), separators=(',', ':'))))

    def account_reference(self, observer, uid, base_household):
        with self.a.lock:
            rows = self.a.db.execute('SELECT binding FROM sonos_program_accounts WHERE uid=? AND household=? ORDER BY observed DESC',
                                    (uid, self.a.digest(base_household))).fetchall()
        for row in rows:
            try:
                values = json.loads(row['binding'])
                values['query'] = tuple(tuple(pair) for pair in values['query'])
                binding = NativeProgramBinding(**values)
                validate_reference(observer, binding, base_household, user_id=uid, historical=True)
                return binding, base_household
            except (PermissionError, ValueError, TypeError, KeyError):
                continue
        return None

    def read(self, ident):
        with self.a.lock:
            row = self.a.db.execute('SELECT * FROM sonos_program_handoffs WHERE id=?', (ident,)).fetchone()
        return dict(row) if row else None

    def records(self):
        with self.a.lock:
            return [dict(row) for row in self.a.db.execute(
                """SELECT * FROM sonos_program_handoffs WHERE expires>?
                   AND (phase='play_sent' OR phase IN ('armed','uri_sent') AND admit_until>?)
                   ORDER BY created DESC LIMIT 32""", (self.clock(), self.clock()))]

    def current_for(self, family, device):
        with self.a.lock:
            rows = self.a.db.execute('''SELECT * FROM sonos_program_handoffs WHERE family=?
                AND (phase IN ('uri_sent','play_sent','confirmed') OR json_extract(evidence,'$.uri_consumed')=1)''',
                (family,)).fetchall()
            result = []
            for row in rows:
                evidence = json.loads(row['evidence'])
                if device not in evidence.get('aliases', [row['device']]):
                    continue
                state_row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                             (family, row['device'])).fetchone()
                state = json.loads(state_row['state']) if state_row else {}
                current = state.get('current') or {}
                # Late AudioPlayer callbacks may update its bookkeeping after
                # takeover. Only a fresh Play replaces this persisted binding.
                marker = state.get('sonos_program')
                if (marker == row['id'] or marker is None and current.get('token')
                        and self.a.digest(current['token']) == evidence['item']):
                    result.append(dict(row))
        return result

    def control(self, family, device, request):
        with self.a.lock:
            row = self.a.db.execute('SELECT * FROM sonos_program_controls WHERE family=? AND device=? AND request=?',
                                   (family, device, request)).fetchone()
        return dict(row) if row else None

    def reserve_control(self, record, device, request, action, before):
        with self.a.transaction():
            existing = self.control(record['family'], device, request)
            if existing:
                return existing, False
            reused = self.a.db.execute('SELECT device FROM sonos_program_controls WHERE family=? AND request=?',
                                      (record['family'], request)).fetchone()
            program_request = self.a.db.execute('SELECT 1 FROM sonos_program_handoffs WHERE family=? AND request=?',
                                               (record['family'], request)).fetchone()
            if reused or program_request:
                raise PermissionError('The speaker request ID was already used.')
            self.authorized(record)
            if self.a.db.execute('SELECT count(*) FROM sonos_program_controls WHERE family=?', (record['family'],)).fetchone()[0] >= 8192:
                raise PermissionError('The speaker control history is full.')
            self.a.db.execute("UPDATE sonos_program_controls SET phase='unconfirmed' WHERE family=? AND device=? AND phase='sent'",
                              (record['family'], device))
            now = self.clock()
            self.a.db.execute('INSERT INTO sonos_program_controls VALUES(?,?,?,?,?,?,?,?,?)',
                (record['family'], device, request, record['id'], action, now, now + 30, 'sent', json.dumps(before)))
            # A fresh explicit control revokes any earlier unsent handoff Play.
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                   (record['family'], record['device'])).fetchone()
            state = json.loads(row['state'])
            state['last_control'] = {'action': action, 'at': int(now)}
            state['control_count'] = state.get('control_count', 0) + 1
            self.a.db.execute('UPDATE alexa_playback SET state=? WHERE family=? AND device=?',
                              (json.dumps(state, separators=(',', ':')), record['family'], record['device']))
        return self.control(record['family'], device, request), True

    def finish_control(self, control, phase):
        if phase not in ('confirmed', 'unconfirmed'):
            raise ValueError('Invalid native control outcome.')
        with self.a.transaction():
            changed = self.a.db.execute("UPDATE sonos_program_controls SET phase=? WHERE family=? AND device=? AND request=? AND phase='sent'",
                                       (phase, control['family'], control['device'], control['request'])).rowcount
        return changed == 1

    def pending_controls(self):
        with self.a.lock:
            return [dict(row) for row in self.a.db.execute("SELECT * FROM sonos_program_controls WHERE phase='sent' LIMIT 32")]

    def selection(self, state):
        """Snapshot only the selection already authorized by the custom skill."""
        kind = state.get('selection_kind')
        if kind == 'channel':
            slug = state.get('channel')
            if not isinstance(slug, str) or not slug:
                raise PermissionError('The selected channel is unavailable.')
            return None
        ids, label = state.get('ids'), state.get('label')
        if (kind not in FINITE_KINDS or state.get('channel') or state.get('loop')
                or not isinstance(ids, list) or not 1 <= len(ids) <= MAX_SELECTION
                or any(type(tid) is not int or tid <= 0 for tid in ids)
                or not isinstance(label, str) or not 1 <= len(label) <= 200
                or any(ord(c) < 32 or ord(c) == 127 for c in label)
                or state.get('index') != 0 or (state.get('current') or {}).get('id') != ids[0]):
            raise PermissionError('The selected music is unavailable.')
        result = {'kind': kind, 'ids': list(ids), 'label': label}
        if state.get('shuffle') is True:
            original = state.get('original')
            if (not isinstance(original, list) or len(original) != len(ids)
                    or any(type(tid) is not int or tid <= 0 for tid in original)
                    or Counter(original) != Counter(ids)):
                raise PermissionError('The original music order is unavailable.')
            result.update(original=list(original), shuffled=True)
        return result

    def selection_id(self, selection):
        return self.service.object_id('alexa-selection', self.a.digest(
            json.dumps(selection, sort_keys=True, separators=(',', ':')))[:32])

    def base_id(self, state):
        selection = self.selection(state)
        return (self.selection_id(selection) if selection else self.service.object_id(
            'channel', self.service.radio.channel_key(state['channel'])))

    def current_play(self, claims, *, physical_start=None):
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                    (claims['f'], claims['d'])).fetchone()
        state = json.loads(row['state']) if row else {}
        current, control = state.get('current') or {}, state.get('last_control') or {}
        item = self.a.digest(claims['item'])
        started = [event for event in state.get('events', []) if event.get('type') == 'started'
                   and event.get('item') == item[:12] and event.get('at', 0) >= control.get('at', 0)]
        requests = [key for key, value in state.get('requests', {}).items()
                    if value.get('behavior') == 'REPLACE_ALL'
                    and value.get('play', {}).get('token') == claims['item']]
        physical = (isinstance(physical_start, PhysicalStart)
            and (physical_start.user_id, physical_start.family, physical_start.device,
                 physical_start.track, physical_start.item) ==
                (claims['u'], claims['f'], claims['d'], claims['t'], item)
            and requests == [physical_start.request]
            and physical_start.control_at == control.get('at')
            and physical_start.control_count == state.get('control_count', 0)
            and control.get('at', 0) <= physical_start.observed_at <= self.clock()
            and 0 <= self.clock() - physical_start.observed_at < 3
            and not any(event.get('type') in ('stopped', 'finished', 'failed')
                and event.get('item') == item[:12] and event.get('at', 0) >= control.get('at', 0)
                for event in state.get('events', [])))
        if (not self.legacy.auth.family_valid(claims['u'], claims['f'])
                or not self.legacy.item_valid(claims) or current.get('token') != claims['item']
                or current.get('id') != claims['t'] or state.get('selection_kind') not in PLAY_KINDS
                or state.get('index') != 0 or not (physical or state.get('playing') is True)
                or control.get('action') != 'play' or not 0 <= self.clock() - control.get('at', 0) < FRESH_SECONDS
                or len(requests) != 1 or not re.fullmatch(r'[a-f0-9]{64}', requests[0])
                or not (started or physical)):
            raise PermissionError('A matching fresh music Play and observed start are required.')
        self.selection(state)
        return state, requests[0]

    def reserve(self, claims, binding, channel, coordinator, evidence, *, physical_start=None):
        if not isinstance(binding, NativeProgramBinding) or claims['u'] != binding.user_id:
            raise PermissionError('The native program account changed.')
        kind, _ = self.service.unpack(channel)
        if kind not in ('channel', 'alexa-selection'):
            raise ValueError('Choose a native music selection.')
        with self.a.transaction():
            state, request = self.current_play(claims, physical_start=physical_start)
            if physical_start is not None and (physical_start.coordinator != coordinator
                    or list(physical_start.source) != evidence.get('before')):
                raise PermissionError('The physical start belongs to another source.')
            existing = self.a.db.execute('SELECT id,device FROM sonos_program_handoffs WHERE family=? AND request=?',
                (claims['f'], request)).fetchone()
            if existing:
                if existing['device'] != claims['d']:
                    raise PermissionError('The channel request belongs to another device.')
                return self.read(existing['id'])
            if self.a.db.execute('SELECT count(*) FROM sonos_program_handoffs WHERE family=?', (claims['f'],)).fetchone()[0] >= 8192:
                raise PermissionError('The channel handoff history is full.')
            if not self.service.auth.family_valid(binding.user_id, binding.family):
                raise PermissionError('The native account proof was revoked.')
            receipt = self.a.db.execute('SELECT binding FROM sonos_program_accounts WHERE family=?', (binding.family,)).fetchone()
            if receipt is None or json.loads(receipt['binding']) != json.loads(json.dumps(asdict(binding))):
                raise PermissionError('An observed native account receipt is required.')
            household = self.a.db.execute('SELECT household FROM sonos_families WHERE family=?', (binding.family,)).fetchone()
            if household is None or household['household'] != binding.seeded_household_digest:
                raise PermissionError('The seeded native household changed.')
            native_user = {'id': binding.user_id, 'family': binding.family}
            selection = self.selection(state)
            if channel != self.base_id(state):
                raise PermissionError('The selected music changed.')
            if selection is None:
                self.service.radio.definition(native_user, channel)
            now, ident = self.clock(), secrets.token_hex(16)
            facts = dict(evidence, binding=asdict(binding), item=self.a.digest(claims['item']),
                         track=claims['t'], control=state['last_control'], control_count=state.get('control_count', 0))
            if physical_start is not None:
                facts['physical_start'] = asdict(physical_start)
            if selection is not None:
                facts['selection'] = selection
            self.a.db.execute('INSERT INTO sonos_program_handoffs VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
                (ident, claims['f'], claims['d'], request, claims['u'], binding.family,
                 binding.seeded_household_digest, channel, coordinator, now, now + PROGRAM_SECONDS,
                 state['last_control']['at'] + FRESH_SECONDS, 'armed', json.dumps(facts, separators=(',', ':'))))
        return self.read(ident)

    def fresh(self, record):
        if self.clock() >= record['admit_until']:
            raise PermissionError('The original channel intent expired.')
        evidence = json.loads(record['evidence'])
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                    (record['family'], record['device'])).fetchone()
        state = json.loads(row['state']) if row else {}
        current = state.get('current') or {}
        if (not current.get('token') or self.a.digest(current['token']) != evidence['item']
                or current.get('id') != evidence['track'] or state.get('last_control') != evidence['control']
                or state.get('control_count', 0) != evidence['control_count']
                or record['phase'] == 'armed' and state.get('playing') is not True
                    and 'physical_start' not in evidence
                or record['phase'] == 'armed' and 'physical_start' in evidence
                    and any(event.get('type') in ('stopped', 'finished', 'failed')
                    and event.get('item') == evidence['item'][:12]
                    and event.get('at', 0) >= evidence['control']['at']
                    for event in state.get('events', []))
                or not self.legacy.auth.family_valid(record['uid'], record['family'])):
            raise PermissionError('The original channel intent changed.')

    def attach_target(self, ident, values):
        with self.a.transaction():
            record = self.read(ident)
            evidence = json.loads(record['evidence'])
            if 'target' in evidence:
                return record
            if record['phase'] != 'armed':
                raise PermissionError('The native handoff target is already fixed.')
            self.fresh(record)
            evidence['target'] = dict(values)
            self.a.db.execute('UPDATE sonos_program_handoffs SET evidence=? WHERE id=?',
                              (json.dumps(evidence, separators=(',', ':')), ident))
        return self.read(ident)

    def consume_initial_mode(self, ident):
        """A finite source gets one mode write, before its one permitted Play."""
        with self.a.transaction():
            record = self.read(ident)
            if record is None or record['phase'] != 'uri_sent':
                raise PermissionError('The native source cannot set an initial mode.')
            self.authorized(record)
            self.fresh(record)
            evidence = json.loads(record['evidence'])
            if evidence.get('selection') is None:
                raise PermissionError('Only finite selections set an initial mode.')
            if evidence.get('initial_mode_consumed'):
                return False
            evidence['initial_mode_consumed'] = True
            self.a.db.execute('UPDATE sonos_program_handoffs SET evidence=? WHERE id=?',
                              (json.dumps(evidence, separators=(',', ':')), ident))
            return True

    def spend(self, ident, before, after):
        if (before, after) not in (('armed', 'uri_sent'), ('uri_sent', 'play_sent'), ('play_sent', 'confirmed')):
            raise ValueError('Invalid native handoff phase.')
        with self.a.transaction():
            record = self.read(ident)
            if record is None or record['phase'] != before:
                return False
            self.authorized(record)
            if after != 'confirmed':
                self.fresh(record)
            if after == 'uri_sent':
                evidence = json.loads(record['evidence'])
                evidence['uri_consumed'] = True
                row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                        (record['family'], record['device'])).fetchone()
                state = json.loads(row['state'])
                state['sonos_program'] = ident
                self.a.db.execute('UPDATE alexa_playback SET state=? WHERE family=? AND device=?',
                                  (json.dumps(state), record['family'], record['device']))
                self.a.db.execute('UPDATE sonos_program_handoffs SET evidence=? WHERE id=?',
                                  (json.dumps(evidence, separators=(',', ':')), ident))
            self.a.db.execute('UPDATE sonos_program_handoffs SET phase=? WHERE id=? AND phase=?', (after, ident, before))
        return True

    def fail(self, ident):
        with self.a.transaction():
            self.a.db.execute("UPDATE sonos_program_handoffs SET phase='failed' WHERE id=? AND phase IN ('armed','uri_sent','play_sent')", (ident,))

    def container(self, record):
        return self.service.object_id(KIND, record['id'])

    def authorized(self, record):
        if (self.clock() >= record['expires']
                or not self.service.auth.family_valid(record['uid'], record['native_family'])
                or not self.legacy.auth.family_valid(record['uid'], record['family'])):
            raise PermissionError('The native handoff accounts are no longer authorized.')
        with self.a.lock:
            row = self.a.db.execute('SELECT household FROM sonos_families WHERE family=?', (record['native_family'],)).fetchone()
        if row is None or row['household'] != record['household']:
            raise PermissionError('The native handoff household changed.')

    def resolve(self, user, container, *, preparing=False):
        kind, ident = self.service.unpack(container)
        if kind != KIND or not re.fullmatch(r'[a-f0-9]{32}', ident):
            raise LookupError('Unknown native handoff program.')
        record = self.read(ident)
        allowed = RESOLVABLE + (('armed',) if preparing is True else ())
        if (record is None or record['phase'] not in allowed or self.clock() >= record['expires']
                or user.get('id') != record['uid'] or user.get('family') != record['native_family']
                or not self.service.auth.family_valid(record['uid'], record['native_family'])
                or not self.legacy.auth.family_valid(record['uid'], record['family'])):
            raise PermissionError('The native handoff program is no longer authorized.')
        self.authorized(record)
        if record['phase'] == 'armed':
            # Internal metadata construction cannot authorize a radio session.
            # Public callers use the unchanged strict resolver by default.
            self.fresh(record)
        evidence = json.loads(record['evidence'])
        selection = evidence.get('selection')
        if selection is not None:
            checked = self.selection(dict(selection_kind=selection.get('kind'), ids=selection.get('ids'),
                label=selection.get('label'), index=0, current={'id': evidence['track']},
                shuffle=selection.get('shuffled'), original=selection.get('original')))
            if self.selection_id(checked) != record['channel']:
                raise PermissionError('The native music selection changed.')
            definition = {'slug': None, 'name': checked['label'], 'kind': checked['kind']}
        else:
            definition = self.service.radio.definition(user, record['channel'])
        return {'definition': definition, 'container': container, 'baseId': record['channel'],
                'selection': selection, 'firstTrack': evidence['track'],
                'firstOrdinal': selection['original'].index(evidence['track']) if selection and selection.get('shuffled') else 0,
                'initialPositionMillis': evidence.get('position', 0) * 1000,
                'positionAt': evidence.get('position_at', record['created']),
                'initialAdmissionUntil': record['admit_until']}

    def program(self, user, container, *, preparing=False):
        resolved = self.resolve(user, container, preparing=preparing)
        if resolved['selection'] is not None:
            return {'id': container, 'itemType': 'program',
                    'title': scoped_program_label(resolved['definition']['name']), 'mimeType': 'audio/mpeg',
                    'streamMetadata': {'logo': self.service.auth.origin + '/sonos-assets/service-logo-400.png?v=mark-v2'}}
        program = self.service.radio.program(user, resolved['definition'])
        return dict(program, id=resolved['container'], title=scoped_program_label(program['title']))
