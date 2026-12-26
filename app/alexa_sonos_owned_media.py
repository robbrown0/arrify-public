"""Stable media grants for an account's retained, locally owned Sonos queue."""
import base64
import hmac
import json
import re
import time
from urllib.parse import urlencode
from .speaker_queues import SpeakerQueues, SpeakerQueueError, TOKEN, QUEUE_SECONDS

MEDIA_SECONDS = 3600
MAX_LINKS = 8192
GRANT = re.compile(r'[A-Za-z0-9_-]{43}')


class OwnedSonosMedia(SpeakerQueues):
    """The injected lease callback must inspect SQLite only, under accounts lock.

    It must reject detached generations and unretained occurrences. ``fresh``
    additionally requires recent physical queue/source proof. Network reads and
    controller locks belong outside this callback and outside these transactions.
    """

    def __init__(self, server, auth, *, lease, channel_track=None, now=time.time):
        if not callable(lease):
            raise ValueError('An owned Sonos queue lease is required.')
        super().__init__(server, auth, 'alexa-sonos', now=now, channel_track=channel_track)
        self.lease = lease
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS alexa_sonos_media_bindings(
                queue TEXT PRIMARY KEY REFERENCES speaker_queues(id) ON DELETE CASCADE,
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                binding TEXT NOT NULL);
              CREATE TABLE IF NOT EXISTS alexa_sonos_media_links(
                digest TEXT PRIMARY KEY,
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                queue TEXT NOT NULL, occurrence TEXT NOT NULL, track INTEGER NOT NULL,
                role TEXT NOT NULL, expires INTEGER NOT NULL,
                FOREIGN KEY(queue,occurrence) REFERENCES speaker_queue_items(queue,occurrence) ON DELETE CASCADE,
                UNIQUE(family,queue,occurrence,role));
              CREATE INDEX IF NOT EXISTS alexa_sonos_media_family ON alexa_sonos_media_links(family);
            ''')

    @staticmethod
    def _binding(details):
        if not isinstance(details, dict):
            raise PermissionError('The Sonos queue is no longer owned.')
        fields = {}
        for key in ('device', 'coordinator', 'epoch'):
            value = details.get(key)
            if (type(value) not in (str, int) or isinstance(value, str) and not 1 <= len(value) <= 512
                    or key != 'epoch' and not isinstance(value, str)):
                raise PermissionError('The Sonos queue is no longer owned.')
            fields[key] = value
        return json.dumps(fields, sort_keys=True, separators=(',', ':'))

    def _owned(self, user, queue, occurrence, *, fresh, bind=False, allow_expired=False):
        """Read-only queue verification, except authenticated initial binding."""
        self.valid_user(user)
        if not isinstance(queue, str) or not TOKEN.fullmatch(queue):
            raise PermissionError('Invalid owned Sonos queue.')
        row = self.a.db.execute('''SELECT * FROM speaker_queues
            WHERE id=? AND protocol='alexa-sonos' AND family=?''',
            (queue, user['family'])).fetchone()
        if (not row or json.loads(row['state']).get('closed')
                or not allow_expired and row['expires'] <= int(self.now())):
            raise PermissionError('The Sonos queue is no longer available.')
        item = self.current(queue, occurrence) if occurrence is not None else None
        try:
            details = self.lease(user, queue, occurrence, fresh=fresh)
        except PermissionError:
            raise PermissionError('The Sonos queue is no longer owned.') from None
        binding = self._binding(details)
        previous = self.a.db.execute('SELECT * FROM alexa_sonos_media_bindings WHERE queue=?', (queue,)).fetchone()
        if previous:
            if previous['family'] != user['family'] or previous['binding'] != binding:
                raise PermissionError('The Sonos queue ownership changed.')
        elif bind:
            self.a.db.execute('INSERT INTO alexa_sonos_media_bindings VALUES(?,?,?)',
                              (queue, user['family'], binding))
        else:
            raise PermissionError('The Sonos queue is no longer owned.')
        return item, dict(details)

    def _grant(self, family, queue, occurrence, tid, role):
        body = 'arrify-alexa-sonos-media-v1:' + json.dumps(
            [family, queue, occurrence, tid, role], separators=(',', ':'))
        return base64.urlsafe_b64encode(hmac.digest(self.s.stream_grants.key,
            body.encode(), 'sha256')).decode().rstrip('=')

    def _url(self, grant, tid, role):
        return (self.auth.origin + '/api/v1/alexa/sonos/' + role + '/' + str(tid)
                + ('.mp3' if role == 'audio' else '') + '?' + urlencode({'grant': grant}))

    def _prune(self, user):
        # Expired retained links remain identifiable during trusted recovery.
        # Only unavailable queues or unretained occurrences may lose a lookup.
        rows = list(self.a.db.execute('SELECT * FROM alexa_sonos_media_links WHERE family=?', (user['family'],)))
        for row in rows:
            try:
                self._owned(user, row['queue'], row['occurrence'], fresh=False, allow_expired=True)
            except (PermissionError, SpeakerQueueError):
                self.a.db.execute('DELETE FROM alexa_sonos_media_links WHERE digest=?', (row['digest'],))

    def media_url(self, user, queue, occurrence, role):
        if role not in ('audio', 'artwork'):
            raise SpeakerQueueError('Invalid speaker media role.')
        if not isinstance(occurrence, str) or not TOKEN.fullmatch(occurrence):
            raise SpeakerQueueError('Queue item not found.')
        with self.a.transaction():
            item, _ = self._owned(user, queue, occurrence, fresh=False, bind=True)
            grant = self._grant(user['family'], queue, occurrence, item['track'], role)
            digest = self.a.digest(grant)
            row = self.a.db.execute('''SELECT * FROM alexa_sonos_media_links
                WHERE family=? AND queue=? AND occurrence=? AND role=?''',
                (user['family'], queue, occurrence, role)).fetchone()
            if row and (row['digest'] != digest or row['track'] != item['track']):
                raise PermissionError('The Sonos media occurrence changed.')
            if not row:
                count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE family=?',
                                         (user['family'],)).fetchone()[0]
                if count >= MAX_LINKS:
                    self._prune(user)
                    count = self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE family=?',
                                             (user['family'],)).fetchone()[0]
                if count >= MAX_LINKS:
                    raise SpeakerQueueError('Too many owned Sonos media items.')
                self.a.db.execute('INSERT INTO alexa_sonos_media_links VALUES(?,?,?,?,?,?,?)',
                    (digest, user['family'], queue, occurrence, item['track'], role, int(self.now()) + MEDIA_SECONDS))
            else:
                self.a.db.execute('UPDATE alexa_sonos_media_links SET expires=? WHERE digest=?',
                                  (int(self.now()) + MEDIA_SECONDS, digest))
            self.a.db.execute('UPDATE speaker_queues SET expires=? WHERE id=?', (int(self.now()) + QUEUE_SECONDS, queue))
        return self._url(grant, item['track'], role)

    def retained_url(self, user, queue, occurrence, role):
        """Trusted readback only: identify an issued URI without renewing it."""
        if role not in ('audio', 'artwork') or not isinstance(occurrence, str) or not TOKEN.fullmatch(occurrence):
            raise PermissionError('Invalid retained Sonos media item.')
        with self.a.lock:
            item, _ = self._owned(user, queue, occurrence, fresh=False, allow_expired=True)
            grant = self._grant(user['family'], queue, occurrence, item['track'], role)
            row = self.a.db.execute('''SELECT * FROM alexa_sonos_media_links
                WHERE family=? AND queue=? AND occurrence=? AND role=?''',
                (user['family'], queue, occurrence, role)).fetchone()
            if not row or row['track'] != item['track'] or row['digest'] != self.a.digest(grant):
                raise PermissionError('Invalid retained Sonos media item.')
        return self._url(grant, item['track'], role)

    def claims(self, token, tid, role, *, check_expiry=True, fresh=True):
        try:
            if (not isinstance(token, str) or not GRANT.fullmatch(token) or type(tid) is not int or tid <= 0
                    or role not in ('audio', 'artwork') or type(check_expiry) is not bool or type(fresh) is not bool):
                raise ValueError()
            with self.a.transaction():
                row = self.a.db.execute('''SELECT m.*,f.user_id FROM alexa_sonos_media_links m
                    JOIN native_families f ON f.id=m.family WHERE m.digest=?''', (self.a.digest(token),)).fetchone()
                if (not row or row['track'] != tid or row['role'] != role
                        or check_expiry and row['expires'] <= int(self.now())
                        or not hmac.compare_digest(token, self._grant(row['family'], row['queue'], row['occurrence'], tid, role))):
                    raise ValueError()
                user = {'id': row['user_id'], 'family': row['family']}
                item, details = self._owned(user, row['queue'], row['occurrence'], fresh=fresh,
                                            allow_expired=not check_expiry and not fresh)
                if item['track'] != tid:
                    raise ValueError()
                return dict(details, u=user['id'], f=user['family'], q=row['queue'],
                            i=row['occurrence'], t=tid, role=role)
        except (ValueError, TypeError, KeyError, UnicodeError, PermissionError):
            raise PermissionError('Invalid owned Sonos media link.') from None

    def stream_identity(self, token, tid, role, check_expiry=True):
        claims = self.claims(token, tid, role, check_expiry=check_expiry, fresh=True)
        return {'id': claims['u'], 'family': claims['f']}

    def renew(self, user, queue):
        with self.a.transaction():
            # Only a controller-authenticated fresh lease can recover an
            # expired paused queue. Public claims never take this branch.
            _, details = self._owned(user, queue, None, fresh=True, bind=True, allow_expired=True)
            self.a.db.execute('UPDATE speaker_queues SET expires=? WHERE id=?', (int(self.now()) + QUEUE_SECONDS, queue))
            rows = list(self.a.db.execute('SELECT * FROM alexa_sonos_media_links WHERE queue=? AND family=?',
                                         (queue, user['family'])))
            for row in rows:
                try:
                    item, _ = self._owned(user, queue, row['occurrence'], fresh=False)
                    if item['track'] != row['track']:
                        raise PermissionError()
                except (PermissionError, SpeakerQueueError):
                    self.a.db.execute('DELETE FROM alexa_sonos_media_links WHERE digest=?', (row['digest'],))
                    continue
                self.a.db.execute('UPDATE alexa_sonos_media_links SET expires=? WHERE digest=?',
                                  (int(self.now()) + MEDIA_SECONDS, row['digest']))
            return details
