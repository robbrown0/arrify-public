"""Durable, account-scoped native speaker queues with stable occurrences.

Prefetch and media downloads never establish that a track is playing. Queue
ownership comes from a linked family, not a room name, and each protocol uses a
separate namespace. Existing phone and custom Alexa queues are untouched.
"""
import base64
import hashlib
import hmac
import json
import math
import re
import secrets
import time
from urllib.parse import urlencode
from .release_year import display_title

QUEUE_SECONDS = 86400
MEDIA_SECONDS = 3600
MAX_ITEMS = 10000
MAX_QUEUES = 32
TOKEN = re.compile(r'[a-f0-9]{32}')


class SpeakerQueueError(ValueError):
    pass


class SpeakerQueues:
    def __init__(self, server, auth, protocol, *, now=time.time, channel_track=None):
        if protocol not in ('alexa-music', 'alexa-sonos', 'sonos'):
            raise ValueError('Choose a native speaker protocol.')
        self.s, self.a, self.auth = server, server.accounts, auth
        self.protocol, self.now, self.channel_track = protocol, now, channel_track
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS speaker_queues(
                id TEXT PRIMARY KEY, protocol TEXT NOT NULL,
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                request TEXT NOT NULL, selection TEXT NOT NULL, state TEXT NOT NULL,
                expires INTEGER NOT NULL, UNIQUE(protocol,family,request));
              CREATE TABLE IF NOT EXISTS speaker_queue_items(
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL, occurrence TEXT NOT NULL, track INTEGER NOT NULL,
                PRIMARY KEY(queue,occurrence), UNIQUE(queue,ordinal));
              CREATE INDEX IF NOT EXISTS speaker_queue_expiry ON speaker_queues(expires);
            ''')

    def valid_user(self, user):
        if not self.auth.family_valid(user['id'], user['family']):
            raise PermissionError('Link your Arrify account again.')

    def load(self, user, queue):
        self.valid_user(user)
        if not isinstance(queue, str) or not TOKEN.fullmatch(queue):
            raise SpeakerQueueError('Queue not found.')
        row = self.a.db.execute('''SELECT * FROM speaker_queues
            WHERE id=? AND protocol=? AND family=? AND expires>?''',
            (queue, self.protocol, user['family'], int(self.now()))).fetchone()
        if not row:
            raise SpeakerQueueError('Queue not found.')
        self.a.db.execute('UPDATE speaker_queues SET expires=? WHERE id=?',
                          (int(self.now()) + QUEUE_SECONDS, queue))
        return dict(row), json.loads(row['state'])

    def create(self, user, ids, *, label, request, content_id, channel=None):
        if (not isinstance(ids, list) or not 1 <= len(ids) <= MAX_ITEMS
                or any(type(tid) is not int or tid <= 0 for tid in ids)
                or not isinstance(label, str) or not 1 <= len(label) <= 200
                or not isinstance(request, str) or not 1 <= len(request) <= 512
                or not isinstance(content_id, str) or not 1 <= len(content_id) <= 512
                or (channel is not None and (not isinstance(channel, str) or not 1 <= len(channel) <= 200))):
            raise SpeakerQueueError('Invalid speaker selection.')
        if channel and self.channel_track is None:
            raise SpeakerQueueError('Channels are unavailable.')
        with self.s.library.index_lock:
            if any(tid not in self.s.library.tracks for tid in ids):
                raise SpeakerQueueError('A selected song is no longer available.')
        identity = hashlib.sha256(json.dumps([ids, label, content_id, channel], separators=(',', ':')).encode()).hexdigest()
        request = hashlib.sha256(request.encode()).hexdigest()
        with self.a.transaction():
            self.valid_user(user)
            # Locally owned queues can remain paused on a receiver across a
            # restart. Their controller must prove ownership before renewal;
            # unrelated queue creation cannot erase that durable proof.
            self.a.db.execute("DELETE FROM speaker_queues WHERE expires<=? AND protocol<>'alexa-sonos'", (int(self.now()),))
            old = self.a.db.execute('SELECT id,selection FROM speaker_queues WHERE protocol=? AND family=? AND request=?',
                                   (self.protocol, user['family'], request)).fetchone()
            if old:
                if not hmac.compare_digest(old['selection'], identity):
                    raise SpeakerQueueError('A request cannot select different content twice.')
                return old['id']
            count = self.a.db.execute('SELECT count(*) FROM speaker_queues WHERE protocol=? AND family=?',
                                     (self.protocol, user['family'])).fetchone()[0]
            if count >= (64 if self.protocol == 'alexa-sonos' else MAX_QUEUES):
                raise SpeakerQueueError('Too many active speaker queues.')
            queue = secrets.token_hex(16)
            state = {'label': label, 'content_id': content_id, 'channel': channel, 'closed': False}
            self.a.db.execute('INSERT INTO speaker_queues VALUES(?,?,?,?,?,?,?)',
                (queue, self.protocol, user['family'], request, identity, json.dumps(state), int(self.now()) + QUEUE_SECONDS))
            self.a.db.executemany('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                ((queue, index, secrets.token_hex(16), tid) for index, tid in enumerate(ids)))
        return queue

    def current(self, queue, occurrence):
        if not isinstance(occurrence, str) or not TOKEN.fullmatch(occurrence):
            raise SpeakerQueueError('Queue item not found.')
        row = self.a.db.execute('SELECT * FROM speaker_queue_items WHERE queue=? AND occurrence=?',
                                (queue, occurrence)).fetchone()
        if not row:
            raise SpeakerQueueError('Queue item not found.')
        return dict(row)

    def window(self, user, queue, occurrence=None, *, previous=0, upcoming=1):
        if (type(previous) is not int or type(upcoming) is not int
                or not 0 <= previous <= 32 or not 0 <= upcoming <= 32):
            raise SpeakerQueueError('Choose a bounded queue window.')
        with self.a.transaction():
            row, state = self.load(user, queue)
            if state['closed']:
                raise SpeakerQueueError('This speaker session ended.')
            if occurrence is None:
                center = self.a.db.execute('SELECT * FROM speaker_queue_items WHERE queue=? ORDER BY ordinal LIMIT 1',
                                           (queue,)).fetchone()
                if not center:
                    raise SpeakerQueueError('Queue item not found.')
                center = dict(center)
            else:
                center = self.current(queue, occurrence)
            end = center['ordinal'] + upcoming
            last = self.a.db.execute('SELECT max(ordinal) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0]
            if state.get('channel'):
                # Extend only the requested look-ahead. Repeated window/Next
                # requests retain the same IDs and never skip unheard songs.
                while last < end:
                    recent = [r[0] for r in self.a.db.execute(
                        'SELECT track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal DESC LIMIT 64', (queue,))]
                    tid = self.channel_track(state['channel'], list(reversed(recent)))
                    if type(tid) is not int or tid not in self.s.library.tracks:
                        raise SpeakerQueueError('The channel has no available next song.')
                    last += 1
                    self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                                      (queue, last, secrets.token_hex(16), tid))
                # Channels keep a rolling history, not an ever-growing JSON
                # document. Preserve enough previous items for normal controls.
                self.a.db.execute('DELETE FROM speaker_queue_items WHERE queue=? AND ordinal<?',
                                  (queue, max(0, center['ordinal'] - 128)))
            items = [dict(r) for r in self.a.db.execute('''SELECT * FROM speaker_queue_items
                WHERE queue=? AND ordinal BETWEEN ? AND ? ORDER BY ordinal''',
                (queue, max(0, center['ordinal'] - previous), end))]
            return {'queue': queue, 'content_id': state['content_id'], 'label': state['label'],
                    'channel': state.get('channel'), 'items': items,
                    'beginning': not self.a.db.execute('SELECT 1 FROM speaker_queue_items WHERE queue=? AND ordinal<?',
                                                      (queue, items[0]['ordinal'])).fetchone(),
                    'end': not state.get('channel') and items[-1]['ordinal'] == last}

    def adjacent(self, user, queue, occurrence, direction):
        if direction not in (-1, 1):
            raise SpeakerQueueError('Choose next or previous.')
        result = self.window(user, queue, occurrence, previous=int(direction < 0), upcoming=int(direction > 0))
        with self.a.lock:
            current = self.current(queue, occurrence)
        return next((row for row in result['items'] if row['ordinal'] == current['ordinal'] + direction), None)

    def close(self, user, queue):
        with self.a.transaction():
            _, state = self.load(user, queue)
            state['closed'] = True
            self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?', (json.dumps(state), queue))

    def sign(self, claims):
        body = base64.urlsafe_b64encode(json.dumps(claims, sort_keys=True, separators=(',', ':')).encode()).decode().rstrip('=')
        digest = hmac.digest(self.s.stream_grants.key, ('arrify-speaker-media-v1:' + body).encode(), 'sha256')
        return body + '.' + base64.urlsafe_b64encode(digest).decode().rstrip('=')

    def media_url(self, user, queue, occurrence, role):
        if role not in ('audio', 'artwork'):
            raise SpeakerQueueError('Invalid speaker media role.')
        with self.a.transaction():
            _, state = self.load(user, queue)
            if state['closed']:
                raise SpeakerQueueError('This speaker session ended.')
            row = self.current(queue, occurrence)
        claims = {'v': 1, 'p': self.protocol, 'u': user['id'], 'f': user['family'], 'q': queue,
                  'i': occurrence, 't': row['track'], 'r': role, 'x': int(self.now()) + MEDIA_SECONDS}
        prefix = {'alexa-music': '/api/v1/alexa/music/', 'alexa-sonos': '/api/v1/alexa/sonos/',
                  'sonos': '/api/v1/sonos/'}[self.protocol]
        return self.auth.origin + prefix + role + '/' + str(row['track']) + ('.mp3' if role == 'audio' else '') + '?' + urlencode({'grant': self.sign(claims)})

    def stream_identity(self, token, tid, role, check_expiry=True):
        try:
            if not isinstance(token, str) or len(token) > 2048 or token.count('.') != 1:
                raise ValueError()
            body, supplied = token.split('.')
            wanted = base64.urlsafe_b64encode(hmac.digest(self.s.stream_grants.key,
                ('arrify-speaker-media-v1:' + body).encode(), 'sha256')).decode().rstrip('=')
            if not hmac.compare_digest(supplied, wanted):
                raise ValueError()
            claims = json.loads(base64.b64decode(body + '=' * (-len(body) % 4), altchars=b'-_', validate=True))
            if (not isinstance(claims, dict) or set(claims) != {'v', 'p', 'u', 'f', 'q', 'i', 't', 'r', 'x'}
                    or claims['v'] != 1 or claims['p'] != self.protocol or claims['r'] != role
                    or type(claims['u']) is not int or type(claims['t']) is not int or claims['t'] != tid
                    or type(claims['x']) is not int or claims['x'] > int(self.now()) + MEDIA_SECONDS + 60
                    or (check_expiry and claims['x'] <= int(self.now()))
                    or not isinstance(claims['f'], str)):
                raise ValueError()
            user = {'id': claims['u'], 'family': claims['f']}
            with self.a.transaction():
                _, state = self.load(user, claims['q'])
                item = self.current(claims['q'], claims['i'])
                if state['closed'] or item['track'] != tid:
                    raise ValueError()
            return user
        except (ValueError, TypeError, KeyError, UnicodeError):
            raise PermissionError('Invalid speaker media link.') from None

    def metadata(self, tid):
        with self.s.library.index_lock:
            row = self.s.library.tracks.get(tid)
            if row is None:
                raise SpeakerQueueError('Song no longer available.')
            # Native Alexa also uses this field for speech and selection labels.
            title = (str(row.get('title') or '')[:200] if self.protocol == 'alexa-music'
                     else display_title(row, max_length=200))
            result = {'id': tid, 'title': title or 'Unknown song',
                      'artist': str(row.get('artist') or 'Unknown artist')[:200],
                      'album': str(row.get('album') or '')[:200],
                      'artist_id': row.get('artist_id'), 'album_id': row.get('album_id')}
            if self.protocol == 'alexa-music':
                result['display_title'] = display_title(row, max_length=200) or 'Unknown song'
            duration = row.get('duration')
            if type(duration) in (int, float) and math.isfinite(duration) and 0 < duration <= 86400:
                result['duration'] = duration
            return result
