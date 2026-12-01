"""Scoped Now Playing extension grants; no account refresh tokens or audio access.

A grant is tied to an authenticated family and playback owner epoch. Every read
and command requires a one-use LAN proof. Pushes never carry authorization.
"""
import json
import math
import re
import secrets
import time
from .native_auth import NativeError


class RemoteMedia:
    def __init__(self, activities):
        self.live = activities
        self.a = activities.a
        self.sent = {}
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS remote_media_sessions(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                grant_digest TEXT NOT NULL UNIQUE, owner TEXT NOT NULL, epoch INTEGER NOT NULL,
                expires INTEGER NOT NULL, verified_until INTEGER NOT NULL, token TEXT UNIQUE)''')

    def create(self, uid, access, data):
        fields = {'id', 'owner_device_id', 'owner_epoch', 'nonce', 'proof'}
        if not isinstance(data, dict) or set(data) != fields or not isinstance(data['id'], str) or not re.fullmatch(r'[A-Za-z0-9-]{1,64}', data['id']):
            raise NativeError(400, 'invalid_request', 'Invalid remote session.')
        if not self.live.enabled:
            raise NativeError(503, 'push_unavailable', 'Remote updates are unavailable.')
        with self.a.lock:
            family = self.live.local_presence.family(uid, access)
            try: self.a.rate_limit(('remote-media-create',family),12,60)
            except ValueError: raise NativeError(429,'rate_limited','Retry shortly.') from None
            status = self.live.listening.state(uid)['listening']
            if (data['owner_device_id'], data['owner_epoch']) != (status['owner'], status['epoch']) or type(data['owner_epoch']) is not int:
                raise NativeError(409, 'playback_changed', 'Playback moved.')
            if not self.live.local_presence.consume(uid, family, status['owner'], status['epoch'], 'status', data['nonce'], data['proof']):
                raise NativeError(403, 'local_network_required', 'Both devices must be on the same local network.')
            now = int(time.time())
            self.a.db.execute('DELETE FROM remote_media_sessions WHERE expires<=?', (now,))
            count = self.a.db.execute('SELECT count(*) FROM remote_media_sessions r JOIN native_families f ON r.family=f.id WHERE f.user_id=?', (uid,)).fetchone()[0]
            if count >= 4: raise NativeError(429, 'too_many_sessions', 'Stop an existing remote session.')
            if self.a.db.execute('SELECT 1 FROM remote_media_sessions WHERE id=?', (data['id'],)).fetchone():
                raise NativeError(409, 'session_exists', 'Start a new remote session.')
            grant = secrets.token_hex(32)
            self.a.db.execute('INSERT INTO remote_media_sessions VALUES(?,?,?,?,?,?,?,NULL)',
                (data['id'], family, self.a.digest(grant), status['owner'], status['epoch'], now+7*3600, now+90))
            return {'grant': grant, 'expires': now+7*3600}

    def _row(self, grant):
        if not isinstance(grant, str) or not re.fullmatch('[0-9a-f]{64}', grant):
            raise NativeError(401, 'unauthenticated', 'Open Arrify to reconnect controls.')
        now = int(time.time())
        row = self.a.db.execute('''SELECT r.*, f.user_id FROM remote_media_sessions r
            JOIN native_families f ON r.family=f.id JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
            WHERE r.grant_digest=? AND r.expires>? AND f.expires>? AND s.expires>?
            AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''', (self.a.digest(grant), now, now, now)).fetchone()
        if not row: raise NativeError(401, 'unauthenticated', 'Open Arrify to reconnect controls.')
        return dict(row)

    def dispatch(self, grant, data):
        if not isinstance(data, dict): raise NativeError(400, 'invalid_request', 'Invalid remote request.')
        action = data.get('action')
        fields = {'action'} if action == 'end' else {'action', 'purpose'} if action == 'challenge' else {'action', 'nonce', 'proof'}
        if action == 'register': fields |= {'token'}
        if action == 'control': fields |= {'command'}
        if action not in ('end', 'challenge', 'read', 'register', 'control') or set(data) != fields:
            raise NativeError(400, 'invalid_request', 'Invalid remote request.')
        with self.a.lock:
            row = self._row(grant)
            try: self.a.rate_limit(('remote-media', row['family']), 90, 60)
            except ValueError: raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
            if action == 'end':
                self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=?', (row['id'],))
                return {'ok': True}
            state = self.live.listening.state(row['user_id']); status = state['listening']
            if (status['owner'], status['epoch']) != (row['owner'], row['epoch']):
                raise NativeError(409, 'playback_changed', 'Playback moved.')
            if action == 'challenge':
                return self.live.local_presence.challenge(row['user_id'], row['family'], row['owner'], row['epoch'], data['purpose'])
            purpose = data.get('command', 'status')
            if purpose not in ('status', 'pause', 'resume', 'previous', 'next') or (action == 'control' and purpose not in ('pause','resume','previous','next')):
                raise NativeError(400, 'invalid_command', 'Unsupported remote control.')
            if not self.live.local_presence.consume(row['user_id'], row['family'], row['owner'], row['epoch'], purpose, data['nonce'], data['proof']):
                raise NativeError(403, 'local_network_required', 'Both devices must be on the same local network.')
            if action == 'register':
                token = data['token']
                if not isinstance(token, str) or not re.fullmatch('[0-9a-f]{64,512}', token):
                    raise NativeError(400, 'invalid_token', 'Invalid push token.')
                old = self.a.db.execute('SELECT id FROM remote_media_sessions WHERE token=?', (token,)).fetchone()
                if old and old[0] != row['id']: raise NativeError(409, 'token_conflict', 'Start a new remote session.')
                self.a.db.execute('UPDATE remote_media_sessions SET token=? WHERE id=?', (token,row['id']))
            if action == 'control':
                # Delegate to the existing command implementation; never take ownership.
                self.live.listening.command(row['user_id'], {'action': purpose,
                    'device_id': self.a.digest('lockscreen:'+row['family']), 'expected_revision': status['revision'],
                    'transition_id': secrets.token_hex(16)})
                state = self.live.listening.state(row['user_id'])
            self.a.db.execute('UPDATE remote_media_sessions SET verified_until=? WHERE id=?', (int(time.time())+90,row['id']))
            return self.attributes(row,state)

    def attributes(self, row, state):
        status = state['listening']; track = state.get('track') or {}
        def finite(value):
            try: value=float(value)
            except (ValueError,TypeError): return 0.0
            return max(0.0,value) if math.isfinite(value) else 0.0
        return dict(id=row['id'], owner=row['owner'], epoch=row['epoch'],
            trackID=str(track.get('id') or ''), title=str(track.get('title') or '')[:100],
            artist=str(track.get('artist') or '')[:100], album=str(track.get('album') or '')[:100],
            destination=str(status.get('output') or status.get('device_name') or 'Another device')[:80],
            playing=bool(status['playing']), position=finite(state.get('position')), duration=finite(status.get('duration')),
            timestamp=time.time(), artwork=self.live.artwork.get(track.get('id')))

    def tick(self):
        now = int(time.time())
        with self.a.lock:
            rows = [dict(r) for r in self.a.db.execute('''SELECT r.*,f.user_id FROM remote_media_sessions r
                JOIN native_families f ON r.family=f.id JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
                WHERE f.expires>? AND s.expires>? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',(now,now))]
        active = {r['id'] for r in rows}; self.sent = {k:v for k,v in self.sent.items() if k in active}
        for row in rows:
            state = self.live.listening.state(row['user_id']); status = state['listening']
            ended = row['expires'] <= now or row['verified_until'] <= now or (status['owner'],status['epoch']) != (row['owner'],row['epoch']) or not state.get('track') or now-status.get('seen',0)>120
            if not row['token']:
                if ended:
                    with self.a.lock: self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=?',(row['id'],))
                continue
            attributes = self.attributes(row,state) if not ended else {'id':row['id']}
            fingerprint = json.dumps({k:v for k,v in attributes.items() if k not in ('position','timestamp')},sort_keys=True)+str(status.get('seek_intent'))+str(status.get('play_id'))
            previous = self.sent.get(row['id'])
            if not ended and previous and previous[0]==fingerprint and now-previous[1]<45: continue
            payload={'aps':{'timestamp':now,'event':'end' if ended else 'update','attributes':attributes}}
            if len(json.dumps(payload,ensure_ascii=False).encode())>3900: attributes['artwork']=None
            with self.a.lock:
                if not self.a.db.execute('SELECT 1 FROM remote_media_sessions WHERE id=?',(row['id'],)).fetchone(): continue
            code, reason = self.live.sender.send(row['token'],payload,row['id'],push_type='nowplaying')
            if code==200 or code==410 or (code==400 and reason in ('BadDeviceToken','DeviceTokenNotForTopic')):
                if ended or code!=200:
                    with self.a.lock: self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=?',(row['id'],))
                    self.sent.pop(row['id'],None)
                else:
                    with self.a.lock:
                        if self.a.db.execute('SELECT 1 FROM remote_media_sessions WHERE id=?',(row['id'],)).fetchone():
                            self.sent[row['id']]=(fingerprint,now)
            else:
                self.live.retry_after=now+30
                return
