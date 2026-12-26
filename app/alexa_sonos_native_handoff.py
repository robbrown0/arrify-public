"""Fresh music Play may select a verified native Arrify radio program once.

Private Queue services are never called. SetURI and Play each consume durable
permission before transmission; later polling can observe an uncertain result,
but cannot replay the operation or renew its original intent deadline.
"""
import http.client
import json
import logging
from contextlib import contextmanager
import math
import threading
import time
from urllib.parse import urlsplit
from xml.etree import ElementTree as E

from .alexa_sonos_discovery import address
from .alexa_sonos import seconds
from .alexa_sonos_legacy_source import legacy_source, source_fingerprint
from .alexa_sonos_native_program import capture, target, xml
from .sonos_observer import NativeSonosObserver
from .sonos_program_handoffs import PLAY_KINDS, PhysicalStart, FRESH_SECONDS

DP = 'urn:schemas-upnp-org:service:DeviceProperties:1'
SOAP = 'http://schemas.xmlsoap.org/soap/envelope/'
FAILURES = (OSError, ValueError, TypeError, KeyError, LookupError, PermissionError,
            http.client.HTTPException, E.ParseError)
PENDING = {'message': 'The speaker request is pending.', 'control_pending': True}
UNCONFIRMED = {'message': 'I could not confirm the speaker control. Please try again if needed.',
               'control_unconfirmed': True}
MODE_ACTIONS = frozenset(('shuffle_on', 'shuffle_off', 'loop_on', 'loop_off'))
PLAY_MODES = {
    'NORMAL': (False, False, False), 'REPEAT_ALL': (False, True, False),
    'REPEAT_ONE': (False, False, True), 'SHUFFLE_NOREPEAT': (True, False, False),
    'SHUFFLE': (True, True, False), 'SHUFFLE_REPEAT_ONE': (True, False, True)}


def desired_mode(action, mode):
    shuffle, repeat, one = PLAY_MODES[mode]
    if action.startswith('shuffle_'):
        shuffle = action == 'shuffle_on'
    else:
        repeat, one = action == 'loop_on', False
    return next(key for key, flags in PLAY_MODES.items() if flags == (shuffle, repeat, one))


CONTROL_ACTIONS = {'pause': ('Pause', {}), 'stop': ('Stop', {}), 'resume': ('Play', {'Speed': '1'}),
    'next': ('Next', {}), 'previous': ('Previous', {}),
    'start_over': ('Seek', {'Unit': 'REL_TIME', 'Target': '0:00:00'}),
    'repeat': ('Seek', {'Unit': 'REL_TIME', 'Target': '0:00:00'})}


def property_read(ip, deadline, service, action, path, field, maximum=65536):
    if (service, action, path, field) not in (
            (DP, 'GetHouseholdID', '/DeviceProperties/Control', 'CurrentHouseholdID'),
            ('urn:schemas-upnp-org:service:MusicServices:1', 'ListAvailableServices',
             '/MusicServices/Control', 'AvailableServiceDescriptorList')):
        raise ValueError('Unsupported read-only service property.')
    ip = address(ip)
    connection = http.client.HTTPConnection(ip, 1400, timeout=max(.001, deadline - time.monotonic()))
    timer = None
    try:
        connection.connect()
        sock = connection.sock
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError()
        def abort():
            try:
                sock.shutdown(2)
            except OSError:
                pass
            sock.close()
        timer = threading.Timer(remaining, abort)
        timer.daemon = True
        timer.start()
        body = ('<s:Envelope xmlns:s="' + SOAP + '"><s:Body><u:' + action + ' xmlns:u="' + service + '"/></s:Body></s:Envelope>').encode()
        connection.request('POST', path, body=body,
            headers={'Content-Type': 'text/xml; charset="utf-8"', 'SOAPAction': '"' + service + '#' + action + '"'})
        response = connection.getresponse()
        raw = response.read(maximum + 1)
        if (response.status != 200 or len(raw) > maximum or b'\x00' in raw
                or b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper()):
            raise ValueError('Invalid household response.')
        root = E.fromstring(raw)
        node = root.find('{' + SOAP + '}Body/{' + service + '}' + action + 'Response')
        value = node.findtext(field) if node is not None else None
        if not isinstance(value, str) or not 1 <= len(value) <= maximum:
            raise ValueError('Missing read-only service property.')
        return value
    except (OSError, http.client.HTTPException) as error:
        logging.warning('Alexa native handoff property deferred: action=%s error=%s',
                        action, type(error).__name__)
        raise
    finally:
        if timer:
            timer.cancel()
        connection.close()


def household(ip, deadline):
    value = property_read(ip, deadline, DP, 'GetHouseholdID', '/DeviceProperties/Control', 'CurrentHouseholdID')
    if len(value) > 192 or any(ord(c) < 32 for c in value):
        raise ValueError('Invalid physical household.')
    return value


def registered_service(ip, service_id, origin, deadline):
    raw = property_read(ip, deadline, 'urn:schemas-upnp-org:service:MusicServices:1',
                        'ListAvailableServices', '/MusicServices/Control', 'AvailableServiceDescriptorList', 1048576)
    if '\x00' in raw or '<!DOCTYPE' in raw.upper() or '<!ENTITY' in raw.upper():
        raise ValueError('Invalid registered service description.')
    root = E.fromstring(raw)
    matches = [item for item in root.findall('.//Service') if item.get('Id') == str(service_id)]
    return (len(matches) == 1 and matches[0].get('Name') == 'Arrify'
            and matches[0].get('SecureUri') == origin + '/api/v1/sonos/smapi')


class NativeProgramController:
    # Admission performs several independent speaker reads. Keep this worker
    # bounded without making all of those reads share one RPC's short budget.
    admission_seconds = 6

    def __init__(self, owner, *, get_household=household, get_registration=registered_service):
        self.owner, self.p, self.a = owner, owner.p, owner.a
        self.clock, self.monotonic, self.get_household = owner.clock, owner.monotonic, get_household
        self.get_registration = get_registration
        self.bindings, self.next_refresh, self.cursor = {}, 0, 0
        # Only this process may resume its own pre-write admission. Persisted
        # armed records never acquire selection permission after a restart.
        self.pending_admissions = {}
        self.play_receipts, self.play_receipt_lock = {}, threading.RLock()

    def store(self):
        service = getattr(self.p.s, 'sonos', None)
        return getattr(service, 'program_handoffs', None)

    def admission_budget(self, observed):
        if self.store() is None:
            return 3
        claims = observed['claims']
        state = self.owner.legacy_state(claims)
        current, control = state.get('current') or {}, state.get('last_control') or {}
        return (self.admission_seconds if state.get('selection_kind') in PLAY_KINDS
                and control.get('action') == 'play'
                and 0 <= self.clock() - control.get('at', 0) < FRESH_SECONDS
                and (current.get('id'), current.get('token')) == (claims['t'], claims['item'])
                and observed.get('state') == 'playing' else 3)

    def warm_duration(self, tid):
        store = self.store()
        if store is None:
            return False
        try:
            store.service.playback.warm_durations([tid], wait_seconds=0)
            return True
        except (OSError, ValueError, TypeError, KeyError, LookupError):
            # Optional metadata preparation must not discard the already
            # committed ordinary Alexa Play response.
            return False

    def duration_ready(self, tid):
        value = self.store().service.playback.cached_durations([tid]).get(tid)
        return type(value) in (int, float) and math.isfinite(value) and 0 < value <= 86400

    def warm_after_play(self, user, data, reply, *, newly_accepted=False):
        """Schedule the verified first item after command transactions end."""
        if (self.store() is None or data.get('action') != 'play' or data.get('kind') not in PLAY_KINDS
                or not isinstance(reply, dict) or reply.get('behavior') != 'REPLACE_ALL'
                or getattr(self.a.lock, '_is_owned', lambda: False)()):
            return False
        played = reply.get('play') or {}
        token, request = played.get('token'), data.get('request_id')
        if not isinstance(token, str) or not isinstance(request, str) or not 1 <= len(request) <= 256:
            return False
        with self.a.lock:
            rows = self.a.db.execute('''SELECT device,state FROM alexa_playback WHERE family=?
                AND json_extract(state,'$.current.token')=? LIMIT 2''', (user['family'], token)).fetchall()
            if len(rows) != 1 or not self.p.auth.family_valid(user['id'], user['family']):
                return False
            state = json.loads(rows[0]['state'])
            current, control = state.get('current') or {}, state.get('last_control') or {}
            cached = state.get('requests', {}).get(self.a.digest(request), {})
            tid = current.get('id')
            claims = {'u': user['id'], 'f': user['family'], 'd': rows[0]['device'], 't': tid, 'item': token}
            if (type(tid) is not int or tid <= 0 or state.get('selection_kind') != data.get('kind')
                    or control.get('action') != 'play' or not 0 <= self.clock() - control.get('at', 0) < 30
                    or cached.get('behavior') != 'REPLACE_ALL' or cached.get('play', {}).get('token') != token
                    or not self.p.item_valid(claims)):
                return False
            # A routine can omit AudioPlayer.Started while replacing an
            # existing Sonos cloud queue. Retain only this process's verified
            # command receipt; polling/restarts cannot manufacture a new one.
            receipt = {'request': self.a.digest(request), 'at': control['at'],
                       'count': state.get('control_count', 0), 'until': control['at'] + FRESH_SECONDS}
            key = (user['id'], user['family'], rows[0]['device'], tid, self.a.digest(token))
        with self.play_receipt_lock:
            self.play_receipts = {k: v for k, v in self.play_receipts.items() if self.clock() < v['until']}
            if newly_accepted is True and (key in self.play_receipts or len(self.play_receipts) < 32):
                self.play_receipts.setdefault(key, receipt)
        # Media's bounded worker does all file/tag work asynchronously, after
        # this account read and the original Play transaction have released.
        return self.warm_duration(tid)

    def fresh_play_receipt(self, claims):
        key = (claims['u'], claims['f'], claims['d'], claims['t'], self.a.digest(claims['item']))
        with self.play_receipt_lock:
            value = self.play_receipts.get(key)
            return dict(value) if value and 0 <= self.clock() - value['at'] < FRESH_SECONDS else None

    def physical_start(self, player, observed):
        """Return a start receipt and its exact read-only source observation."""
        claims = observed['claims']
        receipt = self.fresh_play_receipt(claims)
        if (receipt is None or observed.get('state') != 'playing'
                or not 0 <= self.clock() - observed.get('seen', float('-inf')) < 3):
            return None
        proof = self.owner.read({'coordinator': player['coordinator']})
        route = {'uid': claims['u'], 'family': claims['f'], 'device': claims['d'],
                 'coordinator': player['coordinator'], 'legacy_claims': claims}
        transport = self.rpc(player, 'GetTransportInfo')
        if (proof['state'] != 'PLAYING' or self.a.digest(proof['uri']) != observed.get('uri_digest')
                or not legacy_source(route, proof)
                or transport.get('CurrentTransportState') != 'PLAYING'
                or transport.get('CurrentTransportStatus') != 'OK'):
            return None
        start = PhysicalStart(claims['u'], claims['f'], claims['d'], claims['t'],
            self.a.digest(claims['item']), receipt['request'], receipt['at'], receipt['count'],
            self.clock(), player['coordinator'], tuple(source_fingerprint(proof)))
        return start, proof

    def observer(self):
        store = self.store()
        if store is None:
            return None
        observer = object.__new__(NativeSonosObserver)
        observer.service, observer.origin = store.service, urlsplit(store.service.auth.origin)
        return observer

    @contextmanager
    def budget(self, seconds=3):
        old = getattr(self.owner.local, 'deadline', float('inf'))
        self.owner.local.deadline = min(old, self.monotonic() + seconds)
        try:
            yield
        finally:
            self.owner.local.deadline = old

    def rpc(self, player, action, values=None):
        if action not in ('GetPositionInfo', 'GetMediaInfo', 'GetTransportInfo', 'SetAVTransportURI',
                          'Play', 'Pause', 'Stop', 'Next', 'Previous', 'Seek',
                          'GetTransportSettings', 'SetPlayMode'):
            raise ValueError('Unsupported native program action.')
        return self.owner.rpc({'coordinator': player['coordinator']}, action, values or {})

    def physical_household(self, player):
        limit = min(self.monotonic() + 1.5, getattr(self.owner.local, 'deadline', float('inf')))
        return self.get_household(player['address'], limit)

    def remember(self, player, *, uid=None):
        observer = self.observer()
        if observer is None:
            return None
        position = self.rpc(player, 'GetPositionInfo')
        _, user, _, _ = observer.current(position)
        if uid is not None and user['id'] != uid:
            return None
        media = self.rpc(player, 'GetMediaInfo')
        base = self.physical_household(player)
        binding = capture(observer, position, media, base, expected_user_id=user['id'], clock=self.clock)
        self.store().remember_account(observer, binding, base)
        self.bindings[(binding.user_id, binding.household_digest)] = (binding, base)
        return binding, base

    def refresh(self):
        with self.budget():
            self.refresh_bounded()

    def refresh_bounded(self):
        if self.store() is None or self.clock() < self.next_refresh:
            return
        self.next_refresh = self.clock() + 5
        players = list(self.owner.players().values())
        if not players:
            return
        offset = self.cursor % len(players)
        self.cursor = (offset + 4) % len(players)
        players = (players[offset:] + players[:offset])[:4]
        for player in players:
            if self.monotonic() >= self.owner.local.deadline:
                break
            try:
                self.remember(player)
            except FAILURES:
                pass

    def binding_for(self, uid, base):
        found = self.bindings.get((uid, self.a.digest(base)))
        if found and 0 <= self.clock() - found[0].seen < 20:
            return found
        found = self.store().account_reference(self.observer(), uid, base)
        if found:
            return found
        for player in self.owner.players().values():
            try:
                found = self.remember(player, uid=uid)
                if found and found[1] == base:
                    return found
            except FAILURES:
                pass
        return None

    def admit(self, player, observed):
        with self.budget(self.admission_seconds):
            return self.admit_bounded(player, observed)

    def admit_bounded(self, player, observed):
        store = self.store()
        if store is None:
            return False
        claims = observed['claims']
        physical, proof = None, None
        try:
            state, request = store.current_play(claims)
        except PermissionError:
            started = self.physical_start(player, observed)
            if started is None:
                return False
            physical, proof = started
            try:
                state, request = store.current_play(claims, physical_start=physical)
            except PermissionError:
                return False
        with self.a.lock:
            existing = self.a.db.execute('SELECT id FROM sonos_program_handoffs WHERE family=? AND device=? AND request=?',
                (claims['f'], claims['d'], request)).fetchone()
        self.pending_admissions = {key: until for key, until in self.pending_admissions.items()
                                   if self.clock() < until}
        if existing:
            record = store.read(existing['id'])
            self.advance_admission(record, allow_select=record['id'] in self.pending_admissions)
            return True
        if not self.duration_ready(claims['t']):
            self.warm_duration(claims['t'])
            return True
        if proof is None:
            proof = self.owner.read({'coordinator': player['coordinator']})
        route = {'uid': claims['u'], 'family': claims['f'], 'device': claims['d'],
                 'coordinator': player['coordinator'], 'legacy_claims': claims}
        if (proof['state'] != 'PLAYING' or self.a.digest(proof['uri']) != observed['uri_digest']
                or not legacy_source(route, proof)):
            return False
        if physical is not None and tuple(source_fingerprint(proof)) != physical.source:
            return False
        base = self.physical_household(player)
        found = self.binding_for(claims['u'], base)
        if not found:
            return False
        binding, _ = found
        channel = store.base_id(state)
        evidence = {'before': source_fingerprint(proof), 'address': player['address'],
                    'position': proof['position'], 'position_at': self.clock(),
                    'aliases': list(dict.fromkeys([claims['d'], state.get('renderer_device', claims['d'])]))}
        record = store.reserve(claims, binding, channel, player['coordinator'], evidence,
                               physical_start=physical)
        if physical is not None:
            logging.warning('Alexa native handoff: physical start corroborated track=%d item=%s',
                            claims['t'], self.a.digest(claims['item'])[:12])
        try:
            native_user = {'id': binding.user_id, 'family': binding.family}
            program = store.program(native_user, store.container(record), preparing=True)
            values = target(self.observer(), binding, program, base, user_id=claims['u'],
                            instance_id=store.container(record), canonical_base_id=channel,
                            account_reference=True, clock=self.clock)
            record = store.attach_target(record['id'], values)
            if len(self.pending_admissions) >= 32:
                store.fail(record['id'])
                return False
            self.pending_admissions[record['id']] = record['admit_until']
            self.advance_admission(record, allow_select=True)
        except FAILURES:
            if record['id'] not in self.pending_admissions and store.read(record['id'])['phase'] == 'armed':
                store.fail(record['id'])
            raise
        return True

    def advance_admission(self, record, *, allow_select):
        try:
            self.advance(record, allow_select=allow_select)
        except (OSError, http.client.HTTPException) as error:
            # Network failures before SetURI are safe to re-observe while the
            # original Play is still fresh. Never renew its deadline or retry
            # a consumed write; advance() retains the durable phase fence.
            if isinstance(error, PermissionError):
                self.pending_admissions.pop(record['id'], None)
                if self.store().read(record['id'])['phase'] == 'armed':
                    self.store().fail(record['id'])
            raise
        except FAILURES:
            self.pending_admissions.pop(record['id'], None)
            if self.store().read(record['id'])['phase'] == 'armed':
                self.store().fail(record['id'])
            raise
        finally:
            if self.store().read(record['id'])['phase'] != 'armed':
                self.pending_admissions.pop(record['id'], None)

    def selected(self, record, player):
        evidence = json.loads(record['evidence'])
        desired = evidence['target']
        media = self.rpc(player, 'GetMediaInfo')
        if media.get('CurrentURI') != desired['CurrentURI']:
            return False
        item = xml(media.get('CurrentURIMetaData', ''))
        return (item.findtext('{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}desc')
                == evidence['binding']['descriptor'])

    def advance(self, record, *, allow_select=False):
        store = self.store()
        if store is None or record is None or record['phase'] in ('confirmed', 'failed'):
            return
        evidence = json.loads(record['evidence'])
        player = self.owner.players().get(record['coordinator'])
        if not player or player['address'] != evidence['address']:
            store.fail(record['id'])
            return
        if self.a.digest(self.physical_household(player)) != evidence['binding']['household_digest']:
            store.fail(record['id'])
            return
        native_user = {'id': record['uid'], 'family': record['native_family']}
        if record['phase'] == 'armed':
            if not allow_select:
                return
            if not self.duration_ready(evidence['track']):
                self.warm_duration(evidence['track'])
                return
            store.fresh(record)
            limit = min(self.monotonic() + 1.5, self.owner.local.deadline)
            if self.monotonic() >= limit:
                return
            if not self.get_registration(player['address'],
                    evidence['binding']['service_id'], store.service.auth.origin, limit):
                store.fail(record['id'])
                return
            if self.monotonic() >= self.owner.local.deadline:
                return
            # Registration is read-only. One fresh complete source read after
            # it fences the write against the original observation; repeating
            # that same read before registration only spends the intent budget.
            if source_fingerprint(self.owner.read({'coordinator': record['coordinator']})) != evidence['before']:
                store.fail(record['id'])
                return
            if not self.duration_ready(evidence['track']):
                self.warm_duration(evidence['track'])
                return
            if not store.spend(record['id'], 'armed', 'uri_sent'):
                return
            try:
                self.rpc(player, 'SetAVTransportURI', evidence['target'])
            except FAILURES:
                pass  # Consumed before send; an unknown result is never retried.
            record = store.read(record['id'])
        store.resolve(native_user, store.container(record))
        if not self.selected(record, player):
            return  # Observe only: do not infer ownership from any changed source.
        if record['phase'] == 'uri_sent':
            if self.monotonic() >= self.owner.local.deadline:
                return
            if not self.duration_ready(evidence['track']):
                self.warm_duration(evidence['track'])
                return
            store.fresh(record)
            selection = evidence.get('selection')
            if selection is not None:
                mode = 'SHUFFLE_NOREPEAT' if selection.get('shuffled') else 'NORMAL'
                current_mode = self.rpc(player, 'GetTransportSettings').get('PlayMode')
                if current_mode not in PLAY_MODES:
                    return
                if current_mode != mode:
                    if store.consume_initial_mode(record['id']):
                        try:
                            self.rpc(player, 'SetPlayMode', {'NewPlayMode': mode})
                        except FAILURES:
                            pass
                    if self.rpc(player, 'GetTransportSettings').get('PlayMode') != mode:
                        return
                if not self.selected(record, player):
                    return
            if not store.spend(record['id'], 'uri_sent', 'play_sent'):
                return
            try:
                self.rpc(player, 'Play', {'Speed': '1'})
            except FAILURES:
                pass
            record = store.read(record['id'])
        if record['phase'] == 'play_sent':
            position = self.rpc(player, 'GetPositionInfo')
            _, user, _, _ = self.observer().current(position)
            transport = self.rpc(player, 'GetTransportInfo')
            if (user == native_user and transport.get('CurrentTransportState') == 'PLAYING'
                    and transport.get('CurrentTransportStatus') == 'OK' and self.selected(record, player)):
                store.spend(record['id'], 'play_sent', 'confirmed')

    def settle(self):
        with self.budget():
            self.settle_bounded()

    def settle_bounded(self):
        store = self.store()
        if store is None:
            return
        for record in store.records():
            if self.monotonic() >= self.owner.local.deadline:
                break
            lock = self.owner.route_lock(record['coordinator'])
            if not lock.acquire(blocking=False):
                continue
            try:
                self.advance(record)
            except PermissionError:
                # A passed admission deadline cannot grant another write.
                pass
            except FAILURES:
                pass
            finally:
                lock.release()
        for control in store.pending_controls():
            if self.monotonic() >= self.owner.local.deadline:
                break
            try:
                self.settle_control(control)
            except FAILURES:
                pass

    def native_current(self, record):
        store = self.store()
        resolved = store.resolve({'id': record['uid'], 'family': record['native_family']}, store.container(record))
        evidence = json.loads(record['evidence'])
        player = self.owner.players().get(record['coordinator'])
        if not player or player['address'] != evidence['address'] or not self.selected(record, player):
            raise PermissionError('The selected native program changed.')
        if self.a.digest(self.physical_household(player)) != evidence['binding']['household_digest']:
            raise PermissionError('The selected native household changed.')
        position = self.rpc(player, 'GetPositionInfo')
        tid, user, _, _ = self.observer().current(position)
        if user != {'id': record['uid'], 'family': record['native_family']}:
            raise PermissionError('The native playback account changed.')
        mode = None
        if resolved.get('selection') is not None:
            mode = self.rpc(player, 'GetTransportSettings').get('PlayMode')
            if mode not in PLAY_MODES:
                raise ValueError('The native playback mode is unavailable.')
        transport = self.rpc(player, 'GetTransportInfo')
        if transport.get('CurrentTransportStatus') != 'OK' or not self.selected(record, player):
            raise PermissionError('The native source is no longer stable.')
        ordinal = position.get('Track', '0')
        return player, {'track': tid, 'item': self.a.digest(position.get('TrackURI', '')),
            'ordinal': int(ordinal) if isinstance(ordinal, str) and ordinal.isascii() and ordinal.isdigit() else 0,
            'position': seconds(position.get('RelTime')), 'state': transport.get('CurrentTransportState'),
            **({'play_mode': mode} if mode is not None else {})}

    @staticmethod
    def control_goal(control, current):
        before, action = json.loads(control['evidence']), control['action']
        if action in MODE_ACTIONS:
            return current.get('play_mode') == desired_mode(action, before['play_mode'])
        if action == 'pause':
            return current['state'] in ('PAUSED_PLAYBACK', 'STOPPED')
        if action in ('stop', 'resume'):
            return current['state'] == ('STOPPED' if action == 'stop' else 'PLAYING')
        if action in ('next', 'previous'):
            return (current['item'] != before['item'] or current['ordinal'] != before['ordinal']
                    or action == 'previous' and before['position'] > 3 and current['position'] <= 2)
        return current['item'] == before['item'] and current['position'] <= 2

    def settle_control(self, control):
        store = self.store()
        control = store.control(control['family'], control['device'], control['request']) or control
        if control['phase'] != 'sent':
            return {'message': 'Okay.'} if control['phase'] == 'confirmed' else dict(UNCONFIRMED)
        record = store.read(control['handoff'])
        if record is None or self.clock() >= control['until']:
            store.finish_control(control, 'unconfirmed')
            return dict(UNCONFIRMED)
        try:
            _, current = self.native_current(record)
        except PermissionError:
            store.finish_control(control, 'unconfirmed')
            return dict(UNCONFIRMED)
        if self.control_goal(control, current):
            return {'message': 'Okay.'} if store.finish_control(control, 'confirmed') else dict(UNCONFIRMED)
        return dict(PENDING)

    def control(self, user, device, data):
        store, action = self.store(), data.get('action')
        if store is None or action == 'play':
            return None
        candidates = store.current_for(user['family'], device)
        if not candidates:
            return None
        if action not in CONTROL_ACTIONS and action not in MODE_ACTIONS:
            return None
        raw_request = data.get('request_id')
        if not isinstance(raw_request, str) or not 1 <= len(raw_request) <= 256:
            raise ValueError('An Alexa request ID is required.')
        request = self.a.digest(raw_request)
        previous = store.control(user['family'], device, request)
        if previous:
            if previous['action'] != action:
                return dict(UNCONFIRMED)
            return self.settle_control(previous)
        matched = []
        with self.budget():
            for record in candidates:
                try:
                    player, current = self.native_current(record)
                    matched.append((record, player, current))
                except FAILURES:
                    continue
            if len(matched) != 1:
                return dict(UNCONFIRMED)
            record, player, before = matched[0]
            if action in MODE_ACTIONS and 'play_mode' not in before:
                return {'message': 'Channels already mix songs and keep playing continuously.'}
            lock = self.owner.route_lock(record['coordinator'])
            if not lock.acquire(timeout=max(0, self.owner.local.deadline - self.monotonic())):
                return dict(UNCONFIRMED)
            control = None
            try:
                control, fresh = store.reserve_control(record, device, request, action, before)
                if not fresh:
                    return self.settle_control(control)
                _, current = self.native_current(record)
                if current != before or self.clock() >= control['until']:
                    store.finish_control(control, 'unconfirmed')
                    return dict(UNCONFIRMED)
                if not self.control_goal(control, current):
                    name, values = (('SetPlayMode', {'NewPlayMode': desired_mode(action, before['play_mode'])})
                                    if action in MODE_ACTIONS else CONTROL_ACTIONS[action])
                    try:
                        self.rpc(player, name, values)
                    except FAILURES:
                        pass  # Already consumed: later observations never resend.
                return self.settle_control(control)
            except PermissionError:
                if control is not None:
                    store.finish_control(control, 'unconfirmed')
                return dict(UNCONFIRMED)
            except FAILURES:
                return dict(PENDING)
            finally:
                lock.release()
