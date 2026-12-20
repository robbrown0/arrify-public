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
from .alexa_sonos import seconds
from .alexa_sonos_continuity import SonosContinuity, FAILURES, CONTROLS
from .alexa_sonos_control import metadata
from .alexa_sonos_queue_client import call, QueueWriteUncertain
from .alexa_sonos_owned_media import OwnedSonosMedia
from .alexa_sonos_slots import OwnedQueueSlots

LEASE_SECONDS = 90
OWNER_PREFIX = 'com.robnets.arrify.alexa.'
UNCONFIRMED = {'message': 'I could not confirm the speaker control. Please try again if needed.',
               'control_unconfirmed': True}
PENDING = {'message': 'The speaker request is pending.', 'control_pending': True}
MODES = ('preparing', 'active', 'paused', 'stopped', 'ended', 'uncertain')
PRESELECT_PHASES = ('slots', 'items', 'spare', 'preflight-spare', 'select')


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
            ''')
        self.playback = OwnedSonosMedia(playback.s, playback.auth, lease=self.lease,
            channel_track=playback.channel_track, now=clock)
        self.slots = OwnedQueueSlots(self.a, rpc=self.rpc, guard=self.source_same, now=clock)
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
                        and not prep.get('selected_runtime') and not switching):
                    route = prep.get('previous', {})
        if (route.get('uid') != user['id'] or route.get('mode') not in MODES
                or (fresh and not 0 < route.get('lease', 0) - self.clock() <= LEASE_SECONDS)
                or (occurrence is not None and not any(entry['occurrence'] == occurrence
                    for entry in route.get('entries', [])))):
            raise PermissionError('The owned speaker lease is unavailable.')
        self.slots.check(route)
        return {key: route[key] for key in ('device', 'coordinator', 'epoch')}

    def detach(self, route, reason):
        route.update(mode='detached', lease=0, pending=None)
        with self.a.transaction():
            # Revocation can cascade-delete the family while a read is in
            # flight. Never recreate it or overwrite a newer generation.
            self.a.db.execute('''UPDATE alexa_sonos_owned_routes SET state=?
                WHERE family=? AND device=? AND queue=?''',
                (json.dumps(route, separators=(',', ':')), route['family'], route['device'], route['queue']))
        logging.warning('Alexa Sonos owned queue detached: reason=%s', reason)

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
        state = self.rpc(route, 'GetTransportInfo').get('CurrentTransportState')
        if state not in ('PLAYING', 'PAUSED_PLAYBACK', 'STOPPED', 'TRANSITIONING'):
            raise ValueError('The Sonos transport is unavailable.')
        return {'uri': position.get('TrackURI', ''), 'source': media.get('CurrentURI', ''),
                'position': seconds(position.get('RelTime')), 'duration': seconds(position.get('TrackDuration')),
                'track': number(position.get('Track', '0')), 'state': state}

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
        self.reconcile(route, uris, update)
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

    def reconcile(self, route, uris, update):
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
        with self.a.transaction():
            if chosen is after and pending.get('logical_cutoff') is not None:
                self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal>?',
                                  (route['queue'], pending['logical_cutoff']))
            route.update(entries=chosen, update=update, pending=None)
            self.save(route)

    def before_write(self, route, action, values, *, queue=False, proof=None, after_entries=None,
                     logical_cutoff=None):
        # Account revocation and user source changes are rechecked immediately
        # before every mutation. Intent survives a crash or missing SOAP reply.
        self.source_same(route, proof) if proof is not None else self.verify(route)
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
            if logical_cutoff is not None:
                route['pending']['logical_cutoff'] = logical_cutoff
            self.slots.begin(route, action, self.expected(route),
                [self.playback.retained_url(self.user(route), route['queue'], entry['occurrence'], 'audio')
                 for entry in after_entries], route['update'])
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
        old = next((row for row in self.load_routes() if row['family'] == user['family'] and row['device'] == device), None)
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
            'played_before': list(selection.get('played_before', []))}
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
        self.save(route)
        return self.prepare(route)

    def rollback_preparation(self, route):
        """Restore one previous generation only while it is still the source."""
        prep = route.get('preparation', {})
        previous = prep.get('previous')
        switching = isinstance(route.get('pending'), dict) and route['pending'].get('action') == 'SetAVTransportURI'
        if (route.get('mode') not in MODES or not previous or route.get('intent', {}).get('phase') != 'staging'
                or prep.get('phase') not in PRESELECT_PHASES
                or prep.get('selected_runtime') or switching):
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

    def preparation_diagnostic(self, prep, error, outcome):
        phase = prep.get('phase')
        if phase not in PRESELECT_PHASES + ('initial-spare', 'position', 'play', 'complete'):
            phase = 'unknown'
        action = getattr(error, 'action', None)
        if action not in ('CreateQueue', 'AttachQueue', 'Browse', 'AddURI', 'SetAVTransportURI',
                          'Seek', 'Play', 'Stop', 'RemoveAllTracks'):
            action = 'none'
        code = getattr(error, 'code', None)
        code = code if type(code) is int and 100 <= code <= 999 else 'none'
        logging.warning('Alexa Sonos owned preparation %s: phase=%s action=%s code=%s error=%s deadline=%s',
            outcome, phase, action, code, type(error).__name__,
            self.monotonic() >= getattr(self.local, 'deadline', float('inf')))

    def prepare(self, route):
        """Advance durable preparation within one bounded coordinator turn.

        A yielded preparation is still the same logical generation. Each later
        turn starts by proving its source and reconciles any ambiguous write;
        no timeout can justify another allocation or an unverified replay.
        """
        prep = route['preparation']
        proof = prep['proof']
        try:
            while True:
                # Leave enough time for a complete guarded mutation. The hard
                # absolute RPC deadline still bounds a slow/unavailable peer.
                if self.monotonic() + 1.4 >= getattr(self.local, 'deadline', float('inf')):
                    self.save(route)
                    return route
                phase = prep['phase']
                if phase == 'select' and prep.get('selected_runtime'):
                    actual = self.read(route)
                    if actual['source'] == self.queue_uri(route):
                        # The exact selected queue/ledger proves a lost SetURI
                        # acknowledgement. Do not issue that selection twice.
                        route['intent']['phase'] = 'selected'
                        self.verify(route)
                        route['pending'] = None
                        prep['phase'] = 'initial-spare'; self.save(route)
                        continue
                if phase in PRESELECT_PHASES and prep.get('runtime') != self.runtime:
                    # A restart may preserve an accepted intent, but cannot
                    # create a queue without a fresh authenticated continuation.
                    return route
                if phase in PRESELECT_PHASES and self.clock() > prep['authorized_until']:
                    previous = self.rollback_preparation(route)
                    if previous:
                        return previous
                    raise PermissionError('The speaker selection intent expired.')
                if phase in PRESELECT_PHASES:
                    self.source_same(route, proof)
                    route.update(mode='preparing', lease=self.clock() + LEASE_SECONDS)
                    self.save(route)
                if phase == 'slots':
                    route['pending'] = 'PrepareQueueSlot'; self.save(route)
                    direct = (route.get('legacy_claims') is not None and proof['source'] == proof['uri']
                              and proof['source'].startswith(self.p.auth.origin + '/api/v1/alexa/audio/'))
                    slot = self.slots.prepare_step(route, proof, direct=direct, fresh_intent=True)
                    if slot is None:
                        continue
                    route.update(slot, pending=None)
                    prep['phase'] = 'items'; self.save(route)
                elif phase == 'items':
                    self.staging_content(route)
                    missing = next((entry for entry in prep['items'] if
                        not any(item['occurrence'] == entry['occurrence'] for item in route['entries'])), None)
                    if missing:
                        self.add(route, missing, proof=proof)
                    else:
                        prep['phase'] = 'preflight-spare'; self.save(route)
                elif phase == 'spare':
                    # A pre-selection checkpoint from the earlier runtime.
                    # Its inactive primary must be selected before a spare is
                    # created; no two unselected queues are ever allocated.
                    prep['phase'] = 'preflight-spare'; self.save(route)
                elif phase == 'preflight-spare':
                    direct = (route.get('legacy_claims') is not None and proof['source'] == proof['uri']
                              and proof['source'].startswith(self.p.auth.origin + '/api/v1/alexa/audio/'))
                    if self.slots.check_spare_step(route, proof, direct=direct, fresh_intent=True) is not None:
                        prep['phase'] = 'select'; self.save(route)
                elif phase == 'select':
                    direct = (route.get('legacy_claims') is not None and proof['source'] == proof['uri']
                              and proof['source'].startswith(self.p.auth.origin + '/api/v1/alexa/audio/'))
                    if self.slots.check_spare_step(route, proof, direct=direct, fresh_intent=True) is None:
                        prep['phase'] = 'preflight-spare'; self.save(route)
                        continue
                    # Save the last actual offset, rather than rewinding by the
                    # time spent preparing an inactive physical slot.
                    actual = self.source_same(route, proof)
                    route['intent']['offset'] = actual['position'] if prep['offset'] is None else prep['offset']
                    self.save(route)
                    self.before_write(route, 'SetAVTransportURI', {'CurrentURI': self.queue_uri(route),
                        'CurrentURIMetaData': ''}, proof=proof)
                    route['intent']['phase'] = 'selected'; prep['phase'] = 'initial-spare'
                    self.save(route)
                elif phase == 'initial-spare':
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The selected Sonos occurrence changed.')
                    if (prep.get('runtime') != self.runtime or prep.get('selected_runtime') != self.runtime
                            or prep.get('waiting_for_intent') or self.clock() > prep['authorized_until']
                            or actual['state'] != 'STOPPED'):
                        route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                        prep['waiting_for_intent'] = True
                        prep['authorized_until'] = min(prep['authorized_until'], self.clock() - 1)
                        self.save(route)
                        return route
                    initial = bool(route.get('legacy_claims') and not prep.get('previous'))
                    route['mode'] = 'preparing'; self.save(route)
                    if initial:
                        self.slots.authorize_initial_spare(route, actual, request=prep['request'],
                            until=prep['authorized_until'], runtime=self.runtime)
                    if self.slots.ensure_spare_step(route, actual, direct=False, initial=initial,
                            runtime=self.runtime, fresh_intent=True) is not None:
                        # The allocator re-proves the populated selected queue
                        # after the one authorized creation before progressing.
                        actual, entry = self.verify(route)
                        if actual['state'] != 'STOPPED' or entry['occurrence'] != route['intent']['occurrence']:
                            raise PermissionError('The selected Sonos source changed during spare preparation.')
                        prep.update(phase='position', spare_ready=True, waiting_for_intent=False)
                        self.save(route)
                elif phase == 'position':
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The selected Sonos occurrence changed.')
                    position_seconds = route['intent']['offset']
                    if (prep.get('selected_runtime') != self.runtime
                            or prep.get('waiting_for_intent') or self.clock() > prep['authorized_until']
                            or actual['state'] != 'STOPPED'):
                        route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                        prep['waiting_for_intent'] = True
                        prep['authorized_until'] = min(prep['authorized_until'], self.clock() - 1)
                        self.save(route)
                        return route
                    if position_seconds and actual['position'] == 0:
                        try:
                            self.before_write(route, 'Seek', {'Unit': 'REL_TIME', 'Target': clock_text(position_seconds)}, proof=actual)
                        except SourceStateChanged:
                            after, current = self.verify(route)
                            if current['occurrence'] != route['intent']['occurrence']:
                                raise PermissionError('The selected Sonos occurrence changed.')
                            route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                                'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[after['state']]
                            prep['waiting_for_intent'] = True
                            prep['authorized_until'] = min(prep['authorized_until'], self.clock() - 1)
                            self.save(route)
                            return route
                    route['intent']['phase'] = 'selected' if prep.get('needs_resume') else 'positioned'
                    prep['phase'] = 'play'
                    self.save(route)
                elif phase == 'play':
                    actual, entry = self.verify(route)
                    if entry['occurrence'] != route['intent']['occurrence']:
                        raise PermissionError('The selected Sonos occurrence changed.')
                    # A process restart may renew/reconcile an owned source,
                    # but it cannot turn a stopped/paused receiver on itself.
                    allowed = (prep.get('selected_runtime') == self.runtime
                               and not prep.get('waiting_for_intent') and self.clock() <= prep['authorized_until'])
                    if prep['play'] and allowed and actual['state'] == 'STOPPED':
                        try:
                            self.before_write(route, 'Play', {'Speed': '1'}, proof=actual)
                        except SourceStateChanged:
                            after, current = self.verify(route)
                            if current['occurrence'] != route['intent']['occurrence']:
                                raise PermissionError('The selected Sonos occurrence changed.')
                            actual = after  # respect the newer user transport state
                        except QueueWriteUncertain:
                            actual, _ = self.verify(route)
                            if actual['state'] not in ('PLAYING', 'TRANSITIONING'):
                                raise
                    prep['phase'] = 'complete'; self.save(route)
                else:
                    if not prep.get('spare_ready'):
                        raise PermissionError('The selected Sonos setup has no confirmed spare proof.')
                    actual, _ = self.verify(route)
                    route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                        'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                    if not prep.get('needs_resume'):
                        route['intent']['phase'] = 'complete'
                    route['requests'][digest(prep['request'])] = ({'message': 'Playing ' + route['label'] + '.'}
                        if actual['state'] in ('PLAYING', 'TRANSITIONING') else {'message': 'Okay.'})
                    route['requests'] = dict(list(route['requests'].items())[-12:])
                    route['pending'] = None
                    route['setup_complete'] = True
                    old_queue = prep.get('old_queue')
                    route.pop('preparation'); self.save(route)
                    if old_queue:
                        with self.a.transaction():
                            row = self.a.db.execute('SELECT state FROM speaker_queues WHERE id=?', (old_queue,)).fetchone()
                            if row:
                                state = json.loads(row[0]); state['closed'] = True
                                self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?', (json.dumps(state), old_queue))
                    break
            return route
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
            # Persist a fence even if the write reached Sonos. Never restore a
            # captured URI or send a competing AudioPlayer start after failure.
            route.update(mode='uncertain', lease=0)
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
        if actual['state'] in ('STOPPED', 'TRANSITIONING'):
            if (actual['state'] == 'STOPPED' and previous_state == 'PLAYING'
                    and actual['duration'] and actual['position'] >= actual['duration'] - 2
                    and not self.playback.adjacent(self.user(route), route['queue'], entry['occurrence'], 1)):
                route['mode'] = 'ended'; self.save(route)
            return
        self.fill(route, entry)

    def fill(self, route, entry):
        self.trim_loop(route, entry)
        window = self.playback.window(self.user(route), route['queue'], entry['occurrence'], upcoming=1)
        with self.a.transaction():
            self.a.db.execute('''DELETE FROM alexa_sonos_owned_history WHERE queue=? AND occurrence NOT IN
                (SELECT occurrence FROM speaker_queue_items WHERE queue=?)''', (route['queue'], route['queue']))
        next_item = next((item for item in window['items'] if item['ordinal'] > entry['ordinal']), None)
        if not next_item and not window['channel']:
            order = route['loop_ids']
            # Finish an already started repeat cycle after Loop off, then stop.
            within_cycle = entry['ordinal'] >= route['loop_start'] and not self.cycle_end(route, entry['ordinal'])
            if route['loop'] or within_cycle:
                with self.a.transaction():
                    ordinal = entry['ordinal'] + 1
                    next_item = {'queue': route['queue'], 'ordinal': ordinal,
                        'occurrence': secrets.token_hex(16),
                        'track': order[(ordinal - route['loop_start']) % len(order)]}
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
                result = self.before_write(route, 'RemoveTrackRange', {'QueueID': route['native'],
                    'UpdateID': route['update'], 'StartingIndex': 0, 'NumberOfTracks': count},
                    queue=True, after_entries=route['entries'][count:])
                self.confirm_write(route, route['entries'][count:], number(result.get('NewUpdateID', '')))
                route.update(entries=route['entries'][count:], update=number(result.get('NewUpdateID', '')), pending=None)
                self.save(route)
            self.add(route, next_item)

    def trim_loop(self, route, entry):
        """Remove an unstarted repeat, including after interrupted Loop off."""
        if route['loop'] or not self.cycle_end(route, entry['ordinal']):
            return
        current_index = next(i for i, row in enumerate(route['entries']) if row['occurrence'] == entry['occurrence'])
        tail = route['entries'][current_index + 1:]
        if not tail or tail[0]['ordinal'] < route['loop_start']:
            return
        kept = route['entries'][:current_index + 1]
        result = self.before_write(route, 'RemoveTrackRange', {'QueueID': route['native'],
            'UpdateID': route['update'], 'StartingIndex': current_index + 1,
            'NumberOfTracks': len(tail)}, queue=True, after_entries=kept,
            logical_cutoff=entry['ordinal'])
        self.confirm_write(route, kept, number(result.get('NewUpdateID', '')))
        with self.a.transaction():
            route.update(entries=kept, update=number(result.get('NewUpdateID', '')), pending=None)
            self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal>?',
                              (route['queue'], entry['ordinal']))
            self.save(route)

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
        return route['loop_ids'][:index + 1], route['loop_ids'][index + 1:]

    def run(self):
        while not self.closed.wait(2):
            try:
                self.tick()
            except FAILURES as error:
                logging.warning('Alexa Sonos owned queue unavailable: %s', type(error).__name__)

    def tick(self):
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
                    self.local.deadline = self.monotonic() + 3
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
        """A new authenticated Resume can continue one stopped installation."""
        prep = route['preparation']
        rebind_source_state = False
        if prep.get('selected_runtime'):
            actual, entry = self.verify(route)
            if entry['occurrence'] != route['intent']['occurrence']:
                raise PermissionError('The selected Sonos occurrence changed.')
            if actual['state'] == 'PAUSED_PLAYBACK':
                # Explicit Resume permits completing the interrupted setup;
                # preserve its actual paused offset before the required
                # stopped-state allocation proof. Polling never sends Stop.
                if actual['position']:
                    route['intent']['offset'] = actual['position']
                route['requests'][digest(data['request_id'])] = dict(PENDING)
                self.save(route)
                try:
                    self.before_write(route, 'Stop', {})
                except QueueWriteUncertain:
                    pass
                actual, entry = self.verify(route)
                if prep.get('spare_ready'):
                    prep['phase'] = 'position'
            if actual['state'] != 'STOPPED':
                return dict(UNCONFIRMED)
            if isinstance(route.get('pending'), dict) and route['pending'].get('action') == 'Stop':
                route['pending'] = None
            prep['selected_runtime'] = self.runtime
            if prep['phase'] == 'select':
                route['intent']['phase'] = 'selected'; prep['phase'] = 'initial-spare'
        else:
            actual = self.read(route)
            original = prep['proof']
            if actual['source'] != original['source'] or actual['uri'] != original['uri']:
                self.detach(route, 'resume-source')
                raise PermissionError('The speaker source changed.')
            proof = dict(original, state=actual['state'], position=actual['position'])
            self.source_same(route, proof)
            rebind_source_state = original['state'] != actual['state']
            prep.update(proof=proof, position_at=self.clock())
        prep.update(runtime=self.runtime, authorized_until=self.clock() + 30,
            request=data['request_id'], play=True, waiting_for_intent=False)
        prep.pop('needs_resume', None)
        route['intent']['play'] = True
        route['requests'][digest(data['request_id'])] = dict(PENDING)
        route['mode'] = 'preparing'; self.save(route)
        if rebind_source_state and prep['phase'] in ('slots', 'preflight-spare', 'select'):
            self.slots.refresh_preparation_source(route, prep['proof'], request=prep['request'], runtime=self.runtime)
        if prep['phase'] == 'initial-spare' and route.get('legacy_claims') and not prep.get('previous'):
            self.slots.authorize_initial_spare(route, actual, request=prep['request'],
                until=prep['authorized_until'], runtime=self.runtime)
        self.prepare(route)
        current = next(row for row in self.load_routes() if row['queue'] == route['queue'])
        return current['requests'].get(digest(data['request_id']), dict(PENDING))

    def execute_locked(self, token, data, user, device):
        request = data.get('request_id')
        if not isinstance(request, str) or not 1 <= len(request) <= 256:
            raise ValueError('An Alexa request ID is required.')
        # Locks are coordinator-scoped. An unreachable room cannot hold up
        # authenticated control on another room.
        routes = [route for route in self.load_routes() if route['family'] == user['family']
            and (device in route['aliases']
                or data.get('token') in route['legacy'])]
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
            # A previous physical source returning does not release a durable
            # detach fence. Only a new authenticated selection may do that.
            if route['mode'] == 'detached':
                if data['action'] != 'play':
                    return dict(UNCONFIRMED)
                return self.new_legacy_selection(route, token, data)
            if route.get('preparation'):
                cached = route['requests'].get(digest(request))
                if cached:
                    return cached
                if (data['action'] == 'resume' and (route['preparation'].get('selected_runtime')
                        or not route['preparation'].get('previous'))):
                    return self.resume_preparation(route, data)
                if data['action'] in ('pause', 'stop', 'play', 'resume'):
                    # Each staged turn releases both locks, so a fresh user
                    # action can cancel an old installation before Select/Play.
                    # Delegated legacy directives still use the real command
                    # path; no fabricated lifecycle event records the intent.
                    prep = route['preparation']
                    selected = self.read(route)['source'] == self.queue_uri(route) if route['native'] else False
                    if selected:
                        actual, _ = self.verify(route)
                        route['mode'] = {'PLAYING': 'active', 'TRANSITIONING': 'active',
                            'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[actual['state']]
                        route['requests'][digest(prep['request'])] = {'message': 'The earlier speaker request was cancelled.'}
                        if not prep.get('spare_ready'):
                            if data['action'] == 'play':
                                self.detach(route, 'new-initial-selection')
                                return self.new_legacy_selection(route, token, data)
                            # Pause/Stop revokes the initial allocation intent
                            # while keeping its one-use journal recoverable by
                            # a later, separately authenticated Resume.
                            prep.update(waiting_for_intent=True, authorized_until=self.clock() - 1)
                            self.save(route)
                            if data['action'] == 'pause' and actual['state'] == 'STOPPED':
                                route['requests'][digest(request)] = {'message': 'Okay.'}
                                self.save(route)
                                return {'message': 'Okay.'}
                        else:
                            route.pop('preparation'); route['intent']['phase'] = 'complete'
                            route['setup_complete'] = True
                        self.save(route)
                    else:
                        previous = self.rollback_preparation(route)
                        cancelled = route
                        if previous:
                            # The aborted new generation has already been
                            # closed atomically with restoration. Release only
                            # its proven empty inactive reservation, if any.
                            cancelled['mode'] = 'detached'
                            if cancelled['native']:
                                try:
                                    self.slots.release_empty(cancelled, prep['proof'])
                                except FAILURES:
                                    pass
                            route = previous
                        else:
                            self.detach(route, 'cancelled-preparation')
                            if route['native']:
                                try:
                                    self.slots.release_empty(route, prep['proof'])
                                except FAILURES:
                                    pass  # Never release a nonempty, selected or unproven slot.
                            return (self.new_legacy_selection(route, token, data) if data['action'] == 'play'
                                    else self.p.command(token, data))
                else:
                    return dict(UNCONFIRMED)
            actual, entry = self.verify(route)
            cached = route['requests'].get(digest(request))
            if cached:
                return cached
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
            logging.warning('Alexa Sonos owned control unconfirmed: action=%s error=%s',
                            data.get('action'), type(error).__name__)
            return dict(UNCONFIRMED)
        finally:
            self.local.deadline = float('inf')
            lock.release()

    def new_legacy_selection(self, route, token, data):
        """Only an explicit new selection releases a detached-device fence."""
        prep = route.get('preparation', {})
        if (route.get('mode') == 'detached' and route.get('native') and route.get('entries')
                and prep and not prep.get('selected_runtime')
                and route.get('intent', {}).get('phase') == 'staging'):
            # Preserve the exact never-selected generation before replacing
            # its legacy current item or deleting the durable outer route.
            # This audit alone cannot retire/create: later fresh direct proof
            # and both strict missing-object faults are still required.
            try:
                self.slots.record_aborted(route, self.read(route))
            except FAILURES as error:
                # A foreign/unavailable source cannot license retirement, but
                # it cannot veto a legitimate new ordinary AudioPlayer play.
                logging.warning('Alexa Sonos aborted preparation audit unavailable: error=%s', type(error).__name__)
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
            desired = {'pause': 'PAUSED_PLAYBACK', 'stop': 'STOPPED', 'resume': 'PLAYING'}[action]
            if actual['state'] != desired:
                try:
                    self.before_write(route, {'pause': 'Pause', 'stop': 'Stop', 'resume': 'Play'}[action],
                                      {'Speed': '1'} if action == 'resume' else {})
                except QueueWriteUncertain:
                    pass  # Read back exactly once; never retry a missing reply.
                after, _ = self.verify(route)
                if after['state'] != desired:
                    raise ValueError('The requested transport state is unconfirmed.')
            route['mode'] = {'PLAYING': 'active', 'PAUSED_PLAYBACK': 'paused', 'STOPPED': 'stopped'}[desired]
            self.save(route)
            return {'message': 'Okay.'}
        if action in ('start_over', 'repeat', 'next', 'previous'):
            self.fill(route, entry)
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
        # Changing a finite logical order requires a new owned generation. Never
        # apply native shuffle/repeat to a bounded window as if it were a library.
        if action in ('shuffle_on', 'shuffle_off', 'loop_on', 'loop_off'):
            with self.a.lock:
                _, state = self.playback.load(user, route['queue'])
            if state.get('channel'):
                return {'message': 'Channels already mix songs and keep playing continuously.'}
            if action.startswith('loop'):
                route['loop'] = action == 'loop_on'
                self.save(route)
                self.fill(route, entry)
                return {'message': action.replace('_', ' ').capitalize() + '.'}
            prefix, tail = self.cycle(route, entry['ordinal'])
            loop_order = list(route['original_ids'])
            if action == 'shuffle_on':
                random.SystemRandom().shuffle(tail)
                random.SystemRandom().shuffle(loop_order)
            else:
                from collections import Counter
                played = Counter(prefix)
                tail = []
                for tid in route['original_ids']:
                    if played[tid]:
                        played[tid] -= 1
                    else:
                        tail.append(tid)
            installed = self.install(user, route['device'], route['coordinator'], {'ids': [entry['track']] + tail, 'label': route['label'],
                'shuffle': action == 'shuffle_on', 'original': route['original_ids'], 'loop': route['loop'],
                'loop_order': loop_order, 'played_before': prefix[:-1]},
                actual, request=data['request_id'], aliases=route['aliases'],
                play=actual['state'] == 'PLAYING', offset=actual['position'])
            return dict(PENDING) if installed.get('preparation') else {'message': action.replace('_', ' ').capitalize() + '.'}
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
