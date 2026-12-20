"""Household-scoped Sonos media links, independent of Alexa and phone queues."""
import base64
from contextlib import closing
import hmac
import json
import math
from pathlib import Path
import secrets
import sqlite3
from urllib.parse import urlencode
from .sonos_auth import SECRET, SonosAuthError

MEDIA_SECONDS = 2 * 86400
MAX_LINKS = 8192
# Programmed radio retains up to 128 previous occurrences plus the requested
# occurrence and a maximum 32-item lookahead. Never scan the entire catalog.
MAX_DURATION_TRACKS = 161


class SonosMedia:
    def __init__(self, server, auth):
        self.s, self.a, self.auth = server, server.accounts, auth
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS sonos_media_links(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                track INTEGER NOT NULL, role TEXT NOT NULL, playback TEXT NOT NULL, expires INTEGER NOT NULL, digest TEXT UNIQUE NOT NULL,
                UNIQUE(family,track,role,playback))''')

    def cached_durations(self, tids):
        """Read only committed, current-file cache rows; never touch audio files.

        Both Python locks are nonblocking and the separate read-only SQLite
        connection has no busy wait. A busy/missing/invalid cache remains unknown
        rather than delaying a window or borrowing an unfinished writer batch.
        """
        if (not isinstance(tids, (list, tuple)) or len(tids) > MAX_DURATION_TRACKS
                or any(type(tid) is not int or tid <= 0 for tid in tids)):
            raise ValueError('Choose a bounded Sonos duration snapshot.')
        tids = list(dict.fromkeys(tids))
        if not tids:
            return {}
        library = self.s.library
        durations = {}
        if not library.index_lock.acquire(blocking=False):
            return durations
        try:
            for tid in tids:
                duration = library.tracks.get(tid, {}).get('duration')
                if self.duration(duration):
                    durations[tid] = max(1, round(duration))
        finally:
            library.index_lock.release()
        music = getattr(library, 'music', None)
        lock, path = getattr(music, 'lock', None), getattr(music, 'database_path', None)
        if not lock or not isinstance(path, (str, Path)) or not Path(path).is_absolute():
            return durations
        if not lock.acquire(blocking=False):
            return durations
        try:
            with closing(sqlite3.connect(Path(path).as_uri() + '?mode=ro', uri=True,
                    timeout=0, isolation_level=None)) as reader:
                reader.execute('PRAGMA trusted_schema=OFF')
                rows = reader.execute('''SELECT d.track_id,d.payload FROM arrify_audio_details d
                    JOIN tracks t ON t.id=d.track_id AND t.modified_ns=d.modified_ns
                    WHERE t.available=1 AND t.id IN (''' + ','.join('?' for _ in tids) + ')', tids).fetchall()
        except (sqlite3.DatabaseError, OSError):
            return durations
        finally:
            lock.release()
        for tid, raw in rows:
            if not isinstance(raw, str) or len(raw) > 16384:
                continue
            try:
                details = json.loads(raw)
            except (ValueError, TypeError, RecursionError):
                continue
            duration = details.get('duration') if isinstance(details, dict) else None
            if self.duration(duration):
                durations[tid] = max(1, round(duration))
        return durations

    def metadata(self, tid, *, technical=False, durations=None):
        with self.s.library.index_lock:
            source = self.s.library.tracks.get(tid)
            if source is None:
                raise LookupError('Song no longer available.')
            row = dict(source)
        # A supplied window snapshot must also describe its queueVersion. Do
        # not independently reread a cache that may warm halfway through it.
        duration = row.get('duration') if durations is None else durations.get(tid)
        if durations is None and not self.duration(duration):
            duration = self.cached_durations([tid]).get(tid)
        if technical and not self.duration(duration):
            reader = getattr(self.s.library, 'technical', None)
            if reader:
                # File/tag work happens after releasing the library/account
                # locks and only for the item requested for actual playback.
                try:
                    duration = reader(tid).get('duration')
                except (OSError, ValueError, KeyError):
                    duration = None
        result = {key: str(row.get(key) or default)[:200] for key, default in
                  (('title', 'Unknown song'), ('artist', 'Unknown artist'), ('album', ''))}
        result.update(id=tid, artist_id=row.get('artist_id'), album_id=row.get('album_id'))
        if self.duration(duration):
            result['duration'] = max(1, round(duration))
        return result

    @staticmethod
    def duration(value):
        return type(value) in (int, float) and 0 < value <= 86400 and math.isfinite(value)

    def media_url(self, user, tid, role, playback='artwork'):
        if role not in ('audio', 'artwork') or type(tid) is not int or tid <= 0:
            raise ValueError('Invalid Sonos media item.')
        if not isinstance(playback, str) or not 1 <= len(playback) <= 1024:
            raise ValueError('Invalid Sonos playback reference.')
        playback = self.a.digest(playback)
        with self.a.transaction():
            if not self.auth.family_valid(user['id'], user['family']):
                raise SonosAuthError()
            self.a.db.execute('''DELETE FROM sonos_media_links WHERE expires<=?
                AND NOT(family=? AND track=? AND role=? AND playback=?)''',
                (int(self.auth.now()), user['family'], tid, role, playback))
            row = self.a.db.execute('SELECT * FROM sonos_media_links WHERE family=? AND track=? AND role=? AND playback=?',
                                   (user['family'], tid, role, playback)).fetchone()
            if not row:
                count = self.a.db.execute('SELECT count(*) FROM sonos_media_links WHERE family=?',
                                         (user['family'],)).fetchone()[0]
                if count >= MAX_LINKS:
                    raise ValueError('Too many pending Sonos media items.')
                ident, expires = secrets.token_hex(16), int(self.auth.now()) + MEDIA_SECONDS
                grant = self.sign(ident, user['family'], tid, role)
                self.a.db.execute('INSERT INTO sonos_media_links VALUES(?,?,?,?,?,?,?)',
                                  (ident, user['family'], tid, role, playback, expires, self.a.digest(grant)))
            else:
                ident = row['id']
                self.a.db.execute('UPDATE sonos_media_links SET expires=? WHERE id=?',
                                  (int(self.auth.now()) + MEDIA_SECONDS, ident))
        grant = self.sign(ident, user['family'], tid, role)
        return (self.auth.origin + '/api/v1/sonos/' + role + '/' + str(tid) + ('.mp3' if role == 'audio' else '')
                + '?' + urlencode({'grant': grant}))

    def sign(self, ident, family, tid, role):
        # A compact opaque grant keeps artwork URLs suitable for SMAPI. The
        # durable lookup stores its digest; no account credential is in the URL.
        # Expiry is enforced by the live grant row. An authenticated getMediaURI
        # renews that expiry without changing the URI during seek/recovery.
        body = 'arrify-sonos-media-v1:' + ':'.join(map(str, (ident, family, tid, role)))
        return base64.urlsafe_b64encode(hmac.digest(self.s.stream_grants.key, body.encode(), 'sha256')).decode().rstrip('=')

    def stream_identity(self, token, tid, role, check_expiry=True):
        if (not isinstance(token, str) or not SECRET.fullmatch(token) or type(tid) is not int
                or role not in ('audio', 'artwork')):
            raise PermissionError('Invalid Sonos media link.')
        with self.a.lock:
            row = self.a.db.execute('''SELECT m.*,f.user_id FROM sonos_media_links m
                JOIN native_families f ON f.id=m.family WHERE m.digest=?''', (self.a.digest(token),)).fetchone()
            if (not row or row['track'] != tid or row['role'] != role
                    or (check_expiry and row['expires'] <= int(self.auth.now()))
                    or not self.auth.family_valid(row['user_id'], row['family'])):
                raise PermissionError('Invalid Sonos media link.')
            return {'id': row['user_id'], 'family': row['family']}
