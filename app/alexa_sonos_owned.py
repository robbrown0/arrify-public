"""Opt-in Alexa audio on account-owned, non-default Sonos queues.

Discovery only identifies coordinators. An authenticated current Alexa item on
one coordinator establishes the initial handoff; subsequent control requires
the exact queue URI, owner context, retained occurrence list and update ID.
External AudioPlayer lifecycle events cannot mutate an adopted native queue.
"""
import hashlib
import json
import logging
import math
import random
import re
import secrets
import threading
import time
import weakref
from concurrent.futures import ThreadPoolExecutor, wait
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as ET

from .alexa_playback import PLAYBACK_EVENTS
from .sonos_program_handoffs import PLAY_KINDS
from .alexa_sonos import seconds
from .alexa_sonos_continuity import SonosContinuity, FAILURES, CONTROLS
from .alexa_sonos_control import metadata
from .alexa_sonos_queue_client import call, QueueWriteUncertain
from .alexa_sonos_owned_media import OwnedSonosMedia
from .alexa_sonos_slots import OwnedQueueSlots
from .alexa_sonos_legacy_source import cloud_source, legacy_source

LEASE_SECONDS = 90
TRANSPORT_SECONDS = 30
MAX_TRANSPORT_REQUESTS = 8192
OWNER_PREFIX = 'com.robnets.arrify.alexa.'
UNCONFIRMED = {'message': 'I could not confirm the speaker control. Please try again if needed.',
               'control_unconfirmed': True}
PENDING = {'message': 'The speaker request is pending.', 'control_pending': True}
MODES = ('preparing', 'active', 'paused', 'stopped', 'ended', 'uncertain')
PRESELECT_PHASES = ('stop', 'slots', 'clear', 'items', 'select')


class SourceStateChanged(PermissionError):
    """The exact same source/item reported a newer transport state."""


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def clock_text(value):
    value = max(0, int(value))
    return '%d:%02d:%02d' % (value // 3600, value // 60 % 60, value % 60)


def number(value, *, positive=False):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]{1,10}', value):
        raise ValueError('Invalid Sonos queue result.')
    value = int(value)
    if value > 4294967295 or (positive and value == 0):
        raise ValueError('Invalid Sonos queue result.')
    return value


class OwnedSonosQueues:
    def __init__(self, playback, observer, *, send=call, clock=time.time,
                 monotonic=time.monotonic, start=True):
        self.p, self.a, self.observer = playback, playback.a, observer
        self.send, self.clock, self.monotonic = send, clock, monotonic
        self.runtime = secrets.token_hex(16)
        self.lock, self.closed = threading.RLock(), threading.Event()
        self.route_locks, self.polls, self.local = {}, {}, threading.local()
        self.device_locks = weakref.WeakValueDictionary()
        self.workers = ThreadPoolExecutor(max_workers=4, thread_name_prefix='owned-sonos-poll')
        # Reuse the bounded duration worker, never the old takeover policy.
        self.details = SonosContinuity(playback, observer, clock=clock, start=False)
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS alexa_sonos_owned_routes(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, queue TEXT NOT NULL UNIQUE,
                coordinator TEXT NOT NULL, state TEXT NOT NULL,
                PRIMARY KEY(family,device));
              CREATE TABLE IF NOT EXISTS alexa_sonos_owned_history(
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                occurrence TEXT NOT NULL, PRIMARY KEY(queue,occurrence));
              CREATE TABLE IF NOT EXISTS alexa_sonos_transport_requests(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, request TEXT NOT NULL, queue TEXT NOT NULL,
                epoch TEXT NOT NULL, result TEXT NOT NULL,
                PRIMARY KEY(family,device,request));
              CREATE INDEX IF NOT EXISTS alexa_sonos_transport_family_request
                ON alexa_sonos_transport_requests(family,request);
            ''')
        # Older versions kept only a route-local cache. Preserve known IDs as
        # inert denials before any alias or route can disappear on this runtime.
        for route in self.load_routes():
            with self.a.transaction():
                self.import_cached_requests(route)
        self.playback = OwnedSonosMedia(playback.s, playback.auth, lease=self.lease,
            channel_track=playback.channel_track, now=clock)
        self.slots = OwnedQueueSlots(self.a, rpc=self.rpc, guard=self.source_same, now=clock)
        from .alexa_sonos_native_handoff import NativeProgramController
        self.native_programs = NativeProgramController(self)
        if start:
            threading.Thread(target=self.run, name='alexa-sonos-owned', daemon=True).start()

    def close(self):
        self.closed.set()
        self.details.close()
        self.workers.shutdown(wait=False, cancel_futures=True)

    def route_lock(self, coordinator):
        with self.lock:
            return self.route_locks.setdefault(coordinator, threading.RLock())

    def device_lock(self, family, device):
        with self.lock:
            key = (family, device)
            lock = self.device_locks.get(key)
            if lock is None:
                lock = threading.RLock(); self.device_locks[key] = lock
            return lock

    def user(self, route):
        return {'id': route['uid'], 'family': route['family']}

    def load_routes(self):
        with self.a.lock:
            return [json.loads(row[0]) for row in self.a.db.execute(
                'SELECT state FROM alexa_sonos_owned_routes')]

    def save(self, route):
        with self.a.transaction():
            if not self.p.auth.family_valid(route['uid'], route['family']):
                raise PermissionError('The linked speaker account is unavailable.')
            self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_owned_routes VALUES(?,?,?,?,?)',
                (route['family'], route['device'], route['queue'], route['coordinator'],
                 json.dumps(route, separators=(',', ':'))))

    def lease(self, user, queue, occurrence, *, fresh):
        """Pure database lease check; called atomically by the media adapter."""
        row = self.a.db.execute('SELECT state FROM alexa_sonos_owned_routes WHERE queue=? AND family=?',
                                (queue, user['family'])).fetchone()
        route = json.loads(row[0]) if row else {}
        if not row:
            # One bounded previous generation may still be the exact PLAYING
            # physical source while its inactive replacement is prepared.
            holder = self.a.db.execute('''SELECT state FROM alexa_sonos_owned_routes
                WHERE family=? AND json_extract(state,'$.preparation.previous.queue')=?''',
                (user['family'], queue)).fetchone()
            if holder:
                holder = json.loads(holder[0]); prep = holder.get('preparation', {})
                switching = isinstance(holder.get('pending'), dict) and holder['pending'].get('action') == 'SetAVTransportURI'
                if (holder.get('mode') in MODES and holder.get('intent', {}).get('phase') == 'staging'
                        and prep.get('phase') in PRESELECT_PHASES
                        and not prep.get('selected_runtime') and not prep.get('irreversible') and not switching):
                    route = prep.get('previous', {})
        if (route.get('uid') != user['id'] or route.get('mode') not in MODES
                or (fresh and not 0 < route.get('lease', 0) - self.clock() <= LEASE_SECONDS)
                or (occurrence is not None and not any(entry['occurrence'] == occurrence
                    for entry in route.get('entries', [])))):
            raise PermissionError('The owned speaker lease is unavailable.')
        self.slots.check(route)
        return {key: route[key] for key in ('device', 'coordinator', 'epoch')}

    def detach(self, route, reason):
        with self.a.transaction():
            self.deny_preparation_request(route)
            self.import_cached_requests(route)
        self.cancel_transport_intent(route, persist=False)
        route.update(mode='detached', lease=0, pending=None)
        with self.a.transaction():
            # Revocation can cascade-delete the family while a read is in
            # flight. Never recreate it or overwrite a newer generation.
            self.a.db.execute('''UPDATE alexa_sonos_owned_routes SET state=?
                WHERE family=? AND device=? AND queue=?''',
                (json.dumps(route, separators=(',', ':')), route['family'], route['device'], route['queue']))
        logging.warning('Alexa Sonos owned queue detached: reason=%s', reason)

    def cancel_transport_intent(self, route, *, persist=True):
        """Cancel one command without changing its source or sending transport."""
        intent = route.pop('transport_intent', None)
        if intent:
            if isinstance(intent, dict) and re.fullmatch(r'[a-f0-9]{64}', str(intent.get('request', ''))):
                route['requests'][intent['request']] = dict(UNCONFIRMED)
                with self.a.transaction():
                    self.transport_result(route, intent, UNCONFIRMED)
            if persist:
                self.save(route)

    def transport_record(self, family, device, request):
        with self.a.lock:
            row = self.a.db.execute('''SELECT device,queue,epoch,result FROM alexa_sonos_transport_requests
                WHERE family=? AND device=? AND request=?''', (family, device, digest(request))).fetchone()
            if row:
                return dict(row)
            rows = list(self.a.db.execute('''SELECT device,queue,epoch,result FROM alexa_sonos_transport_requests
                WHERE family=? AND request=?''', (family, digest(request))))
            if len(rows) == 1:
                return dict(rows[0])
            return ({'device': None, 'queue': None, 'epoch': None, 'result': json.dumps(UNCONFIRMED)}
                    if rows else None)

    def import_cached_requests(self, route, *, exclude=()):
        """Import hashes only, never cached AudioPlayer directives or URLs."""
        if not self.a.db.execute('SELECT 1 FROM native_families WHERE id=?', (route['family'],)).fetchone():
            return True
        for request in route.get('requests', {}):
            if request in exclude or not re.fullmatch(r'[a-f0-9]{64}', request):
                continue
            if self.a.db.execute('SELECT 1 FROM alexa_sonos_transport_requests WHERE family=? AND request=?',
                                 (route['family'], request)).fetchone():
                continue
            count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_transport_requests WHERE family=?',
                                      (route['family'],)).fetchone()[0]
            if count >= MAX_TRANSPORT_REQUESTS:
                return False  # Do not discard the only remaining cache evidence.
            cached = route['requests'][request]
            # These fixed mode acknowledgements grant no transport authority.
            # Preserve their exact duplicate response, but import unknown text,
            # URLs, directives and unfinished controls only as terminal denial.
            mode_messages = {'Loop off will apply after the songs already queued.'}
            mode_messages.update(action + ' will apply after the song already queued.'
                                 for action in ('Loop on', 'Shuffle on', 'Shuffle off'))
            inert_mode = (isinstance(cached, dict) and set(cached) == {'message', 'mode_pending'}
                and isinstance(cached['message'], str) and cached['message'] in mode_messages
                and type(cached['mode_pending']) is bool)
            self.a.db.execute('INSERT INTO alexa_sonos_transport_requests VALUES(?,?,?,?,?,?)',
                (route['family'], route['device'], request, route['queue'], route['epoch'],
                 json.dumps(cached if inert_mode else UNCONFIRMED)))
        return True

    def deny_preparation_request(self, route, request=None):
        request = request or route.get('preparation', {}).get('request')
        if not isinstance(request, str) or not request or not self.a.db.execute(
                'SELECT 1 FROM native_families WHERE id=?', (route['family'],)).fetchone():
            return
        _, result = self.remember_transport(route, request, UNCONFIRMED)
        old = self.transport_record(route['family'], route['device'], request)
        if old and old['queue'] == route['queue'] and old['epoch'] == route['epoch']:
            self.transport_result(route, {'request': digest(request), 'queue': route['queue'],
                'epoch': route['epoch']}, UNCONFIRMED)
        route['requests'][digest(request)] = dict(UNCONFIRMED)

    @staticmethod
    def cached_control(result):
        allowed = {'message', 'control_pending', 'control_unconfirmed', 'mode_pending'}
        return result if isinstance(result, dict) and not set(result) - allowed else dict(UNCONFIRMED)

    def transport_result(self, route, intent, result):
        self.a.db.execute('''UPDATE alexa_sonos_transport_requests SET result=?
            WHERE family=? AND device=? AND request=? AND queue=? AND epoch=?
              AND json_extract(result,'$.control_pending')=1''',
            (json.dumps(result), route['family'], route['device'], intent['request'], intent.get('queue'), intent.get('epoch')))

    def remember_transport(self, route, request, result):
        """Keep accepted IDs across generations without evicting old fences."""
        old = self.transport_record(route['family'], route['device'], request)
        if old:
            return False, (json.loads(old['result']) if old['device'] == route['device'] else dict(UNCONFIRMED))
        count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_transport_requests WHERE family=?',
                                  (route['family'],)).fetchone()[0]
        if count >= MAX_TRANSPORT_REQUESTS:
            return False, dict(UNCONFIRMED)
        self.a.db.execute('INSERT INTO alexa_sonos_transport_requests VALUES(?,?,?,?,?,?)',
            (route['family'], route['device'], digest(request), route['queue'], route['epoch'], json.dumps(result)))
        return True, dict(result)

    def settle_transport(self, route, actual, entry):
        """Read-only completion of an already-consumed transmission permission."""
        intent = route.get('transport_intent')
        if not intent:
            return None
        if not isinstance(intent, dict):
            self.cancel_transport_intent(route)
            return dict(UNCONFIRMED)
        with self.a.lock:
            holder = self.a.db.execute('SELECT queue,state FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                                      (route['family'], route['device'])).fetchone()
            current = json.loads(holder['state']) if holder else {}
        if (not holder or holder['queue'] != route['queue'] or current.get('epoch') != route['epoch']
                or current.get('mode') not in MODES
                or current.get('transport_intent', {}).get('request') != intent.get('request')):
            # An old in-memory callback cannot overwrite a newer/cancelled or
            # permanently detached durable generation merely by observing it.
            with self.a.transaction():
                self.transport_result(route, intent, UNCONFIRMED)
            route.pop('transport_intent', None)
            return dict(UNCONFIRMED)
        desired = {'resume': 'PLAYING', 'pause': 'PAUSED_PLAYBACK', 'stop': 'STOPPED'}
        identity = ('queue', 'epoch', 'device', 'coordinator', 'native', 'owner', 'context')
        valid = (route.get('mode') in MODES and intent.get('sent') is True
            and isinstance(intent.get('action'), str) and intent['action'] in desired
            and re.fullmatch(r'[a-f0-9]{64}', str(intent.get('request', ''))) is not None
            and intent.get('desired') == desired[intent['action']]
            and all(intent.get(key) == route.get(key) for key in identity)
            and type(intent.get('created')) in (int, float) and type(intent.get('until')) in (int, float)
            and 0 < intent['until'] - intent['created'] <= TRANSPORT_SECONDS
            and intent['created'] <= self.clock() < intent['until']
            and intent.get('source') == actual['source'] == self.queue_uri(route)
            and intent.get('occurrence') == entry['occurrence']
            and intent.get('uri_digest') == digest(actual['uri'])
            and intent.get('fence') == actual.get('queue_fence') and not route.get('pending'))
        if intent.get('preparing'):
            prep = route.get('preparation', {})
            valid = valid and (prep.get('phase') in ('play', 'complete')
                and digest(prep.get('request', '')) == intent.get('request'))
        if not valid:
            self.cancel_transport_intent(route)
            return dict(UNCONFIRMED)
        if intent.get('goal_confirmed') and actual['state'] != intent['desired']:
            self.cancel_transport_intent(route)
            return dict(UNCONFIRMED)
        if intent.get('observed_transition') and actual['state'] not in ('TRANSITIONING', intent['desired']):
            self.cancel_transport_intent(route)
            return dict(UNCONFIRMED)
        route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
        if actual['state'] == intent['desired']:
            if intent.get('preparing'):
                # Setup and its public result must publish atomically later.
                # Internal goal proof alone never completes the public request.
                intent['goal_confirmed'] = True; self.save(route)
                return dict(PENDING)
            result = {'message': 'Okay.'}
            with self.a.transaction():
                self.transport_result(route, intent, result)
                route['requests'][intent['request']] = result
                route.pop('transport_intent'); self.save(route)
            return result
        # TRANSITIONING, the unchanged old state, and an unacknowledged write
        # remain pending only until the ORIGINAL deadline. Never retransmit.
        if actual['state'] == 'TRANSITIONING':
            intent['observed_transition'] = True
        self.save(route)
        return dict(PENDING)

    def start_transport(self, route, actual, entry, data, desired, *, preparing=False):
        """Persist one-use transport permission before possibly transmitting."""
        request = digest(data['request_id'])
        intent = {key: route[key] for key in
            ('queue', 'epoch', 'device', 'coordinator', 'native', 'owner', 'context')}
        created = self.clock()
        intent.update(request=request, action=data['action'], desired=desired,
            occurrence=entry['occurrence'], source=actual['source'], uri_digest=digest(actual['uri']),
            fence=actual['queue_fence'], created=created, until=created + TRANSPORT_SECONDS,
            sent=True)
        if preparing:
            intent.update(preparing=True, until=min(intent['until'], route['preparation']['authorized_until']))
        # A crash after this commit is an unknown outcome, even if no request
        # reached the receiver. No future caller may spend this permission again.
        with self.a.transaction():
            holder = self.a.db.execute('SELECT queue,state FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                                      (route['family'], route['device'])).fetchone()
            current = json.loads(holder['state']) if holder else {}
            if (not holder or holder['queue'] != route['queue'] or current.get('epoch') != route['epoch']
                    or current.get('mode') not in MODES):
                return dict(UNCONFIRMED)
            created, result = self.remember_transport(route, data['request_id'], PENDING)
            if not created:
                route['requests'][request] = result; self.save(route)
                return result
            route['transport_intent'] = intent
            self.save(route)
        try:
            self.source_same(route, actual)
            if self.clock() >= intent['until']:
                self.cancel_transport_intent(route)
                return dict(UNCONFIRMED)
        except FAILURES:
            self.cancel_transport_intent(route)
            try:
                self.verify(route)
            except FAILURES:
                pass
            raise
        try:
            self.rpc(route, {'resume': 'Play', 'pause': 'Pause', 'stop': 'Stop'}[data['action']],
                     {'Speed': '1'} if data['action'] == 'resume' else {})
        except FAILURES:
            pass  # Unknown outcome: exact readback or the fixed deadline decides.
        try:
            after, current = self.verify(route)
        except PermissionError:
            return dict(UNCONFIRMED)
        except FAILURES:
            return dict(PENDING)
        return self.settle_transport(route, after, current)

    def players(self):
        # Coordinator UUIDs come only from validated household topology, not
        # room labels or a guessed address. A missing/expired topology suspends.
        return {row['coordinator']: row for row in self.observer.players
                if re.fullmatch(r'RINCON_[A-Fa-f0-9]{12,24}', row.get('coordinator', ''))}

    def rpc(self, route, action, values=None, *, queue=False):
        player = self.players().get(route['coordinator'])
        if not player:
            raise ValueError('The Sonos coordinator is unavailable.')
        deadline = min(self.monotonic() + 1.5, getattr(self.local, 'deadline', float('inf')))
        return self.send(player['address'], action, values or {}, deadline, queue=queue)

    def read(self, route):
        position = self.rpc(route, 'GetPositionInfo')
        media = self.rpc(route, 'GetMediaInfo')
        transport = self.rpc(route, 'GetTransportInfo')
        state = transport.get('CurrentTransportState')
        if state not in ('PLAYING', 'PAUSED_PLAYBACK', 'STOPPED', 'TRANSITIONING'):
            raise ValueError('The Sonos transport is unavailable.')
        result = {'uri': position.get('TrackURI', ''), 'source': media.get('CurrentURI', ''),
                'position': seconds(position.get('RelTime')), 'duration': seconds(position.get('TrackDuration')),
                'track': number(position.get('Track', '0')), 'state': state}
        cloud = cloud_source(result['source'], media.get('CurrentURIMetaData', ''), route['coordinator'])
        if cloud is not None:
            if transport.get('CurrentTransportStatus') != 'OK':
                raise ValueError('The cloud speaker transport is unavailable.')
            result['cloud_source'] = cloud
        return result

    def owner(self, route):
        reply = self.rpc(route, 'AttachQueue', {'QueueOwnerID': route.get('owner', OWNER_PREFIX + route['epoch'])}, queue=True)
        if (number(reply.get('QueueID', ''), positive=True) != route['native']
                or reply.get('QueueOwnerContext') != route['context']):
            raise PermissionError('The Sonos queue owner changed.')

    def browse(self, route):
        reply = self.rpc(route, 'Browse', {'QueueID': route['native'],
            'StartingIndex': 0, 'RequestedCount': 32}, queue=True)
        total = number(reply.get('TotalMatches', ''))
        count = number(reply.get('NumberReturned', ''))
        raw = reply.get('Result', '')
        if len(raw) > 131072 or '<!DOCTYPE' in raw.upper() or '<!ENTITY' in raw.upper():
            raise ValueError('Invalid Sonos queue content.')
        tree = ET.fromstring(raw)
        uris = [node.findtext('{*}res') or '' for node in tree]
        if count != len(uris) or total != count or total > 10:
            raise PermissionError('The Sonos queue was edited.')
        return uris, number(reply.get('UpdateID', ''))

    def item_uri(self, route, entry, role='audio'):
        return self.playback.media_url(self.user(route), route['queue'], entry['occurrence'], role)

    def expected(self, route):
        return [self.playback.retained_url(self.user(route), route['queue'], entry['occurrence'], 'audio')
                for entry in route['entries']]

    def queue_uri(self, route):
        return 'x-rincon-queue:' + route['coordinator'] + '#' + str(route['native'])

    def source_same(self, route, proof):
        self.playback.valid_user(self.user(route))
        legacy = route.get('legacy_claims')
        if legacy and route.get('intent', {}).get('phase') == 'staging':
            state = self.legacy_state(legacy)
            current = state.get('current') or {}
            if not self.p.item_valid(legacy) or current.get('token') != legacy['item']:
                raise PermissionError('The Alexa selection changed during preparation.')
            control = state.get('last_control', {})
            baseline = route.get('preparation', {}).get('control', control)
            if control != baseline:
                raise PermissionError('The Alexa intent changed during preparation.')
        actual = self.read(route)
        if digest(actual['uri']) != digest(proof['uri']) or actual['source'] != proof['source']:
            raise PermissionError('The Sonos source changed.')
        if actual['state'] != proof['state']:
            raise SourceStateChanged('The Sonos transport intent changed.')
        if (proof.get('cloud_source') is not None
                and (actual.get('cloud_source') != proof['cloud_source'] or actual['track'] != proof['track'])):
            raise PermissionError('The external Sonos cloud queue occurrence changed.')
        prep = route.get('preparation', {})
        if prep.get('previous') and prep.get('position_at') is not None:
            expected = proof['position'] + (max(0, self.clock() - prep['position_at'])
                if proof['state'] == 'PLAYING' else 0)
            if abs(actual['position'] - expected) > 4:
                raise PermissionError('The Sonos position changed during preparation.')
        fence = proof.get('queue_fence')
        if fence:
            selected = dict(route, native=fence['native'], owner=fence['owner'], context=fence['context'])
            self.owner(selected)
            uris, update = self.browse(selected)
            if update != fence['update'] or [digest(uri) for uri in uris] != fence['digests']:
                raise PermissionError('The selected Sonos queue changed during preparation.')
            previous = route.get('preparation', {}).get('previous')
            if previous and route['mode'] in MODES and actual['source'] == self.queue_uri(previous):
                with self.a.transaction():
                    current = self.a.db.execute('SELECT queue FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                                               (route['family'], route['device'])).fetchone()
                    if not current or current['queue'] != route['queue']:
                        raise PermissionError('The speaker preparation generation changed.')
                    previous.update(lease=self.clock() + LEASE_SECONDS, seen=self.clock(),
                        offset=actual['position'], duration=actual['duration'], transport=actual['state'])
                    self.save(route)
        return actual

    def verify(self, route):
        try:
            return self.verify_owned(route)
        except PermissionError:
            # A definitive source/owner/item mismatch cancels every cached
            # media lease immediately. Unavailable reads merely time out.
            self.detach(route, 'ownership')
            raise

    def verify_owned(self, route):
        self.playback.valid_user(self.user(route))
        actual = self.read(route)
        if actual['source'] != self.queue_uri(route):
            self.detach(route, 'source')
            raise PermissionError('The Sonos source changed.')
        self.owner(route)
        uris, update = self.browse(route)
        self.reconcile(route, uris, update, actual=actual)
        if uris != self.expected(route) or update != route['update']:
            self.detach(route, 'queue')
            raise PermissionError('The Sonos queue was edited.')
        if not 1 <= actual['track'] <= len(route['entries']) or actual['uri'] != uris[actual['track'] - 1]:
            raise PermissionError('The Sonos item is unavailable.')
        self.slots.confirm(route, uris, update)
        entry = route['entries'][actual['track'] - 1]
        route.update(current=entry['occurrence'], seen=self.clock(), lease=self.clock() + LEASE_SECONDS,
            offset=actual['position'], duration=actual['duration'], transport=actual['state'])
        self.save(route)
        self.playback.renew(self.user(route), route['queue'])
        actual['queue_fence'] = {'native': route['native'], 'owner': route['owner'],
            'context': route['context'], 'update': update, 'digests': [digest(uri) for uri in uris]}
        return actual, entry

    def reconcile(self, route, uris, update, *, actual=None):
        """Reconcile a persisted queue mutation before classifying user edits."""
        pending = route.get('pending')
        if not isinstance(pending, dict) or pending.get('action') not in ('AddURI', 'RemoveTrackRange'):
            return
        before, after = pending['before'], pending['after']
        def urls(entries):
            return [self.playback.retained_url(self.user(route), route['queue'], entry['occurrence'], 'audio')
                    for entry in entries]
        if uris == urls(before) and update == pending['update']:
            chosen = before
        elif uris == urls(after) and (update == (pending['update'] + 1) % 4294967296
                or type(pending.get('acknowledged_update')) is int and update == pending['acknowledged_update']):
            chosen = after
        else:
            raise PermissionError('The interrupted Sonos write cannot be reconciled.')
        if chosen is after and pending.get('preserve_uri'):
            if (not actual or actual['uri'] != pending['preserve_uri']
                    or not 1 <= actual['track'] <= len(after)
                    or after[actual['track'] - 1]['occurrence'] != pending.get('preserve_occurrence')):
                raise PermissionError('The speaker moved during interrupted history pruning.')
        with self.a.transaction():
            if chosen is after and pending.get('logical_cutoff') is not None:
                self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal>?',
                                  (route['queue'], pending['logical_cutoff']))
            route.update(entries=chosen, update=update, pending=None)
            self.save(route)

    def before_write(self, route, action, values, *, queue=False, proof=None, after_entries=None,
                     logical_cutoff=None, preserve_current=None, preserve_occurrence=None):
        # Account revocation and user source changes are rechecked immediately
        # before every mutation. Intent survives a crash or missing SOAP reply.
        actual = self.source_same(route, proof) if proof is not None else self.verify(route)[0]
        if preserve_current is not None and (actual['uri'] != preserve_current
                or not after_entries or preserve_current not in [self.playback.retained_url(self.user(route),
                    route['queue'], row['occurrence'], 'audio') for row in after_entries]):
            raise SourceStateChanged('The speaker moved during history pruning.')
        if proof is not None and action == 'SetAVTransportURI':
            # Staging writes do not select a source. Re-prove the complete
            # destination owner/list/update after the final AddURI response and
            # before selecting it; a staging edit must never reach playback.
            self.owner(route)
            uris, update = self.browse(route)
            if uris != self.expected(route) or update != route['update']:
                raise PermissionError('The prepared Sonos queue changed.')
            self.source_same(route, proof)
            if route.get('preparation'):
                route['preparation']['selected_runtime'] = self.runtime
        route['pending'] = {'action': action}
        if after_entries is not None:
            route['pending'].update(before=list(route['entries']), after=list(after_entries), update=route['update'])
            if preserve_current is not None:
                route['pending'].update(preserve_uri=preserve_current, preserve_occurrence=preserve_occurrence)
            if logical_cutoff is not None:
                route['pending']['logical_cutoff'] = logical_cutoff
            self.slots.begin(route, action, self.expected(route),
                [self.playback.retained_url(self.user(route), route['queue'], entry['occurrence'], 'audio')
                 for entry in after_entries], route['update'], values=values)
        self.save(route)
        reply = self.rpc(route, action, values, queue=queue)
        # Queue mutation acknowledgement is applied atomically by its caller.
        if after_entries is None:
            route['pending'] = None
        self.save(route)
        return reply

    def confirm_write(self, route, entries, update, *, acknowledged=True):
        """Remember only the exact physical result, independent of logical GC."""
        try:
            self.owner(route)
            uris, actual_update = self.browse(route)
            expected = [self.playback.retained_url(self.user(route), route['queue'], entry['occurrence'], 'audio')
                        for entry in entries]
            if uris != expected or actual_update != update:
                raise PermissionError('The Sonos queue write changed unexpectedly.')
            with self.a.transaction():
                self.slots.confirm(route, uris, actual_update, acknowledged=acknowledged)
                if acknowledged and isinstance(route.get('pending'), dict):
                    # Save the validated ACK and physical result atomically.
                    # Restart need not guess a one-step UpdateID increment if
                    # the receiver acknowledged a different exact value.
                    route['pending']['acknowledged_update'] = actual_update
                    self.save(route)
        except PermissionError:
            self.detach(route, 'queue-write')
            raise

    def rich_item(self, route, entry):
        row = self.playback.metadata(entry['track'])
        value = {'url': self.item_uri(route, entry), 'title': row['title'], 'subtitle': row['artist'],
                 'album': row['album'], 'artwork': self.item_uri(route, entry, 'artwork')}
        # Bounded occurrence metadata reads happen outside the accounts lock.
        tid = entry['track']
        reader = getattr(self.p.s.library, 'technical', None)
        duration = row.get('duration')
        if not duration and callable(reader):
            key = (tid, entry['occurrence'])
            with self.details.lock:
                future = self.details.duration_reads.get(key)
                if future is None and len(self.details.duration_reads) >= 64:
                    old = next((key for key, job in self.details.duration_reads.items() if job.done()), None)
                    if old is not None:
                        self.details.duration_reads.pop(old)
                if future is None and len(self.details.duration_reads) < 64:
                    if self.details.duration_worker is None:
                        from concurrent.futures import ThreadPoolExecutor
                        self.details.duration_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix='owned-sonos-details')
                    future = self.details.duration_worker.submit(reader, tid)
                    self.details.duration_reads[key] = future
            try:
                details = future.result(timeout=0.15) if future else {}
                duration = details.get('duration') if isinstance(details, dict) else None
            except Exception:
                duration = None
        if type(duration) in (int, float) and 0 < duration <= 86400 and math.isfinite(duration):
            value['durationInSeconds'] = max(1, round(duration))
        self.playback.valid_user(self.user(route))
        return value

    def add(self, route, entry, *, proof=None):
        try:
            if proof is None:
                proof, _ = self.verify(route)
            else:
                self.source_same(route, proof)
            old_expected = self.expected(route)
            before = list(route['entries'])
            route['entries'].append(entry)
            route['pending'] = {'action': 'AddURI', 'before': before,
                                'after': list(route['entries']), 'update': route['update']}
            self.save(route)
            # Mint only after the old-list preflight; renew() deliberately
            # drops grants whose occurrence is outside the retained ledger.
            uri = self.item_uri(route, entry)
            item = self.rich_item(route, entry)
            self.source_same(route, proof)
            self.owner(route)
            physical, update = self.browse(route)
            if physical != old_expected or update != route['update']:
                raise PermissionError('The Sonos queue changed during preparation.')
            values = {'QueueID': route['native'], 'UpdateID': route['update'], 'EnqueuedURI': uri,
                'EnqueuedURIMetaData': metadata(item),
                'DesiredFirstTrackNumberEnqueued': len(route['entries']), 'EnqueueAsNext': 0}
            self.slots.begin(route, 'AddURI', old_expected, self.expected(route), route['update'])
            if proof.get('cloud_source') is not None:
                # The external cloud queue can replace its context or current
                # occurrence while destination ownership is being read back.
                self.source_same(route, proof)
            reply = self.rpc(route, 'AddURI', values, queue=True)
            update = number(reply.get('NewUpdateID', ''))
            if (number(reply.get('NumTracksAdded', '')) != 1
                    or number(reply.get('NewQueueLength', '')) != len(route['entries'])
                    or number(reply.get('FirstTrackNumberEnqueued', '')) != len(route['entries'])):
                raise QueueWriteUncertain('AddURI')
            self.confirm_write(route, route['entries'], update)
        except QueueWriteUncertain:
            # An exact bounded readback can reconcile a missing AddURI reply.
            # An absent or duplicated row must never trigger a blind retry.
            self.owner(route)
            uris, update = self.browse(route)
            if uris != self.expected(route):
                raise
            self.slots.confirm(route, uris, update)
        route.update(update=update, pending=None)
        self.save(route)

    def legacy_state(self, claims):
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                    (claims['f'], claims['d'])).fetchone()
        return json.loads(row[0]) if row else {}

    def install(self, user, device, coordinator, selection, proof, *, request, index=0,
                legacy=None, aliases=(), play=True, offset=None, legacy_claims=None, legacy_requests=()):
        old = next((row for row in self.load_routes() if row['family'] == user['family'] and row['device'] == device), None)
        if old:
            with self.a.transaction():
                if not self.import_cached_requests(old, exclude={digest(request)}):
                    raise PermissionError('The speaker command history is full.')
        epoch = secrets.token_hex(16)
        with self.a.transaction():
            # Remove only unowned/closed generations. A paused live route is
            # retained regardless of media/base expiry, including after restart.
            self.a.db.execute('''DELETE FROM speaker_queues WHERE protocol='alexa-sonos' AND family=?
                AND id NOT IN (SELECT queue FROM alexa_sonos_owned_routes WHERE family=?
                  AND json_extract(state,'$.mode') IN ('preparing','active','paused','stopped','ended','uncertain')
                  UNION SELECT json_extract(state,'$.preparation.previous.queue') FROM alexa_sonos_owned_routes
                  WHERE family=? AND json_type(state,'$.preparation.previous.queue')='text')''',
                (user['family'], user['family'], user['family']))
        queue = self.playback.create(user, selection['ids'], label=selection['label'],
            request=request, content_id='alexa-local:' + epoch, channel=selection.get('channel'))
        with self.a.lock:
            center = dict(self.a.db.execute('SELECT * FROM speaker_queue_items WHERE queue=? AND ordinal=?',
                                            (queue, index)).fetchone())
        # Begin with the actual selected occurrence, never a retained Previous
        # item. A crash after SetAVTransportURI cannot expose the wrong song.
        window = self.playback.window(user, queue, center['occurrence'], previous=0, upcoming=1)
        route = {'uid': user['id'], 'family': user['family'], 'device': device, 'coordinator': coordinator,
            'epoch': epoch, 'queue': queue, 'native': 0, 'update': 0, 'entries': [],
            'current': center['occurrence'], 'mode': 'preparing', 'lease': self.clock() + LEASE_SECONDS,
            'setup_complete': False,
            'aliases': list(dict.fromkeys([device] + list(aliases))), 'legacy': legacy or [],
            'legacy_claims': legacy_claims,
            'label': selection['label'], 'requests': {digest(request): dict(PENDING)}, 'pending': None, 'seen': self.clock(),
            'loop': selection.get('loop', False), 'shuffle': selection.get('shuffle', False),
            'original_ids': list(selection.get('original', selection['ids'])),
            'loop_ids': list(selection.get('loop_order', selection['ids'])),
            'loop_start': len(selection['ids']), 'initial_ids': list(selection['ids']),
            'played_before': list(selection.get('played_before', [])),
            'cycle_orders': {}, 'finite_horizon': None if selection.get('loop') or selection.get('channel')
                else len(selection['ids']) - 1}
        route['intent'] = {'occurrence': center['occurrence'],
                           'offset': proof['position'] if offset is None else offset,
                           'play': play, 'phase': 'staging'}
        route['requests'].update({key: {'message': 'Okay.'} for key in list(legacy_requests)[-12:]})
        route['requests'] = dict(list(route['requests'].items())[-12:])
        route['preparation'] = {'phase': 'slots', 'proof': proof, 'items': window['items'],
            'request': request, 'play': play, 'offset': offset, 'runtime': self.runtime,
            'authorized_until': self.clock() + 30,
            'position_at': self.clock(),
            'old_queue': old['queue'] if old else None,
            'control': self.legacy_state(legacy_claims).get('last_control', {}) if legacy_claims else {}}
        if old and old.get('native') and not old.get('preparation') and proof['source'] == self.queue_uri(old):
            # A single last-complete snapshot, never a recursive transition
            # chain. Existing lease and immutable media binding remain intact.
            route['preparation']['previous'] = old
            route.update({key: old[key] for key in ('slot', 'native', 'owner', 'context', 'update')})
            route['preparation'].update(phase='stop', before_uris=self.expected(old))
        self.save(route)
        return self.prepare(route)

    def rollback_preparation(self, route):
        """Restore one previous generation only while it is still the source."""
        prep = route.get('preparation', {})
        previous = prep.get('previous')
        switching = isinstance(route.get('pending'), dict) and route['pending'].get('action') == 'SetAVTransportURI'
        if (route.get('mode') not in MODES or not previous or route.get('intent', {}).get('phase') != 'staging'
                or prep.get('phase') not in PRESELECT_PHASES
                or prep.get('selected_runtime') or prep.get('irreversible') or switching):
            return None
        with self.a.lock:
            holder = self.a.db.execute('SELECT queue,state FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                                      (route['family'], route['device'])).fetchone()
            if (not holder or holder['queue'] != route['queue']
                    or json.loads(holder['state']).get('mode') not in MODES):
                raise PermissionError('The speaker preparation is permanently fenced.')
        self.playback.valid_user(self.user(previous))
        if previous.get('preparation'):
            raise PermissionError('A recursive speaker transition is unavailable.')
        actual = self.read(previous)
        source = self.queue_uri(previous)
        if actual['source'] != source:
            raise PermissionError('The previous Sonos source is unavailable.')
        self.slots.check(previous)
        fence = prep['proof'].get('queue_fence', {})
        if any(fence.get(key) != previous.get(key) for key in ('native', 'owner', 'context')):
            raise PermissionError('The previous Sonos owner proof changed.')
        self.owner(previous)
        uris, update = self.browse(previous)
        if (update != previous['update'] or update != fence.get('update')
                or [digest(uri) for uri in uris] != fence.get('digests')
                or len(uris) != len(previous['entries'])):
            raise PermissionError('The previous Sonos queue was edited.')
        actual = self.read(previous)
        if (actual['source'] != source or not 1 <= actual['track'] <= len(uris)
                or actual['uri'] != uris[actual['track'] - 1]):
            raise PermissionError('The previous Sonos occurrence is unavailable.')
        self.slots.check(previous)
        previous.update(current=previous['entries'][actual['track'] - 1]['occurrence'],
            offset=actual['position'], duration=actual['duration'], transport=actual['state'],
            lease=self.clock() + LEASE_SECONDS, seen=self.clock())
        previous['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
        previous['requests'].update({key: {'message': 'The earlier speaker request was cancelled.'}
            for key in route['requests'] if key not in previous['requests']})
        previous['requests'] = dict(list(previous['requests'].items())[-12:])
        with self.a.transaction():
            holder = self.a.db.execute('SELECT queue,state FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                                      (route['family'], route['device'])).fetchone()
            if (not holder or holder['queue'] != route['queue']
                    or json.loads(holder['state']).get('mode') not in MODES):
                raise PermissionError('The speaker preparation is permanently fenced.')
            self.deny_preparation_request(route)
            if not self.import_cached_requests(route):
                raise PermissionError('The speaker command history is full.')
            self.save(previous)
            row = self.a.db.execute('SELECT state FROM speaker_queues WHERE id=?', (route['queue'],)).fetchone()
            if row:
                state = json.loads(row[0]); state['closed'] = True
                self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?', (json.dumps(state), route['queue']))
        return previous

    def staging_content(self, route):
        """Reconcile an interrupted staging mutation before issuing another."""
        self.owner(route)
        uris, update = self.browse(route)
        self.reconcile(route, uris, update)
        if uris != self.expected(route) or update != route['update']:
            raise PermissionError('The prepared Sonos queue changed.')
        self.slots.confirm(route, uris, update)

    def previous_actual(self, route):
        """Read the still-owned previous generation without replacing its holder."""
        prep = route['preparation']; previous = prep['previous']
        if prep.get('irreversible') or route['mode'] == 'detached':
            raise PermissionError('The previous generation is permanently fenced.')
        self.playback.valid_user(self.user(previous))
        self.slots.check(previous)
        actual = self.read(previous)
        self.owner(previous)
        uris, update = self.browse(previous)
        if (actual['source'] != self.queue_uri(previous) or update != previous['update']
                or uris != prep['before_uris'] or not 1 <= actual['track'] <= len(uris)
                or actual['uri'] != uris[actual['track'] - 1]):
            raise PermissionError('The previous speaker source changed.')
        actual['queue_fence'] = dict(native=previous['native'], owner=previous['owner'],
            context=previous['context'], update=update, digests=[digest(uri) for uri in uris])
        previous.update(current=previous['entries'][actual['track'] - 1]['occurrence'],
            lease=self.clock() + LEASE_SECONDS, seen=self.clock(), offset=actual['position'],
            duration=actual['duration'], transport=actual['state'])
        self.save(route)
        return actual

    def rebuild_source(self, route):
        """A destructive rebuild may observe its own empty stopped queue only."""
        prep = route['preparation']
        self.playback.valid_user(self.user(route)); self.slots.check(route)
        actual = self.read(route)
        self.owner(route)
        uris, update = self.browse(route)
        self.reconcile(route, uris, update, actual=actual)
        if (actual['source'] != self.queue_uri(route) or actual['state'] != 'STOPPED'
                or update != route['update'] or uris != self.expected(route)
                or uris and (actual['track'] != 1 or actual['uri'] != uris[0])
                or not uris and actual['uri'] or actual['position'] > 4):
            raise PermissionError('The stopped speaker rebuild changed.')
        actual['queue_fence'] = dict(native=route['native'], owner=route['owner'],
            context=route['context'], update=update, digests=[digest(uri) for uri in uris])
        prep.update(proof=actual, position_at=self.clock())
        self.slots.confirm(route, uris, update)
        route.update(lease=self.clock() + LEASE_SECONDS, seen=self.clock())
        self.save(route)
        return actual

    def clear_step(self, route):
        """Fence the old epoch before a destructive, journaled one-handle edit."""
        prep = route['preparation']; previous = prep.get('previous')
        if not prep.get('irreversible'):
            if previous:
                self.source_same(route, prep['proof'])
                proof = self.previous_actual(route)
                if proof['state'] != 'STOPPED':
                    raise SourceStateChanged('The previous speaker is no longer stopped.')
                prep['proof'] = proof
            else:
                self.source_same(route, prep['proof'])
            # This boundary and reservation transfer commit before any removal.
            # Even a lost reply with the same #queue URI cannot resurrect old media.
            try:
                with self.a.transaction():
                    prep['irreversible'] = True
                    route['lease'] = 0
                    self.save(route)
                    if previous:
                        self.slots.rebind(route, previous)
            except Exception:
                # The enclosing transaction rolls both the marker and SQL
                # reservation back. Do not later save an in-memory-only fence.
                prep.pop('irreversible', None)
                raise
        self.playback.valid_user(self.user(route)); self.slots.check(route)
        self.owner(route)
        uris, update = self.browse(route)
        before = prep['before_uris']; pending = route.get('pending')
        if isinstance(pending, dict) and pending.get('rebuild_clear'):
            if not uris and (update == (pending['update'] + 1) % 4294967296
                    or update == pending.get('acknowledged_update')):
                if previous:
                    actual = self.read(route)
                    if actual['source'] != self.queue_uri(route) or actual['state'] != 'STOPPED' or actual['uri']:
                        raise PermissionError('The stopped speaker clear changed.')
                else:
                    self.source_same(route, prep['proof'])
                self.slots.confirm(route, [], update,
                    acknowledged=update == pending.get('acknowledged_update'))
                route.update(entries=[], update=update, pending=None)
                prep['phase'] = 'items'; self.save(route)
                return
            if uris != before or update != pending['update']:
                raise PermissionError('The interrupted speaker clear is unconfirmed.')
            self.slots.confirm(route, uris, update)
            route['pending'] = None; self.save(route)
            # A known-before result can be retried only under this new explicit
            # intent, never by polling/restarting an uncertain write.
        elif uris != before or update != route['update']:
            raise PermissionError('The speaker rebuild ledger changed.')
        self.source_same(route, prep['proof'])
        if not uris:
            route.update(entries=[], update=update, pending=None)
            prep['phase'] = 'items'; self.save(route)
            return
        values = {'QueueID': route['native'], 'UpdateID': update,
                  'StartingIndex': 1, 'NumberOfTracks': len(uris)}
        with self.a.transaction():
            self.slots.begin(route, 'RemoveTrackRange', uris, [], update, values=values)
            route['pending'] = {'action': 'RemoveTrackRange', 'rebuild_clear': True,
                'before_uris': before, 'update': update}
            self.save(route)
        try:
            reply = self.rpc(route, 'RemoveTrackRange', values, queue=True)
            acknowledged = number(reply.get('NewUpdateID', ''))
            # Remember a valid ACK before later receiver/source reads can fail.
            route['pending']['acknowledged_update'] = acknowledged; self.save(route)
        except QueueWriteUncertain:
            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
            self.save(route)
            raise
        self.owner(route)
        after, actual_update = self.browse(route)
        if after or actual_update != acknowledged:
            raise PermissionError('The speaker clear result changed.')
        if previous:
            actual = self.read(route)
            if actual['source'] != self.queue_uri(route) or actual['state'] != 'STOPPED' or actual['uri']:
                raise PermissionError('The stopped speaker clear changed.')
        else:
            self.source_same(route, prep['proof'])
        self.slots.confirm(route, [], actual_update, acknowledged=True)
        route.update(entries=[], update=actual_update, pending=None)
        prep['phase'] = 'items'; self.save(route)

    def preparation_diagnostic(self, prep, error, outcome):
        phase = prep.get('phase')
        if phase not in PRESELECT_PHASES + ('initial-spare', 'position', 'play', 'complete'):
            phase = 'unknown'
        action = getattr(error, 'action', None)
        if action not in ('CreateQueue', 'AttachQueue', 'Browse', 'AddURI', 'SetAVTransportURI',
                          'Seek', 'Play', 'Stop', 'RemoveTrackRange'):
            action = 'none'
        code = getattr(error, 'code', None)
        code = code if type(code) is int and 100 <= code <= 999 else 'none'
        logging.warning('Alexa Sonos owned preparation %s: phase=%s action=%s code=%s error=%s deadline=%s',
            outcome, phase, action, code, type(error).__name__,
            self.monotonic() >= getattr(self.local, 'deadline', float('inf')))

    def stop_identity(self, route, proof):
        """Bind one pre-boundary Stop to its exact old retained queue."""
        prep = route['preparation']; previous = prep['previous']
        before = prep['before_uris']; fence = proof.get('queue_fence')
        if (not before or len(before) != len(previous['entries']) or not isinstance(fence, dict)
                or any(fence.get(key) != previous.get(key) for key in ('native', 'owner', 'context', 'update'))
                or fence.get('digests') != [digest(uri) for uri in before]
                or proof['source'] != self.queue_uri(previous)
                or type(proof.get('track')) is not int or not 1 <= proof['track'] <= len(before)
                or proof['uri'] != before[proof['track'] - 1]):
            raise PermissionError('The previous speaker list is unavailable.')
        return dict(sent=True, runtime=self.runtime, request=digest(prep['request']),
            queue=route['queue'], epoch=route['epoch'], family=route['family'], device=route['device'],
            coordinator=route['coordinator'], native=previous['native'], owner=previous['owner'],
            context=previous['context'], source=proof['source'], before_uri_digest=digest(proof['uri']),
            first_uri_digest=digest(before[0]), first_occurrence=previous['entries'][0]['occurrence'],
            fence=fence, authorized_until=prep['authorized_until'])

    def fresh_stop(self, route, proof):
        """Read-only validation; a spent or uncertain Stop is never resent."""
        prep = route['preparation']; marker = prep.get('stop_intent')
        expected = self.stop_identity(route, proof); now = self.clock()
        if (not isinstance(marker, dict) or marker.get('sent') is not True
                or any(marker.get(key) != value for key, value in expected.items())
                or type(marker.get('created')) not in (int, float)
                or not marker['created'] <= now < marker['authorized_until']
                or not 0 < marker['authorized_until'] - marker['created'] <= 30
                or prep.get('runtime') != self.runtime or prep.get('waiting_for_intent')):
            raise PermissionError('The one-use speaker stop intent is no longer fresh.')
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_sonos_owned_routes WHERE family=? AND device=?',
                (route['family'], route['device'])).fetchone()
            durable = json.loads(row[0]) if row else {}
            live = durable.get('preparation', {})
            live_marker = live.get('stop_intent')
            if (durable.get('queue') != route['queue'] or durable.get('epoch') != route['epoch']
                    or durable.get('mode') not in MODES or durable.get('intent', {}).get('phase') != 'staging'
                    or live.get('phase') != 'stop' or not isinstance(live_marker, dict)
                    or live_marker.get('sent') is not True or live_marker != marker
                    or live.get('runtime') != self.runtime or live.get('waiting_for_intent')
                    or live.get('authorized_until') != marker['authorized_until']
                    or digest(live.get('request', '')) != marker['request']):
                raise PermissionError('The durable speaker stop generation changed.')
        return marker

    def prepare(self, route):
        """Advance the same single-handle generation within a bounded turn."""
        prep = route['preparation']
        try:
            while True:
                if self.monotonic() + 1.4 >= getattr(self.local, 'deadline', float('inf')):
                    self.save(route); return route
                phase = prep['phase']
                if phase == 'select' and prep.get('selected_runtime'):
                    actual = self.read(route)
                    if actual['source'] == self.queue_uri(route):
                        self.verify(route)
                        route.update(pending=None, mode={'PLAYING': 'active', 'TRANSITIONING': 'active',
                            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']])
                        route['intent']['phase'] = 'selected'
                        prep['phase'] = 'position'; self.save(route); continue
                if phase in PRESELECT_PHASES:
                    # Restart/uncertain writes and expired intents may be read
                    # back by explicit Resume; polling cannot continue mutations.
                    if (prep.get('runtime') != self.runtime or prep.get('waiting_for_intent')
                            or self.clock() > prep['authorized_until']):
                        if prep.get('waiting_for_intent') or self.clock() > prep['authorized_until']:
                            with self.a.transaction():
                                self.deny_preparation_request(route)
                                self.save(route)
                        if not prep.get('irreversible'):
                            previous = self.rollback_preparation(route)
                            if previous:
                                return previous
                        prep['waiting_for_intent'] = True; self.save(route); return route
                    if phase not in ('stop', 'clear'):
                        if prep.get('irreversible') and prep.get('previous'):
                            self.rebuild_source(route)
                        else:
                            self.source_same(route, prep['proof'])
                    route.update(mode='preparing', lease=self.clock() + LEASE_SECONDS)
                    self.save(route)
                if phase == 'stop':
                    proof = prep['proof']
                    if proof['state'] != 'STOPPED':
                        if prep.get('stop_intent') is None:
                            self.source_same(route, proof)
                            # Spend the one-use permission BEFORE a possible
                            # transmission. A lost ACK/poll/restart cannot Stop
                            # again, even when the first write was unapplied.
                            prep['stop_intent'] = dict(self.stop_identity(route, proof), created=self.clock())
                            self.save(route)
                            self.fresh_stop(route, proof)
                            try:
                                self.before_write(route, 'Stop', {}, proof=proof)
                            except QueueWriteUncertain:
                                pass
                        marker = self.fresh_stop(route, proof)
                    else:
                        self.source_same(route, proof)
                        marker = None
                    actual = self.previous_actual(route)
                    same_current = actual['uri'] == proof['uri']
                    reset_first = (marker is not None and actual['track'] == 1 and actual['position'] == 0
                        and digest(actual['uri']) == marker['first_uri_digest']
                        and actual.get('queue_fence') == marker['fence'])
                    if actual['state'] != 'STOPPED' or not (same_current or reset_first):
                        raise ValueError('The requested speaker stop is unconfirmed.')
                    if marker is not None:
                        self.fresh_stop(route, proof)
                    route['pending'] = None
                    prep.update(phase='clear', proof=actual, position_at=self.clock())
                    self.save(route)
                elif phase == 'slots':
                    direct = legacy_source(route, prep['proof'])
                    route['pending'] = 'PrepareQueueSlot'; self.save(route)
                    slot = self.slots.prepare_step(route, prep['proof'], direct=direct, fresh_intent=True)
                    if slot is None:
                        continue
                    route.update(slot, pending=None)
                    self.owner(route); uris, update = self.browse(route)
                    ledger = self.slots.ledger(route)
                    if update != ledger['update'] or [digest(uri) for uri in uris] != ledger['hashes'] or ledger['pending']:
                        raise PermissionError('The reusable speaker handle changed.')
                    route['update'] = update
                    prep.update(phase='clear' if uris else 'items', before_uris=uris)
                    self.save(route)
                elif phase == 'clear':
                    self.clear_step(route)
                elif phase == 'items':
                    self.staging_content(route)
                    missing = next((entry for entry in prep['items'] if
                        not any(item['occurrence'] == entry['occurrence'] for item in route['entries'])), None)
                    if missing:
                        self.add(route, missing, proof=prep['proof'])
                    else:
                        prep['phase'] = 'select'; self.save(route)
                elif phase == 'select':
                    proof = prep['proof']
                    actual = self.source_same(route, proof)
                    route['intent']['offset'] = actual['position'] if prep['offset'] is None else prep['offset']
                    self.save(route)
                    self.before_write(route, 'SetAVTransportURI', {'CurrentURI': self.queue_uri(route),
                        'CurrentURIMetaData': ''}, proof=proof)
                    route['intent']['phase'] = 'selected'; prep['phase'] = 'position'; self.save(route)
                elif phase == 'position':
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The selected speaker occurrence changed.')
                    if (prep.get('selected_runtime') != self.runtime or prep.get('waiting_for_intent')
                            or self.clock() > prep['authorized_until'] or actual['state'] != 'STOPPED'):
                        route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                        prep['waiting_for_intent'] = True
                        with self.a.transaction():
                            self.deny_preparation_request(route)
                            self.save(route)
                        return route
                    offset = route['intent']['offset']
                    if offset and actual['position'] == 0:
                        self.before_write(route, 'Seek', {'Unit': 'REL_TIME', 'Target': clock_text(offset)}, proof=actual)
                    route['intent']['phase'] = 'positioned'
                    prep['phase'] = 'play'; self.save(route)
                elif phase == 'play':
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The selected speaker occurrence changed.')
                    transport = route.get('transport_intent')
                    if transport:
                        self.settle_transport(route, actual, entry)
                    elif prep['play']:
                        allowed = (prep.get('selected_runtime') == self.runtime and not prep.get('waiting_for_intent')
                                   and self.clock() < prep['authorized_until'] and actual['state'] == 'STOPPED')
                        if not allowed:
                            route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                                'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                            prep['waiting_for_intent'] = True
                            with self.a.transaction():
                                self.deny_preparation_request(route)
                                self.save(route)
                            return route
                        try:
                            self.start_transport(route, actual, entry,
                                {'action': 'resume', 'request_id': prep['request']}, 'PLAYING', preparing=True)
                        except SourceStateChanged:
                            after, _ = self.verify(route)
                            route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                                'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[after['state']]
                            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
                            with self.a.transaction():
                                self.deny_preparation_request(route)
                                self.save(route)
                            return route
                    if prep['play'] and not route.get('transport_intent', {}).get('goal_confirmed'):
                        if not route.get('transport_intent'):
                            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
                        self.save(route); return route
                    prep['phase'] = 'complete'; self.save(route)
                else:
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The intended speaker occurrence changed before publication.')
                    if prep['play']:
                        self.settle_transport(route, actual, entry)
                        if (actual['state'] != 'PLAYING'
                                or not route.get('transport_intent', {}).get('goal_confirmed')):
                            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
                            self.save(route); return route
                    # Work on a copy: a failed transaction must not later save
                    # an in-memory-only setup_complete or erase recovery state.
                    finished = json.loads(json.dumps(route))
                    finished['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                        'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                    finished['intent']['phase'] = 'complete'
                    result = ({'message': 'Playing ' + route['label'] + '.'}
                              if actual['state'] == 'PLAYING' else {'message': 'Okay.'})
                    finished['requests'][digest(prep['request'])] = result
                    finished['requests'] = dict(list(finished['requests'].items())[-12:])
                    finished.update(pending=None, setup_complete=True)
                    finished.pop('preparation')
                    transport = finished.pop('transport_intent', None)
                    with self.a.transaction():
                        if transport:
                            self.transport_result(finished, transport, result)
                        self.save(finished)
                        old_queue = prep.get('old_queue')
                        if old_queue:
                            row = self.a.db.execute('SELECT state FROM speaker_queues WHERE id=?', (old_queue,)).fetchone()
                            if row:
                                state = json.loads(row[0]); state['closed'] = True
                                self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?', (json.dumps(state), old_queue))
                    return finished
        except PermissionError as error:
            self.preparation_diagnostic(prep, error, 'cancelled')
            restored = False
            try:
                restored = self.rollback_preparation(route) is not None
            except FAILURES:
                pass
            if not restored:
                self.detach(route, 'preparation')
            raise
        except FAILURES as error:
            route.update(mode='uncertain', lease=0)
            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
            self.save(route)
            self.preparation_diagnostic(prep, error, 'deferred')
            raise

    def adopt(self, player, observed, *, authorized=False):
        claims = observed['claims']
        state = self.legacy_state(claims)
        current = state.get('current') or {}
        recent = state.get('last_control', {})
        fresh_control = (recent.get('action') in ('play', 'pause', 'resume')
                         and 0 <= self.clock() - recent.get('at', 0) <= 30)
        started_at = max((event.get('at', 0) for event in state.get('events', [])
            if event.get('type') == 'started' and event.get('item') == digest(claims['item'])[:12]), default=0)
        started = 0 <= self.clock() - started_at <= 30
        fresh_play = fresh_control and recent.get('action') in ('play', 'resume')
        interrupted = (recent.get('action') in ('pause', 'stop') and recent.get('at', 0) >= started_at)
        if (current.get('token') != claims['item'] or current.get('id') != claims['t']
                or not self.p.item_valid(claims) or not state.get('ids')
                or (not authorized and observed['state'] == 'playing' and (interrupted or not (started or fresh_play)))
                or (not authorized and observed['state'] == 'paused' and not fresh_control)
                or observed['state'] not in ('playing', 'paused')):
            return
        native_programs = getattr(self, 'native_programs', None)
        if (native_programs is not None and native_programs.store() is not None
                and state.get('selection_kind') in PLAY_KINDS and recent.get('action') == 'play'):
            if started or native_programs.fresh_play_receipt(claims) is not None:
                native_programs.admit(player, observed)
            # Missing account proof is never permission to allocate a private
            # queue. Ordinary Alexa playback remains until a fresh selection.
            return
        old = [route for route in self.load_routes() if
               ((route['family'], route['device']) == (claims['f'], claims['d']) or
                route['mode'] in MODES and route['coordinator'] == player['coordinator'])]
        if old:
            # Upgrade only the exact interrupted pre-selection checkpoint from
            # an older runtime. Retain its logical epoch, physical slot pair
            # and original item; this is not permission to adopt old playback.
            if (len(old) == 1 and old[0]['family'] == claims['f'] and old[0]['device'] == claims['d']
                    and old[0]['coordinator'] == player['coordinator'] and not old[0]['native']
                    and old[0]['mode'] in ('preparing', 'uncertain') and not old[0]['entries']
                    and old[0].get('pending') == 'PrepareQueueSlot'
                    and old[0].get('intent', {}).get('phase') == 'staging'
                    and old[0].get('legacy_claims') == claims and not old[0].get('preparation')):
                route = old[0]
                proof = self.read(route)
                if digest(proof['uri']) != observed['uri_digest'] or proof['source'] != proof['uri']:
                    return
                window = self.playback.window(self.user(route), route['queue'], route['current'], previous=0, upcoming=1)
                route['preparation'] = {'phase': 'slots', 'proof': proof, 'items': window['items'],
                    'request': 'adopt:' + claims['item'], 'play': proof['state'] == 'PLAYING',
                    'offset': None, 'runtime': self.runtime, 'old_queue': None,
                    'authorized_until': self.clock() + 30,
                    'control': state.get('last_control', {})}
                route['requests'].update({key: {'message': 'Okay.'} for key in list(state.get('requests', {}))[-12:]})
                route['requests'] = dict(list(route['requests'].items())[-12:])
                self.save(route)
                self.prepare(route)
            return
        probe = {'coordinator': player['coordinator']}
        proof = self.read(probe)
        if digest(proof['uri']) != observed['uri_digest'] or not self.p.item_valid(claims):
            return
        index = state.get('index')
        if type(index) is not int or not 0 <= index < len(state['ids']) or state['ids'][index] != claims['t']:
            return
        selection = {key: state[key] for key in ('ids', 'original', 'label', 'channel', 'loop', 'shuffle') if key in state}
        route = self.install({'id': claims['u'], 'family': claims['f']}, claims['d'], player['coordinator'],
            selection, proof, request='adopt:' + claims['item'], index=index,
            aliases=[state.get('renderer_device', claims['d'])],
            legacy=[item['token'] for item in (current, state.get('queued')) if item],
            legacy_claims=claims,
            legacy_requests=state.get('requests', {}),
            play=proof['state'] == 'PLAYING')
        # An already authenticated legacy Started event has counted this song.
        # Merely migrating the same occurrence must not count it twice.
        if state.get('history_token') == claims['item']:
            with self.a.transaction():
                self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_owned_history VALUES(?,?)',
                                  (route['queue'], route['current']))
        route['requests'].update({key: {'message': 'Okay.'} for key in state.get('requests', {})})
        route['requests'] = dict(list(route['requests'].items())[-12:])
        self.save(route)

    def history(self, route, entry):
        with self.a.transaction():
            self.playback.valid_user(self.user(route))
            added = self.a.db.execute('INSERT OR IGNORE INTO alexa_sonos_owned_history VALUES(?,?)',
                                     (route['queue'], entry['occurrence'])).rowcount
            if added:
                self.a.db.execute('INSERT INTO history(user_id,track_id,played_at) VALUES(?,?,?)',
                                  (route['uid'], entry['track'], int(self.clock())))

    def maintain(self, route):
        previous_state = route.get('transport')
        actual, entry = self.verify(route)
        route['mode'] = {'PLAYING': 'active', 'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped',
                         'TRANSITIONING': 'active'}[actual['state']]
        self.save(route)
        if actual['state'] == 'PLAYING':
            self.history(route, entry)
        if route.get('transport_intent'):
            # Completion is observation only. Even a cancelled/finished command
            # must not combine settlement with a refill or another mutation.
            self.settle_transport(route, actual, entry)
            return
        if actual['state'] in ('STOPPED', 'TRANSITIONING'):
            if (actual['state'] == 'STOPPED' and previous_state == 'PLAYING'
                    and actual['duration'] and actual['position'] >= actual['duration'] - 2
                    and not self.playback.adjacent(self.user(route), route['queue'], entry['occurrence'], 1)):
                route['mode'] = 'ended'; self.save(route)
            return
        self.fill(route, entry)

    def fill(self, route, entry):
        window = self.playback.window(self.user(route), route['queue'], entry['occurrence'], upcoming=1)
        with self.a.transaction():
            self.a.db.execute('''DELETE FROM alexa_sonos_owned_history WHERE queue=? AND occurrence NOT IN
                (SELECT occurrence FROM speaker_queue_items WHERE queue=?)''', (route['queue'], route['queue']))
        next_item = next((item for item in window['items'] if item['ordinal'] > entry['ordinal']), None)
        horizon = route.get('finite_horizon', len(route['initial_ids']) - 1 if not route['loop'] else None)
        if horizon is not None and next_item and next_item['ordinal'] > horizon:
            next_item = None
        if not next_item and not window['channel']:
            if route['loop'] or horizon is not None and entry['ordinal'] < horizon:
                with self.a.transaction():
                    ordinal = entry['ordinal'] + 1
                    next_item = {'queue': route['queue'], 'ordinal': ordinal,
                        'occurrence': secrets.token_hex(16),
                        'track': self.planned_track(route, ordinal)}
                    self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                        (route['queue'], ordinal, next_item['occurrence'], next_item['track']))
                    self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal<?',
                                      (route['queue'], max(0, entry['ordinal'] - 128)))
        if next_item and not any(item['occurrence'] == next_item['occurrence'] for item in route['entries']):
            # Prune confirmed history before append; physical queues remain
            # bounded to eight Previous items, current and one look-ahead.
            current_index = next(i for i, item in enumerate(route['entries']) if item['occurrence'] == entry['occurrence'])
            count = max(0, current_index - 8)
            if count:
                preserved = self.item_uri(route, entry)
                result = self.before_write(route, 'RemoveTrackRange', {'QueueID': route['native'],
                    'UpdateID': route['update'], 'StartingIndex': 1, 'NumberOfTracks': count},
                    queue=True, after_entries=route['entries'][count:], preserve_current=preserved,
                    preserve_occurrence=entry['occurrence'])
                self.confirm_write(route, route['entries'][count:], number(result.get('NewUpdateID', '')))
                route.update(entries=route['entries'][count:], update=number(result.get('NewUpdateID', '')), pending=None)
                self.save(route)
                actual, _ = self.verify(route)
                if actual['uri'] != preserved:
                    self.detach(route, 'prune-current-changed')
                    raise PermissionError('The speaker moved during history pruning.')
            self.add(route, next_item)

    @staticmethod
    def planned_track(route, ordinal):
        if ordinal < route['loop_start']:
            return route['initial_ids'][ordinal]
        cycle = (ordinal - route['loop_start']) // len(route['loop_ids'])
        order = route.get('cycle_orders', {}).get(str(cycle), route['loop_ids'])
        return order[(ordinal - route['loop_start']) % len(order)]

    def change_future(self, route, entry, action):
        """Keep current/history and enqueued lookahead committed and immutable."""
        # Mode acceptance uses the freshest observed occurrence, rather than
        # the earlier command/cache preflight. No UpdateID/current CAS is implied.
        _, entry = self.verify(route)
        anchor = max(row['ordinal'] for row in route['entries'])
        if action == 'loop_off':
            if route['loop']:
                ordinal = entry['ordinal']
                end = (route['loop_start'] - 1 if ordinal < route['loop_start'] else
                    route['loop_start'] + ((ordinal - route['loop_start']) // len(route['loop_ids']) + 1)
                    * len(route['loop_ids']) - 1)
                route['finite_horizon'] = max(end, anchor)
                route.update(finite_horizon_ordinal=ordinal, finite_horizon_occurrence=entry['occurrence'])
                route['loop'] = False
            # A second request, polling and restart cannot move this horizon.
        elif action == 'loop_on':
            route.update(loop=True, finite_horizon=None)
        else:
            enabled = action == 'shuffle_on'
            start = 0 if anchor < route['loop_start'] else (route['loop_start']
                + (anchor - route['loop_start']) // len(route['loop_ids']) * len(route['loop_ids']))
            end = route['loop_start'] if start == 0 else start + len(route['loop_ids'])
            prefix = [self.planned_track(route, ordinal) for ordinal in range(start, anchor + 1)]
            tail = [self.planned_track(route, ordinal) for ordinal in range(anchor + 1, end)]
            order = list(route['original_ids'])
            if enabled:
                random.SystemRandom().shuffle(tail)
                random.SystemRandom().shuffle(order)
            else:
                from collections import Counter
                heard = Counter((route['played_before'] if start == 0 else []) + prefix); tail = []
                for tid in route['original_ids']:
                    if heard[tid]:
                        heard[tid] -= 1
                    else:
                        tail.append(tid)
            if start == 0:
                route['initial_ids'] = prefix + tail
            else:
                cycle = (start - route['loop_start']) // len(route['loop_ids'])
                route.setdefault('cycle_orders', {})[str(cycle)] = prefix + tail
            route['cycle_orders'] = dict(list(route.get('cycle_orders', {}).items())[-130:])
            route.update(shuffle=enabled, loop_ids=order)
        with self.a.transaction():
            # Only uncommitted occurrences can lose grants or be reordered.
            self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal>?',
                              (route['queue'], anchor))
            route['mode_change_after'] = anchor
            self.save(route)
        self.fill(route, entry)
        return {'message': ('Loop off will apply after the songs already queued.' if action == 'loop_off'
            else action.replace('_', ' ').capitalize() + ' will apply after the song already queued.'),
            'mode_pending': True}

    @staticmethod
    def cycle_end(route, ordinal):
        if ordinal < route['loop_start']:
            return ordinal + 1 == route['loop_start']
        return (ordinal - route['loop_start'] + 1) % len(route['loop_ids']) == 0

    @staticmethod
    def cycle(route, ordinal):
        """Bounded planned cycle prefix/tail, independent of pruned history."""
        if ordinal < route['loop_start']:
            return (route['played_before'] + route['initial_ids'][:ordinal + 1],
                    route['initial_ids'][ordinal + 1:])
        index = (ordinal - route['loop_start']) % len(route['loop_ids'])
        cycle = (ordinal - route['loop_start']) // len(route['loop_ids'])
        order = route.get('cycle_orders', {}).get(str(cycle), route['loop_ids'])
        return order[:index + 1], order[index + 1:]

    def run(self):
        while not self.closed.wait(2):
            try:
                self.tick()
            except FAILURES as error:
                logging.warning('Alexa Sonos owned queue unavailable: %s', type(error).__name__)

    def tick(self):
        native_programs = getattr(self, 'native_programs', None)
        if native_programs is not None:
            native_programs.refresh()
            native_programs.settle()
        routes = self.load_routes()
        for route in routes:
            key = route['coordinator']
            if (route['mode'] in MODES and (route['native'] or route.get('preparation'))
                    and (key not in self.polls or self.polls[key].done())):
                self.polls[key] = self.workers.submit(self.poll, route)
        if self.polls:
            wait(tuple(self.polls.values()), timeout=3)
        observed = self.observer.observations(include_stopped=True)
        counts = {}
        for row in observed:
            key = (row['claims']['f'], row['claims']['d'])
            counts[key] = counts.get(key, 0) + 1
        by_address = {player['address']: player for player in self.players().values()}
        for row in observed:
            key = (row['claims']['f'], row['claims']['d'])
            if counts[key] == 1 and row['address'] in by_address:
                device_lock = self.device_lock(*key)
                if not device_lock.acquire(blocking=False):
                    continue
                lock = self.route_lock(by_address[row['address']]['coordinator'])
                if not lock.acquire(blocking=False):
                    device_lock.release()
                    continue
                try:
                    # Native admission has multiple account/source/property
                    # reads. Its background budget must reach the controller;
                    # individual RPCs remain capped at 1.5 seconds.
                    self.local.deadline = self.monotonic() + (
                        native_programs.admission_budget(row) if native_programs is not None else 3)
                    self.adopt(by_address[row['address']], row)
                except FAILURES as error:
                    logging.warning('Alexa Sonos owned handoff deferred: %s', type(error).__name__)
                finally:
                    self.local.deadline = float('inf')
                    lock.release()
                    device_lock.release()

    def poll(self, route):
        device_lock = self.device_lock(route['family'], route['device'])
        if not device_lock.acquire(blocking=False):
            return
        lock = self.route_lock(route['coordinator'])
        if not lock.acquire(blocking=False):
            device_lock.release()
            return
        try:
            self.local.deadline = self.monotonic() + 3
            latest = next((row for row in self.load_routes() if row['queue'] == route['queue']), None)
            if latest and latest['mode'] in MODES:
                self.prepare(latest) if latest.get('preparation') else self.maintain(latest)
        except PermissionError:
            pass
        except FAILURES as error:
            logging.warning('Alexa Sonos owned observation deferred: %s', type(error).__name__)
        finally:
            self.local.deadline = float('inf')
            lock.release()
            device_lock.release()

    def execute(self, token, data):
        user = self.p.auth.identity(token)
        device = self.p.device_key(data.get('device_id'))
        with self.a.lock:
            original, legacy = self.p.queue_row(user['family'], device,
                data.get('token') if data.get('action') != 'play' else None)
            aliases = [route['device'] for route in self.load_routes()
                       if route['family'] == user['family'] and device in route['aliases']]
            if len(aliases) == 1:
                original = aliases[0]
            elif not legacy and data.get('action') != 'play':
                reported = [row[0] for row in self.a.db.execute('''SELECT device FROM alexa_playback
                    WHERE family=? AND json_extract(state,'$.renderer_device')=?''', (user['family'], device))]
                if len(reported) == 1:
                    original = reported[0]
        lock = self.device_lock(user['family'], original)
        if not lock.acquire(timeout=3):
            return dict(UNCONFIRMED)
        try:
            return self.execute_locked(token, data, user, original)
        finally:
            lock.release()

    def resume_preparation(self, route, data):
        """Explicit Resume renews an intent, never an allocation opportunity."""
        prep = route['preparation']
        if prep.get('irreversible') and prep['phase'] in ('clear', 'items', 'select'):
            # Clear may still have its exact old-list journal. Its readback is
            # reconciled by clear_step before any fresh mutation.
            actual = self.read(route)
            source = self.queue_uri(route) if prep.get('previous') else prep['proof']['source']
            if actual['source'] != source:
                raise PermissionError('The stopped speaker rebuild changed.')
            if prep.get('previous') and actual['state'] == 'PAUSED_PLAYBACK':
                actual = self.rebuild_transport(route, 'stop')
            if prep.get('previous') and actual['state'] != 'STOPPED':
                raise PermissionError('The stopped speaker rebuild changed.')
            if prep.get('previous') and prep['phase'] != 'clear':
                self.rebuild_source(route)
            elif not prep.get('previous'):
                proof = dict(prep['proof'], state=actual['state'], position=actual['position'])
                self.source_same(route, proof); prep['proof'] = proof
        elif prep.get('selected_runtime'):
            actual, entry = self.verify(route)
            if entry['occurrence'] != route['intent']['occurrence']:
                raise PermissionError('The selected speaker occurrence changed.')
            if actual['state'] == 'PAUSED_PLAYBACK':
                route['intent']['offset'] = actual['position']
                try:
                    self.before_write(route, 'Stop', {}, proof=actual)
                except QueueWriteUncertain:
                    pass
                actual, _ = self.verify(route)
            if actual['state'] != 'STOPPED':
                return dict(UNCONFIRMED)
            route['pending'] = None
            prep['selected_runtime'] = self.runtime
            prep['phase'] = 'position'
        else:
            actual = self.previous_actual(route) if prep.get('previous') else self.read(route)
            original = prep['proof']
            if actual['source'] != original['source'] or actual['uri'] != original['uri']:
                self.detach(route, 'resume-source')
                raise PermissionError('The speaker source changed.')
            proof = dict(original, state=actual['state'], position=actual['position'])
            self.source_same(route, proof)
            prep.update(proof=proof, position_at=self.clock())
        prep.update(runtime=self.runtime, authorized_until=self.clock() + 30,
                    request=data['request_id'], play=True, waiting_for_intent=False)
        route['intent']['play'] = True
        route['requests'][digest(data['request_id'])] = dict(PENDING)
        route['mode'] = 'preparing'; self.save(route)
        if prep['phase'] == 'slots':
            self.slots.refresh_preparation_source(route, prep['proof'], request=prep['request'], runtime=self.runtime)
        self.prepare(route)
        current = next(row for row in self.load_routes() if row['queue'] == route['queue'])
        return current['requests'].get(digest(data['request_id']), dict(PENDING))

    def rebuild_transport(self, route, action):
        """Explicit Pause/Stop/Resume can cancel a known interrupted setup."""
        prep = route['preparation']
        self.playback.valid_user(self.user(route)); self.slots.check(route)
        actual = self.read(route); self.owner(route)
        uris, update = self.browse(route); ledger = self.slots.ledger(route)
        hashes = [digest(uri) for uri in uris]; pending = ledger['pending']
        known = hashes == ledger['hashes'] and update == ledger['update']
        if pending:
            ack = route.get('pending') or {}
            known = (hashes == pending['before'] and update == pending['update'] or
                hashes == pending['after'] and (update == (pending['update'] + 1) % 4294967296
                    or update == ack.get('acknowledged_update')))
        if (actual['source'] != self.queue_uri(route) or not known
                or uris and (not 1 <= actual['track'] <= len(uris) or actual['uri'] != uris[actual['track'] - 1])
                or not uris and actual['uri']):
            raise PermissionError('The interrupted speaker queue changed.')
        actual['queue_fence'] = dict(native=route['native'], owner=route['owner'],
            context=route['context'], update=update, digests=hashes)
        desired = 'PAUSED_PLAYBACK' if action == 'pause' else 'STOPPED'
        if actual['state'] == desired or action == 'pause' and actual['state'] == 'STOPPED':
            return actual
        prep.update(position_at=self.clock(), cancel_transport=action)
        self.save(route); self.source_same(route, actual)
        try:
            self.rpc(route, 'Pause' if action == 'pause' else 'Stop', {})
        except QueueWriteUncertain:
            pass
        after = self.read(route); self.owner(route)
        after_uris, after_update = self.browse(route)
        if (after['source'] != actual['source'] or after['state'] != desired
                or after_uris != uris or after_update != update or after['uri'] != actual['uri']):
            raise ValueError('The speaker cancellation is unconfirmed.')
        prep.pop('cancel_transport', None); self.save(route)
        after['queue_fence'] = actual['queue_fence']
        return after

    def execute_locked(self, token, data, user, device):
        request = data.get('request_id')
        if not isinstance(request, str) or not 1 <= len(request) <= 256:
            raise ValueError('An Alexa request ID is required.')
        # Locks are coordinator-scoped. An unreachable room cannot hold up
        # authenticated control on another room.
        routes = [route for route in self.load_routes() if route['family'] == user['family']
            and (device in route['aliases']
                or data.get('token') in route['legacy'])]
        remembered = (None if data.get('action') in PLAYBACK_EVENTS
                      else self.transport_record(user['family'], device, request))
        if remembered and remembered['device'] != device:
            return dict(UNCONFIRMED)
        if not remembered:
            known = [row for row in self.load_routes() if row['family'] == user['family']
                     and digest(request) in row.get('requests', {})]
            if known and not any(row['queue'] == candidate['queue'] for row in known for candidate in routes):
                return dict(UNCONFIRMED)
        if remembered and (len(routes) != 1 or routes[0].get('queue') != remembered['queue']
                or routes[0].get('epoch') != remembered['epoch'] or routes[0].get('mode') == 'detached'
                or not isinstance(routes[0].get('transport_intent'), dict)
                or routes[0]['transport_intent'].get('request') != digest(request)):
            result = json.loads(remembered['result'])
            return dict(UNCONFIRMED) if result.get('control_pending') else result
        native_programs = getattr(self, 'native_programs', None)
        if native_programs is not None and native_programs.store() is not None:
            native_reply = native_programs.control(user, device, data)
            if native_reply is not None:
                return native_reply
            if data.get('action') in PLAYBACK_EVENTS and native_programs.store().current_for(user['family'], device):
                # Keep ordinary event bookkeeping, but an evicted AudioPlayer
                # session cannot enqueue or replace the selected native source.
                self.p.command(token, data)
                return {}
        if (native_programs is not None and native_programs.store() is not None
                and data.get('action') == 'play' and data.get('kind') in PLAY_KINDS):
            # A new native program is admitted only after its actual Started
            # item identifies the receiver. Never prepare a private slot here.
            with self.a.lock:
                prior = self.a.db.execute('SELECT 1 FROM sonos_program_handoffs WHERE family=? AND request=?',
                                         (user['family'], digest(request))).fetchone()
                prior_control = self.a.db.execute('SELECT 1 FROM sonos_program_controls WHERE family=? AND request=?',
                                                 (user['family'], digest(request))).fetchone()
            if prior or prior_control or len(routes) > 1:
                return dict(UNCONFIRMED)
            with self.a.lock:
                # An inherited cached response is not this process accepting
                # a new Play, even if Amazon repeats its request after restart.
                path = '$.requests."' + digest(request) + '"'
                newly_accepted = self.a.db.execute('''SELECT 1 FROM alexa_playback
                    WHERE family=? AND json_type(state,?) IS NOT NULL LIMIT 1''',
                    (user['family'], path)).fetchone() is None
            if routes:
                reply = self.new_legacy_selection(routes[0], token, data, preserve_migration=False)
            else:
                reply = self.p.command(token, data)
            native_programs.warm_after_play(user, data, reply, newly_accepted=newly_accepted)
            return reply
        if not routes and data.get('action') == 'resume':
            self.adopt_for_resume(user, device)
            routes = [route for route in self.load_routes() if route['family'] == user['family']
                      and device in route['aliases']]
        if not routes:
            return self.p.command(token, data)
        # Fence before legacy request-cache lookup or state mutation. Native
        # ownership survives late PlaybackStopped/Finished from AudioPlayer.
        if data.get('action') in PLAYBACK_EVENTS:
            if len(routes) == 1:
                failed = routes[0]; prep = failed.get('preparation', {})
                if (failed.get('mode') == 'detached' and isinstance(failed.get('legacy_claims'), dict)
                        and failed.get('intent', {}).get('phase') == 'staging'
                        and prep and not prep.get('selected_runtime') and not prep.get('previous')):
                    # A failed handoff that never selected any owned source
                    # cannot veto the still-ordinary Basic queue. Its normal
                    # family/current/queued token checks remain authoritative.
                    return self.p.command(token, data)
            return {}
        if len(routes) != 1 or data.get('action') not in CONTROLS:
            return dict(UNCONFIRMED)
        route = routes[0]
        locked_coordinator = route['coordinator']
        lock = self.route_lock(locked_coordinator)
        if not lock.acquire(timeout=3):
            return dict(UNCONFIRMED)
        try:
            self.local.deadline = self.monotonic() + 3
            route = next(row for row in self.load_routes() if row['family'] == user['family']
                         and row['device'] == route['device'])
            if route['coordinator'] != locked_coordinator:
                return dict(UNCONFIRMED)
            transport = route.get('transport_intent')
            if (transport and not route['requests'].get(digest(request))
                    and (not isinstance(transport, dict) or transport.get('request') != digest(request))):
                # Acceptance of a fresh command revokes the older permission
                # BEFORE any receiver guard can time out. Cached retries do not.
                self.cancel_transport_intent(route)
            if (route.get('preparation') and not route['requests'].get(digest(request))
                    and digest(route['preparation'].get('request', '')) != digest(request)):
                with self.a.transaction():
                    self.deny_preparation_request(route)
                    self.save(route)
            # A previous physical source returning does not release a durable
            # detach fence. Only a new authenticated selection may do that.
            if route['mode'] == 'detached':
                if data['action'] != 'play':
                    return dict(UNCONFIRMED)
                return self.new_legacy_selection(route, token, data)
            if route.get('preparation'):
                cached = route['requests'].get(digest(request))
                if cached:
                    return self.cached_control(cached)
                prep = route['preparation']
                if data['action'] == 'resume':
                    return self.resume_preparation(route, data)
                if data['action'] not in ('pause', 'stop', 'play'):
                    return dict(UNCONFIRMED)
                if prep.get('irreversible') or prep.get('selected_runtime'):
                    prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
                    route['requests'][digest(prep['request'])] = {'message': 'The earlier speaker request was cancelled.'}
                    self.save(route)
                    if data['action'] == 'play':
                        self.detach(route, 'new-selection')
                        return self.new_legacy_selection(route, token, data)
                    actual = self.rebuild_transport(route, data['action'])
                    route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                        'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                    route['requests'][digest(request)] = {'message': 'Okay.'}
                    self.save(route)
                    return {'message': 'Okay.'}
                previous = self.rollback_preparation(route)
                if previous:
                    route = previous
                else:
                    self.detach(route, 'cancelled-preparation')
                    return (self.new_legacy_selection(route, token, data) if data['action'] == 'play'
                            else self.p.command(token, data))
            actual, entry = self.verify(route)
            cached = route['requests'].get(digest(request))
            transport = route.get('transport_intent')
            if transport and not isinstance(transport, dict):
                self.cancel_transport_intent(route)
                route['requests'][digest(request)] = dict(UNCONFIRMED); self.save(route)
                return dict(UNCONFIRMED)
            if transport and transport.get('request') == digest(request):
                return self.settle_transport(route, actual, entry)
            if cached:
                return self.cached_control(cached)
            # Persist request idempotence before the first possible write.
            # A retry after a lost Seek/Play reply must not skip twice.
            route['requests'][digest(request)] = dict(PENDING)
            route['requests'] = dict(list(route['requests'].items())[-12:])
            self.save(route)
            reply = self.control(route, actual, entry, data)
            # install() may have replaced the durable generation. Never
            # write an old in-memory route over that new queue.
            route = next(row for row in self.load_routes() if row['family'] == user['family']
                         and row['device'] == route['device'])
            route['requests'][digest(request)] = reply
            route['requests'] = dict(list(route['requests'].items())[-12:])
            self.save(route)
            return reply
        except FAILURES as error:
            if data.get('action') == 'play' and route.get('mode') == 'detached':
                return self.new_legacy_selection(route, token, data)
            if data.get('action') in ('pause', 'stop', 'resume') and not route.get('transport_intent'):
                with self.a.transaction():
                    self.deny_preparation_request(route, request)
            logging.warning('Alexa Sonos owned control unconfirmed: action=%s error=%s',
                            data.get('action'), type(error).__name__)
            return dict(UNCONFIRMED)
        finally:
            self.local.deadline = float('inf')
            lock.release()

    def new_legacy_selection(self, route, token, data, *, preserve_migration=True):
        """Only an explicit new selection releases a detached-device fence."""
        if preserve_migration:
            try:
                self.slots.preserve_migration(route)
            except FAILURES as error:
                # No matching historical transition grants no migration capability;
                # it must not block a legitimate ordinary Basic Play request.
                logging.warning('Alexa Sonos one-handle migration audit unavailable: error=%s', type(error).__name__)
        with self.a.transaction():
            self.deny_preparation_request(route)
            if not self.import_cached_requests(route, exclude={digest(data['request_id'])}):
                return dict(UNCONFIRMED)
        reply = self.p.command(token, data)
        with self.a.transaction():
            self.a.db.execute('DELETE FROM alexa_sonos_owned_routes WHERE family=? AND device=? AND queue=?',
                              (route['family'], route['device'], route['queue']))
        return reply

    def adopt_for_resume(self, user, device):
        """A fresh authenticated Resume may migrate its exact paused legacy URI.

        This internal authorization is never read from request JSON. Startup
        polling cannot use it to adopt another room's historical paused source.
        """
        rows = []
        for observed in self.observer.observations(include_stopped=True):
            claims = observed['claims']
            state = self.legacy_state(claims)
            if (claims['u'] == user['id'] and claims['f'] == user['family']
                    and device in (claims['d'], state.get('renderer_device'))
                    and observed['state'] == 'paused'):
                rows.append(observed)
        if len(rows) != 1:
            return
        observed = rows[0]
        player = next((row for row in self.players().values() if row['address'] == observed['address']), None)
        if not player:
            return
        lock = self.route_lock(player['coordinator'])
        if not lock.acquire(timeout=3):
            return
        try:
            self.local.deadline = self.monotonic() + 3
            self.adopt(player, observed, authorized=True)
        except FAILURES as error:
            logging.warning('Alexa Sonos explicit resume migration deferred: %s', type(error).__name__)
        finally:
            self.local.deadline = float('inf')
            lock.release()

    def control(self, route, actual, entry, data):
        action, user = data['action'], self.user(route)
        if action == 'play':
            if data.get('kind') == 'channel':
                selection = self.p.select_channel(user['id'], data.get('query'))
            else:
                ids, label = self.p.select(user['id'], data.get('kind'), data.get('query'), data.get('artist', ''))
                selection = {'ids': ids, 'original': list(ids), 'label': label}
            if data.get('shuffle') is True and not selection.get('channel'):
                random.SystemRandom().shuffle(selection['ids'])
                selection['shuffle'] = True
            installed = self.install(user, route['device'], route['coordinator'], selection, actual,
                                     request=data['request_id'], aliases=route['aliases'], play=True, offset=0)
            return dict(PENDING) if installed.get('preparation') else {'message': 'Playing ' + selection['label'] + '.'}
        if action in ('pause', 'stop', 'resume'):
            intent = route.get('intent', {})
            if action == 'resume' and intent.get('phase') not in (None, 'complete'):
                # Explicit Resume may finish a partially installed paused
                # session. Observation/restart itself never sends Play.
                if (actual['state'] != 'PLAYING' and entry['occurrence'] == intent.get('occurrence')
                        and actual['position'] == 0 and intent.get('phase') in ('staging', 'selected')
                        and intent.get('offset')):
                    self.before_write(route, 'Seek', {'Unit': 'REL_TIME', 'Target': clock_text(intent['offset'])})
                route['intent']['phase'] = 'complete'; self.save(route)
                actual, entry = self.verify(route)
            desired = {'pause': 'PAUSED_PLAYBACK', 'stop': 'STOPPED', 'resume': 'PLAYING'}[action]
            if actual['state'] != desired:
                # The command is accepted once. Transient or unknown completion
                # is settled from exact later observations, never by replay.
                return self.start_transport(route, actual, entry, data, desired)
            route['mode'] = {'PLAYING': 'active', 'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[desired]
            with self.a.transaction():
                _, result = self.remember_transport(route, data['request_id'], {'message': 'Okay.'})
                self.save(route)
            return result
        if action in ('start_over', 'repeat', 'next', 'previous'):
            self.fill(route, entry)
            actual, entry = self.verify(route)
            target = entry
            if action == 'next' or (action == 'previous' and actual['position'] <= 3):
                target = self.playback.adjacent(user, route['queue'], entry['occurrence'], 1 if action == 'next' else -1)
                if target is None:
                    if action == 'next':
                        self.before_write(route, 'Stop', {})
                        route['mode'] = 'ended'; self.save(route)
                    return {'message': 'Okay.'}
            if not any(item['occurrence'] == target['occurrence'] for item in route['entries']):
                # A newly migrated session has no native Previous history yet.
                # An explicit voice Previous may prepare that known logical
                # occurrence in a new owned generation, preserving paused state.
                with self.a.lock:
                    _, state = self.playback.load(user, route['queue'])
                prefix, tail = self.cycle(route, target['ordinal'])
                selection = {'ids': [target['track']] + tail, 'label': route['label'],
                    'channel': state.get('channel'), 'loop': route['loop'], 'shuffle': route['shuffle'],
                    'original': route['original_ids'], 'loop_order': route['loop_ids'], 'played_before': prefix[:-1]}
                installed = self.install(user, route['device'], route['coordinator'], selection, actual,
                    request=data['request_id'], aliases=route['aliases'],
                    play=actual['state'] == 'PLAYING', offset=0)
                return dict(PENDING) if installed.get('preparation') else {'message': 'Okay.'}
            index = next(i for i, item in enumerate(route['entries'], 1) if item['occurrence'] == target['occurrence'])
            self.before_write(route, 'Seek', {'Unit': 'TRACK_NR', 'Target': str(index)})
            self.before_write(route, 'Seek', {'Unit': 'REL_TIME', 'Target': '0:00:00'})
            if actual['state'] == 'PLAYING':
                after, _ = self.verify(route)
                if after['state'] != 'PLAYING':
                    self.before_write(route, 'Play', {'Speed': '1'})
            return {'message': 'Okay.'}
        if action in ('shuffle_on', 'shuffle_off', 'loop_on', 'loop_off'):
            with self.a.lock:
                _, state = self.playback.load(user, route['queue'])
            if state.get('channel'):
                return {'message': 'Channels already mix songs and keep playing continuously.'}
            return self.change_future(route, entry, action)
        raise ValueError('Unsupported speaker control.')

    def snapshot(self):
        """Only recent physical observations; media fetches never renew these."""
        result = []
        players = self.players()
        for route in self.load_routes():
            if (route['mode'] not in ('active', 'paused') or route.get('transport') != 'PLAYING'
                    or not 0 <= self.clock() - route.get('seen', 0) < 20
                    or route['coordinator'] not in players):
                continue
            entry = next((item for item in route['entries'] if item['occurrence'] == route['current']), None)
            if not entry:
                continue
            try:
                with self.a.transaction():
                    self.playback.valid_user(self.user(route))
                    self.lease(self.user(route), route['queue'], entry['occurrence'], fresh=True)
            except PermissionError:
                continue
            result.append({'claims': {'u': route['uid'], 'f': route['family'], 'd': route['device'],
                't': entry['track'], 'item': entry['occurrence'], 'q': route['queue']},
                'device': players[route['coordinator']]['name'], 'address': players[route['coordinator']]['address'],
                'state': 'playing', 'position': route.get('offset', 0),
                'duration': route.get('duration', 0), 'seen': route['seen']})
        return result

    def item_valid(self, claims):
        """Observation validation without changing legacy Alexa item validity."""
        try:
            with self.a.transaction():
                user = {'id': claims['u'], 'family': claims['f']}
                self.playback.valid_user(user)
                details = self.lease(user, claims['q'], claims['item'], fresh=True)
                if details['device'] != claims['d']:
                    return False
                row = self.a.db.execute('SELECT track FROM speaker_queue_items WHERE queue=? AND occurrence=?',
                                        (claims['q'], claims['item'])).fetchone()
                return bool(row and row[0] == claims['t'])
        except (PermissionError, KeyError):
            return False
