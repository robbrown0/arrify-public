"""Bounded, acknowledged control mailbox for an online native audiobook owner.

This adapter never owns playback, writes checkpoints, changes preferences, or
calls the music command state machine. The existing owner executes commands.
Opaque session IDs identify a book lease without disclosing the media lease.
All state is memory-only: a restart fails pending commands rather than replaying.
"""
import hashlib
import base64
import binascii
import math
import secrets
import threading
import time

from .audiobook_provider import BookError
from .native_auth import NativeError


class RemoteAudiobooks:
    FRESH_SECONDS = 35
    COMMAND_SECONDS = 8
    POLL_SECONDS = 15

    def __init__(self, books, presence, now=time.time):
        self.books, self.presence, self.a, self.now = books, presence, books.a, now
        self.condition = threading.Condition(threading.RLock())
        self.owners = {}
        self.commands = {}
        self.waiters = set()
        self.change = 0

    @staticmethod
    def identity(state):
        return dict(owner=state['device_id'], epoch=state['music_epoch'],
                    sessionID=hashlib.sha256(state['lease'].encode()).hexdigest(), trackID=state['book_id'])

    @staticmethod
    def matches(left, right):
        return all(left.get(k) == right.get(k) for k in ('owner', 'epoch', 'sessionID', 'trackID'))

    def _state(self, uid):
        # read() releases the book DB lock before valid() obtains account.lock.
        # Never hold a book lock while waiting for a command or acknowledgement.
        state = self.books.read('state', uid)
        return state if self.books.valid(uid, state) else None

    def owns_session(self, uid):
        """A valid book owner must never be presented as its old music queue."""
        return self._state(uid) is not None

    def _controller_valid(self, uid, identity):
        """Caller holds account.lock; a queued command is still revocable."""
        if not identity.get('controllerFamily') or not identity.get('controlSession'): return False
        return self.a.db.execute('''SELECT 1 FROM remote_media_sessions r
            JOIN native_families f ON f.id=r.family JOIN sessions s ON s.digest=f.anchor
            JOIN users u ON u.id=f.user_id WHERE r.id=? AND r.family=? AND f.user_id=?
            AND r.owner=? AND r.epoch=? AND r.kind='audiobook' AND r.session_id=?
            AND r.expires>? AND f.expires>? AND s.expires>?
            AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
            (identity['controlSession'], identity['controllerFamily'], uid, identity['owner'], identity['epoch'],
             identity['sessionID'], self.now(), self.now(), self.now())).fetchone() is not None

    def _owner(self, uid, access, data):
        state = self._state(uid)
        with self.a.lock:
            try: family = self.presence.family(uid, access)
            except NativeError: raise BookError('Audiobook control ownership changed.', 409) from None
            row = self.a.db.execute('SELECT anchor FROM native_families WHERE id=?', (family,)).fetchone()
            if (not state or not self.books.valid(uid, state) or not row or row[0] != state['anchor'] or
                    any(data.get(k) != state[v] for k, v in (
                        ('lease', 'lease'), ('device_id', 'device_id'), ('book_id', 'book_id'),
                        ('music_epoch', 'music_epoch'), ('music_intent', 'music_intent')))):
                raise BookError('Audiobook control ownership changed.', 409)
            # Audiobook begin claims external output separately from native music
            # playback. Bind only its verified owner family, never a controller.
            bound = self.a.db.execute(
                    'SELECT 1 FROM native_output_sessions WHERE user_id=? AND owner=? AND epoch=? AND family=?',
                    (uid, state['device_id'], state['music_epoch'], family)).fetchone()
            if not bound:
                self.presence.acquired(uid, access, {}, {
                    'owner_device_id': state['device_id'], 'owner_epoch': state['music_epoch']},
                    {'device_id': state['device_id']})
        return state, family

    def _prune(self):
        now = self.now()
        # Keep the ordering fence after presentation expires; a delayed old
        # sample must not revive expired controls or regress a newer position.
        self.owners = {uid: value for uid, value in self.owners.items() if value['retain_until'] > now}
        self.commands = {key: value for key, value in self.commands.items() if value['expires'] + 60 > now}

    @staticmethod
    def _number(value, maximum):
        if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= maximum:
            raise BookError('Invalid audiobook control state.', 400)
        return float(value)

    @staticmethod
    def _thumbnail(value):
        """Keep only tiny JPEGs with bounded decoded dimensions, never URLs."""
        if value is None: return None
        try:
            if not isinstance(value, str) or len(value) > 2000: return None
            image = base64.b64decode(value, validate=True)
            if len(image) > 1400 or not image.startswith(b'\xff\xd8\xff') or not image.endswith(b'\xff\xd9'): return None
            offset = 2
            while offset+4 <= len(image):
                if image[offset] != 255: return None
                marker = image[offset+1]
                length = int.from_bytes(image[offset+2:offset+4], 'big')
                if length < 2 or offset+2+length > len(image): return None
                if marker in (0xc0, 0xc2):
                    if length < 8: return None
                    height = int.from_bytes(image[offset+5:offset+7], 'big')
                    width = int.from_bytes(image[offset+7:offset+9], 'big')
                    return value if 0 < width <= 96 and 0 < height <= 96 else None
                if marker in (0xda, 0xd9): return None
                offset += 2+length
        except (ValueError, binascii.Error): pass
        return None

    def current(self, uid):
        state = self._state(uid)
        if not state: return None
        with self.condition:
            self._prune()
            owner = self.owners.get(uid)
            if not owner or owner['until'] <= self.now() or not self.matches(owner, self.identity(state)): return None
            value = {k: v for k, v in owner.items() if k not in ('until', 'retain_until', 'family')}
            # Rate-aware projection is anchored to the owner's confirmed sample,
            # not the arrival time of a later APNs message.
            if value['playing']:
                value['position'] = min(value['duration'], value['position'] + max(0, self.now()-value['timestamp'])*value['rate'])
            value['timestamp'] = self.now()
            return value

    def _publish(self, uid, state, family, data):
        position = self._number(data.get('position'), state['book']['duration'])
        rate = self._number(data.get('rate'), 3)
        if rate < .5 or type(data.get('playing')) is not bool or type(data.get('sequence')) is not int or not 0 < data['sequence'] <= 2**53:
            raise BookError('Invalid audiobook control state.', 400)
        if any(data.get(key) not in (10, 15, 20, 30, 60, 90) or type(data.get(key)) is not int for key in ('back_seconds', 'forward_seconds')):
            raise BookError('Invalid audiobook skip interval.', 400)
        artwork = self._thumbnail(data.get('artwork'))
        identity = self.identity(state)
        previous = self.owners.get(uid)
        if previous is None and len(self.owners) >= 256:
            raise BookError('Remote audiobook controls are busy. Reconnect shortly.', 503)
        if previous and self.matches(previous, identity) and data['sequence'] <= previous['sequence']:
            raise BookError('Audiobook control update is stale.', 409)
        self.owners[uid] = dict(identity, kind='audiobook', playID=str(state['revision']),
            sequence=data['sequence'], family=family, until=self.now()+self.FRESH_SECONDS,
            retain_until=min(state['expires'], self.now()+3600),
            title=state['title'][:100], artist=state['book'].get('author', '')[:100], album='Audiobook',
            destination='Another Arrify device', playing=data['playing'], position=position,
            duration=state['book']['duration'], timestamp=self.now(), rate=rate,
            backInterval=data['back_seconds'], forwardInterval=data['forward_seconds'], artwork=artwork)

    def dispatch(self, uid, access, data):
        common = {'action', 'lease', 'device_id', 'book_id', 'music_epoch', 'music_intent', 'sequence', 'position', 'playing', 'rate', 'back_seconds', 'forward_seconds'}
        action = data.get('action') if isinstance(data, dict) else None
        fields = common | ({'command_id', 'succeeded'} if action == 'ack' else set())
        if action == 'claim': fields |= {'command_id'}
        if action not in ('poll', 'ack', 'claim') or set(data) not in (fields, fields | {'artwork'}):
            raise BookError('Invalid audiobook control request.', 400)
        state, family = self._owner(uid, access, data)
        if action == 'claim':
            with self.a.lock:
                current = self._state(uid)
                if current is None or not self.matches(self.identity(state), self.identity(current)):
                    raise BookError('Audiobook ownership changed. Reconnect controls.',409)
                with self.condition:
                    self._prune()
                    item = self.commands.get(data['command_id'])
                    if (not item or item['uid'] != uid or not self.matches(item,self.identity(state)) or
                            item['status'] != 'pending' or not item['delivered'] or item['claimed'] or
                            item['expires'] <= self.now() or not self._controller_valid(uid,item)):
                        raise BookError('Audiobook command authorization expired. Reconnect controls.',409)
                    self._publish(uid,state,family,data)
                    item['claimed'] = True
                    return {'ok':True}
        with self.condition:
            self._prune()
            self._publish(uid, state, family, data)
            identity = self.identity(state)
            if action == 'ack':
                item = self.commands.get(data['command_id'])
                if (type(data['succeeded']) is not bool or not item or item['uid'] != uid or
                        not self.matches(item, identity) or not item['delivered'] or not item['claimed']):
                    raise BookError('Audiobook command changed.', 409)
                if item['status'] == 'pending':
                    item['status'] = 'expired' if item['expires'] <= self.now() else 'succeeded' if data['succeeded'] else 'failed'
                self.condition.notify_all()
                return {'ok': True}
            if uid in self.waiters: raise BookError('Audiobook owner is already connected.', 409)
            self.waiters.add(uid)
        deadline = time.monotonic() + self.POLL_SECONDS
        try:
            while True:
                # Same account->mailbox lock order as enqueue/receipt. Waiting
                # never holds account.lock, so revocation and ACKs can proceed.
                with self.a.lock:
                    current = self._state(uid)
                    with self.condition:
                        version = self.change
                        if current is None or not self.matches(identity, self.identity(current)):
                            return {'command': None}
                        for key, item in self.commands.items():
                            if (item['uid'] == uid and self.matches(item, identity) and item['status'] == 'pending'
                                    and not item['delivered'] and item['expires'] > self.now()):
                                if not self._controller_valid(uid, item):
                                    item['status'] = 'failed'
                                    continue
                                # At most once delivery. A lost HTTP response is
                                # not permission to repeat a seek or skip.
                                item['delivered'] = True
                                return {'command': {k: item[k] for k in ('action', 'value', 'expires', 'epoch')} |
                                        {'id': key, 'session_id': item['sessionID'], 'book_id': item['trackID']}}
                with self.condition:
                    remaining = deadline-time.monotonic()
                    if remaining <= 0: return {'command': None}
                    if version == self.change: self.condition.wait(remaining)
        finally:
            with self.condition: self.waiters.discard(uid)

    def enqueue(self, uid, identity, command, value=None):
        current = self.current(uid)
        if not current or not self.matches(current, identity):
            raise NativeError(409, 'playback_changed', 'Open Arrify on the playing device to reconnect audiobook controls.')
        if command not in ('pause', 'resume', 'back', 'forward', 'seek', 'rate'):
            raise NativeError(400, 'invalid_command', 'Unsupported audiobook command.')
        if command in ('seek', 'rate'):
            if type(value) not in (float, int) or not math.isfinite(value):
                raise NativeError(400, 'invalid_position', 'Provide a finite control value.')
            if command == 'seek':
                if current['duration'] <= 0: raise NativeError(409, 'duration_unavailable', 'Audiobook duration is unavailable.')
                value = min(current['duration'], max(0, value))
            elif not .5 <= value <= 3: raise NativeError(400, 'invalid_rate', 'Choose a supported playback rate.')
        elif value is not None:
            raise NativeError(400, 'invalid_request', 'Unexpected audiobook control value.')
        with self.a.lock:
            if not self._controller_valid(uid, identity):
                raise NativeError(403, 'control_revoked', 'Reconnect audiobook controls.')
        with self.condition:
            self._prune()
            if len(self.commands) >= 4096:
                raise NativeError(429, 'rate_limited', 'Remote controls are busy. Reconnect shortly.')
            if any(x['uid'] == uid and x['status'] == 'pending' and x['expires'] > self.now() for x in self.commands.values()):
                raise NativeError(409, 'command_pending', 'Wait for the previous audiobook control to finish.')
            # Bound completed receipts per account as well as by age.
            old = [k for k, x in self.commands.items() if x['uid'] == uid]
            for key in old[:-15]: self.commands.pop(key, None)
            key = secrets.token_hex(16)
            scope = {k: identity[k] for k in ('owner', 'epoch', 'sessionID', 'trackID', 'controllerFamily', 'controlSession')}
            self.commands[key] = dict(scope, uid=uid, action=command, value=value,
                                      expires=self.now()+self.COMMAND_SECONDS, status='pending', delivered=False, claimed=False)
            self.change += 1
            self.condition.notify_all()
            return key

    def receipt(self, uid, command_id, identity):
        current = self.current(uid)
        with self.condition:
            self._prune()
            item = self.commands.get(command_id)
            if not item or item['uid'] != uid or not self.matches(item, identity):
                raise NativeError(404, 'command_unknown', 'This command result is unavailable. Do not repeat it automatically.')
            if not current or not self.matches(current, identity) or item['expires'] <= self.now():
                if item['status'] == 'pending': item['status'] = 'expired'
            return {'status': item['status']}
