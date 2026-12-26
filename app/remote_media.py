"""Scoped Now Playing extension grants; no account refresh tokens or audio access.

A grant is tied to an authenticated family and playback owner epoch. Every read
and command requires a one-use LAN proof. Pushes never carry authorization.
"""
import json
import math
import re
import secrets
import subprocess
from .library import PlaybackConflict
import time
from .native_auth import NativeError
from .release_year import display_title


class RemoteMedia:
    def __init__(self, activities):
        self.live = activities
        self.a = activities.a
        self.sent = {}
        self.books = None
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS remote_media_sessions(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                grant_digest TEXT NOT NULL UNIQUE, owner TEXT NOT NULL, epoch INTEGER NOT NULL,
                expires INTEGER NOT NULL, verified_until INTEGER NOT NULL, token TEXT UNIQUE)''')
            columns = {r[1] for r in self.a.db.execute('PRAGMA table_info(remote_media_sessions)')}
            for name, default in [('kind','music'),('session_id',''),('transport','nowplaying')]:
                if name not in columns:
                    self.a.db.execute(f"ALTER TABLE remote_media_sessions ADD COLUMN {name} TEXT NOT NULL DEFAULT '{default}'")

    def discovery(self, uid):
        book = self.books.current(uid) if self.books else None
        if book:
            return dict(owner=book['owner'], epoch=book['epoch'], kind='audiobook',
                        session_id=book['sessionID'], track_id=book['trackID'])
        if self.books and self.books.owns_session(uid):
            raise NativeError(409, 'owner_unavailable', 'Open Arrify on the playing device to reconnect audiobook controls.')
        state = self.live.listening.state(uid)
        status = state['listening']
        if not status.get('owner') or not state.get('track'):
            raise NativeError(409, 'owner_unavailable', 'Waiting for playback.')
        return dict(owner=status['owner'], epoch=status['epoch'], kind='music',
                    session_id='', track_id=str(state['track'].get('id') or ''))

    def _current(self, row, artwork=True):
        found = self.discovery(row['user_id'])
        if (found['owner'],found['epoch'],found['kind'],found['session_id']) != (row['owner'],row['epoch'],row['kind'],row['session_id']):
            raise NativeError(409, 'playback_changed', 'Playback moved. Open Arrify to reconnect controls.')
        if row['kind'] == 'audiobook':
            book = self.books.current(row['user_id'])
            if not book: raise NativeError(409, 'owner_unavailable', 'Reconnect the playing device.')
            return None, dict(book, id=row['id'], playID=str(book.get('playID',0)), verifiedUntil=row['verified_until'], artwork=book.get('artwork'))
        state = self.live.listening.state(row['user_id'])
        return state, self.attributes(row,state,artwork=artwork)


    def create(self, uid, access, data):
        fields = {'id', 'owner_device_id', 'owner_epoch', 'nonce', 'proof'}
        if not isinstance(data, dict) or set(data) not in (fields, fields | {'kind','session_id','transport'}) or not isinstance(data['id'], str) or not re.fullmatch(r'[A-Za-z0-9-]{1,64}', data['id']):
            raise NativeError(400, 'invalid_request', 'Invalid remote session.')
        if not self.live.enabled:
            raise NativeError(503, 'push_unavailable', 'Remote updates are unavailable.')
        with self.a.lock:
            family = self.live.local_presence.family(uid, access)
            try: self.a.rate_limit(('remote-media-create',family),12,60)
            except ValueError: raise NativeError(429,'rate_limited','Retry shortly.') from None
            status = self.discovery(uid)
            kind, session_id, transport = data.get('kind','music'), data.get('session_id',''), data.get('transport','nowplaying')
            if (kind, session_id) != (status['kind'],status['session_id']) or transport not in ('nowplaying','liveactivity'):
                raise NativeError(409, 'playback_changed', 'Content changed. Reconnect controls.')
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
            self.a.db.execute('INSERT INTO remote_media_sessions(id,family,grant_digest,owner,epoch,expires,verified_until,token,kind,session_id,transport) VALUES(?,?,?,?,?,?,?,NULL,?,?,?)',
                (data['id'], family, self.a.digest(grant), status['owner'], status['epoch'], now+7*3600, now+90,kind,session_id,transport))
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
        if action == 'receipt': fields |= {'commandID'}
        if action == 'control':
            fields |= {'command'}
            if data.get('command') == 'seek' or data.get('kind') == 'audiobook':
                fields |= {'trackID', 'playID', 'epoch', 'kind', 'sessionID'}
                if data.get('command') in ('seek','rate'): fields |= {'position'}
        if action not in ('end', 'challenge', 'read', 'register', 'control', 'receipt') or set(data) != fields:
            raise NativeError(400, 'invalid_request', 'Invalid remote request.')
        with self.a.lock:
            row = self._row(grant)
            try: self.a.rate_limit(('remote-media', row['family']), 90, 60)
            except ValueError: raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
            if action == 'end':
                self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=?', (row['id'],))
                return {'ok': True}
            state, attributes = self._current(row, artwork=False)
            status = state['listening'] if state else {}
            if action == 'challenge':
                return self.live.local_presence.challenge(row['user_id'], row['family'], row['owner'], row['epoch'], data['purpose'])
            purpose = 'receipt' if action == 'receipt' else data.get('command', 'status')
            allowed = ('pause','resume','back','forward','seek','rate') if row['kind'] == 'audiobook' else ('pause','resume','previous','next','seek')
            if purpose not in ('status','receipt') + allowed or (action == 'control' and purpose not in allowed):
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
                if token != row['token']: self.sent.pop(row['id'], None)
            self.a.db.execute('UPDATE remote_media_sessions SET verified_until=? WHERE id=?', (int(time.time())+90,row['id']))
            row['verified_until']=int(time.time())+90
            attributes['verifiedUntil']=row['verified_until']
            if action == 'receipt':
                if row['kind'] != 'audiobook': raise NativeError(400,'invalid_command','Unsupported command receipt.')
                result = self.books.receipt(row['user_id'],data['commandID'],attributes)
                return dict(result, state=attributes)
            if action == 'control' and row['kind'] == 'audiobook':
                if (data['kind'],data['sessionID'],data['trackID'],data['epoch']) != ('audiobook',row['session_id'],attributes['trackID'],str(row['epoch'])):
                    raise NativeError(409,'playback_changed','The audiobook session changed.')
                value = None
                if purpose in ('seek','rate'):
                    try:
                        value=float(data['position'])
                        if isinstance(data['position'],bool) or not math.isfinite(value): raise ValueError()
                    except (ValueError,TypeError): raise NativeError(400,'invalid_position','Provide a finite value.') from None
                command_id = self.books.enqueue(row['user_id'],dict(attributes,controllerFamily=row['family'],controlSession=row['id']),purpose,value)
                return dict(status='pending', commandID=command_id)
            if action == 'control':
                command = {'action': purpose, 'device_id': self.a.digest('lockscreen:'+row['family']),
                    'expected_revision': status['revision'], 'transition_id': secrets.token_hex(16)}
                if purpose == 'seek':
                    if data['kind'] != 'music' or data['sessionID'] != '':
                        raise NativeError(409, 'playback_changed', 'Content changed.')
                    # Bind to the item AND play identity; the same song can recur in a queue.
                    if (data['trackID'], data['playID'], data['epoch']) != (str((state.get('track') or {}).get('id') or ''), str(status['play_id']), str(row['epoch'])):
                        raise NativeError(409, 'playback_changed', 'Refresh controls before seeking.')
                    try:
                        position = float(data['position'])
                        duration = float(status.get('duration') or 0)
                        if isinstance(data['position'], bool) or not math.isfinite(position) or not math.isfinite(duration) or duration <= 0:
                            raise ValueError()
                    except (TypeError, ValueError):
                        raise NativeError(400, 'invalid_position', 'A finite position and known duration are required.') from None
                    command.update(position=max(0, min(position, duration, 86400)), expected_current=state['track']['id'])
                # Delegate under the same account lock; no separate read/command race.
                try: self.live.listening.command(row['user_id'], command)
                except PlaybackConflict:
                    raise NativeError(409, 'playback_changed', 'Refresh controls before trying again.') from None
                state = self.live.listening.state(row['user_id'])
            self.a.db.execute('UPDATE remote_media_sessions SET verified_until=? WHERE id=?', (int(time.time())+90,row['id']))
            row['verified_until'] = int(time.time())+90
            return self._current(row)[1]

    def attributes(self, row, state, artwork=True):
        status = state['listening']; track = state.get('track') or {}
        def finite(value):
            try: value=float(value)
            except (ValueError,TypeError): return 0.0
            return max(0.0,value) if math.isfinite(value) else 0.0
        return dict(id=row['id'], owner=row['owner'], epoch=row['epoch'],
            trackID=str(track.get('id') or ''), title=display_title(track, max_length=100),
            artist=str(track.get('artist') or '')[:100], album=str(track.get('album') or '')[:100],
            destination=str(status.get('output') or status.get('device_name') or 'Another device')[:80],
            playing=bool(status['playing']), position=finite(state.get('position')), duration=finite(status.get('duration')),
            timestamp=time.time(), verifiedUntil=row['verified_until'], playID=str(status.get('play_id', 0)),
            kind='music', sessionID='', rate=1.0, backInterval=30, forwardInterval=30,
            artwork=self.live.artwork.cached(track.get('id')) if artwork else None)

    def tick(self):
        now = int(time.time())
        with self.a.lock:
            rows = [dict(r) for r in self.a.db.execute('''SELECT r.*,f.user_id FROM remote_media_sessions r
                JOIN native_families f ON r.family=f.id JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
                WHERE f.expires>? AND s.expires>? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',(now,now))]
        active = {r['id'] for r in rows}; self.sent = {k:v for k,v in self.sent.items() if k in active}
        for row in rows:
            try:
                with self.a.lock: state, attributes = self._current(row, artwork=row['expires'] > now and row['verified_until'] > now)
                status = state['listening'] if state else {}
                ended = row['expires'] <= now or row['verified_until'] <= now or (state is not None and now-status.get('seen',0)>120)
            except NativeError:
                attributes={}; status={}; ended=True
            if not row['token']:
                if ended:
                    with self.a.lock: self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=? AND token IS NULL AND verified_until=?',(row['id'],row['verified_until']))
                continue
            attributes = attributes if not ended else {'id':row['id']}
            fingerprint = json.dumps({k:v for k,v in attributes.items() if k not in ('position','timestamp','verifiedUntil','sequence')},sort_keys=True)+str(status.get('seek_intent'))+str(status.get('play_id'))
            previous = self.sent.get(row['id'])
            if not ended and previous and previous[0]==fingerprint and now-previous[1]<45: continue
            payload={'aps':{'timestamp':now,'event':'end' if ended else 'update','attributes':attributes}}
            if row['transport'] == 'liveactivity':
                content = dict(title=attributes.get('title','Playback ended'),artist=attributes.get('artist',''),destination=attributes.get('destination',''),playing=attributes.get('playing',False),updatedAt=attributes.get('timestamp',now),artwork=attributes.get('artwork'),kind=row['kind'],remoteSessionID=row['id'],bookID=attributes.get('trackID'))
                payload={'aps':{'timestamp':now,'event':'end' if ended else 'update','content-state':content,'stale-date':min(now+90,row['verified_until'])}}
                if ended: payload['aps']['dismissal-date']=now
            if len(json.dumps(payload,ensure_ascii=False).encode())>3900:
                attributes['artwork']=None
                if row['transport']=='liveactivity': content['artwork']=None
            with self.a.lock:
                if not self.a.db.execute('SELECT 1 FROM remote_media_sessions WHERE id=? AND token=? AND verified_until=?',(row['id'],row['token'],row['verified_until'])).fetchone(): continue
            try: code, reason = self.live.sender.send(row['token'],payload,row['id'],push_type=row['transport'])
            except (OSError, ValueError, subprocess.SubprocessError):
                self.live.retry_after=now+30
                return
            if code==200 or code==410 or (code==400 and reason in ('BadDeviceToken','DeviceTokenNotForTopic')):
                if ended or code!=200:
                    with self.a.lock:
                        removed=self.a.db.execute('DELETE FROM remote_media_sessions WHERE id=? AND token=? AND verified_until=?',(row['id'],row['token'],row['verified_until'])).rowcount
                        if removed: self.sent.pop(row['id'],None)
                else:
                    with self.a.lock:
                        if self.a.db.execute('SELECT 1 FROM remote_media_sessions WHERE id=? AND token=?',(row['id'],row['token'])).fetchone():
                            self.sent[row['id']]=(fingerprint,now)
            else:
                self.live.retry_after=now+30
                return
