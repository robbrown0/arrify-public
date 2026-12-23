"""Household-scoped Sonos media links, independent of Alexa and phone queues."""
import base64
from collections import OrderedDict, deque
from concurrent.futures import Future
from contextlib import closing
import hmac
import json
import logging
import math
from pathlib import Path
import secrets
import sqlite3
import threading
import time
from urllib.parse import urlencode
from .release_year import display_title
from .sonos_auth import SECRET, SonosAuthError

LOG = logging.getLogger(__name__)

MEDIA_SECONDS = 2 * 86400
MAX_LINKS = 8192
# Programmed radio retains up to 128 previous occurrences plus the requested
# occurrence and a maximum 32-item lookahead. Never scan the entire catalog.
MAX_DURATION_TRACKS = 161
MAX_DURATION_READS = 16
MAX_DURATION_FAILURES = 128
DURATION_WAIT_SECONDS = .15
MAX_DURATION_WAIT_SECONDS = .75
START_DURATION_WAIT_SECONDS = 3
DURATION_FAILURE_SECONDS = 30


class SonosMedia:
    def __init__(self, server, auth):
        self.s, self.a, self.auth = server, server.accounts, auth
        self.duration_lock = threading.Condition(threading.RLock())
        self.duration_reads, self.duration_queue = {}, deque()
        self.duration_failures = OrderedDict()
        self.duration_thread, self.duration_closed = None, False
        self.duration_active, self.duration_priority_thread = None, None
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS sonos_media_links(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                track INTEGER NOT NULL, role TEXT NOT NULL, playback TEXT NOT NULL, expires INTEGER NOT NULL, digest TEXT UNIQUE NOT NULL,
                UNIQUE(family,track,role,playback))''')

    def cached_durations(self, tids):
        """Read only committed, current-file cache rows; never touch audio files.

        The optional in-memory snapshot is nonblocking. Committed SQLite rows
        remain readable while another thread owns the catalog's Python lock;
        the separate connection never borrows that writer's pending batch.
        """
        return self._duration_snapshot(tids)[0]

    def _duration_snapshot(self, tids):
        if (not isinstance(tids, (list, tuple)) or len(tids) > MAX_DURATION_TRACKS
                or any(type(tid) is not int or tid <= 0 for tid in tids)):
            raise ValueError('Choose a bounded Sonos duration snapshot.')
        tids = list(dict.fromkeys(tids))
        if not tids:
            return {}, {}
        library = self.s.library
        durations, revisions = {}, {}
        if library.index_lock.acquire(blocking=False):
            try:
                for tid in tids:
                    duration = library.tracks.get(tid, {}).get('duration')
                    if self.duration(duration):
                        durations[tid] = max(1, round(duration))
            finally:
                library.index_lock.release()
        music = getattr(library, 'music', None)
        path = getattr(music, 'database_path', None)
        if not isinstance(path, (str, Path)) or not Path(path).is_absolute():
            return durations, revisions
        try:
            with closing(sqlite3.connect(Path(path).as_uri() + '?mode=ro', uri=True,
                    timeout=0, isolation_level=None)) as reader:
                reader.execute('PRAGMA trusted_schema=OFF')
                rows = reader.execute('''SELECT t.id,t.modified_ns,d.payload FROM tracks t
                    LEFT JOIN arrify_audio_details d ON d.track_id=t.id AND t.modified_ns=d.modified_ns
                    WHERE t.available=1 AND t.id IN (''' + ','.join('?' for _ in tids) + ')', tids).fetchall()
        except (sqlite3.DatabaseError, OSError):
            return durations, revisions
        for tid, revision, raw in rows:
            revisions[tid] = revision
            if not isinstance(raw, str) or len(raw) > 16384:
                continue
            try:
                details = json.loads(raw)
            except (ValueError, TypeError, RecursionError):
                continue
            duration = details.get('duration') if isinstance(details, dict) else None
            if self.duration(duration):
                durations[tid] = max(1, round(duration))
        return durations, revisions

    def _duration_finished(self, key, future):
        with self.duration_lock:
            if self.duration_reads.get(key) is future:
                self.duration_reads.pop(key)
            if not future.cancelled():
                try:
                    details = future.result()
                    valid = isinstance(details, dict) and self.duration(details.get('duration'))
                except BaseException:
                    valid = False
                if not valid:
                    self.duration_failures[key] = time.monotonic() + DURATION_FAILURE_SECONDS
                    self.duration_failures.move_to_end(key)
                    while len(self.duration_failures) > MAX_DURATION_FAILURES:
                        self.duration_failures.popitem(last=False)
            self.duration_lock.notify_all()

    def _duration_worker(self):
        while True:
            with self.duration_lock:
                while not self.duration_queue and not self.duration_closed:
                    self.duration_lock.wait()
                if self.duration_closed:
                    return
                key, future, reader = self.duration_queue.popleft()
                if not future.set_running_or_notify_cancel():
                    continue
                self.duration_active = key
            self._duration_read(key, future, reader)
            with self.duration_lock:
                self.duration_active = None

    def _duration_read(self, key, future, reader):
        # Duration-only content reading avoids unrelated quality work and its
        # global catalog/index locks. The ordinary reader remains a fallback
        # for library adapters without a revision-aware local audio catalog.
        started, source = time.monotonic(), 'content'
        try:
            try:
                from .sonos_duration import recover
                details = recover(self.s.library, key[0], key[1], self.duration)
            except Exception:
                details = {}
            if not isinstance(details, dict) or not self.duration(details.get('duration')):
                source = 'library'
                details = reader(key[0])
            future.set_result(details)
        except BaseException as error:
            future.set_exception(error)
        finally:
            queued = started - getattr(future, '_sonos_queued_at', started)
            elapsed = time.monotonic() - started
            if queued > .5 or elapsed > .5:
                LOG.warning('Sonos duration preparation: track=%d queued_ms=%d read_ms=%d source=%s',
                            key[0], round(queued * 1000), round(elapsed * 1000), source)

    def _priority_duration_read(self, entry):
        key, future, reader = entry
        if future.set_running_or_notify_cancel():
            self._duration_read(key, future, reader)

    def warm_durations(self, tids, *, wait_seconds=DURATION_WAIT_SECONDS):
        """Warm a bounded selected window, prioritizing its first recording.

        Only the first recording may consume the bounded wait; lookahead runs
        asynchronously. Returned values always come from a fresh committed
        cache snapshot, never directly from an unversioned worker result.
        """
        if (type(wait_seconds) not in (int, float) or wait_seconds < 0
                or (type(wait_seconds) is float and not math.isfinite(wait_seconds))):
            raise ValueError('Choose a bounded Sonos duration wait.')
        deadline = time.monotonic() + min(wait_seconds, MAX_DURATION_WAIT_SECONDS)
        durations, revisions = self._duration_snapshot(tids)
        tids = list(dict.fromkeys(tids))
        reader = getattr(self.s.library, 'technical', None)
        locks = (self.a.lock, self.s.library.index_lock, getattr(getattr(self.s.library, 'music', None), 'lock', None))
        if (not callable(reader) or any(getattr(lock, '_is_owned', lambda: False)() for lock in locks)):
            return durations
        first = None
        with self.duration_lock:
            if self.duration_closed:
                return durations
            now = time.monotonic()
            for key, expires in list(self.duration_failures.items()):
                if expires <= now:
                    self.duration_failures.pop(key)
            for index, tid in enumerate(tids):
                if tid in durations or tid not in revisions:
                    continue
                key = (tid, revisions[tid])
                if key in self.duration_failures:
                    continue
                future = self.duration_reads.get(key)
                if index == 0 and future is not None:
                    queued = next((row for row in self.duration_queue if row[0] == key), None)
                    if queued:
                        self.duration_queue.remove(queued)
                        self.duration_queue.appendleft(queued)
                if future is None:
                    if index == 0 and len(self.duration_reads) >= MAX_DURATION_READS and self.duration_queue:
                        _, dropped, _ = self.duration_queue.pop()
                        dropped.cancel()
                    if len(self.duration_reads) >= MAX_DURATION_READS:
                        continue
                    future = Future()
                    future._sonos_queued_at = time.monotonic()
                    self.duration_reads[key] = future
                    future.add_done_callback(lambda done, key=key: self._duration_finished(key, done))
                    entry = (key, future, reader)
                    self.duration_queue.appendleft(entry) if index == 0 else self.duration_queue.append(entry)
                if index == 0:
                    first = future
            if self.duration_queue and self.duration_thread is None:
                self.duration_thread = threading.Thread(target=self._duration_worker, name='sonos-duration', daemon=True)
                try:
                    self.duration_thread.start()
                except (RuntimeError, OSError):
                    self.duration_closed, self.duration_thread = True, None
                    while self.duration_queue:
                        self.duration_queue.popleft()[1].cancel()
            # A current song must not sit behind an already-running lookahead
            # read. One extra reader is reserved for a caller awaiting its first
            # item; it shares the same global 16-job cap and deduplicated future.
            if (first is not None and wait_seconds > 0 and self.duration_active is not None
                    and (self.duration_priority_thread is None or not self.duration_priority_thread.is_alive())):
                entry = next((row for row in self.duration_queue if row[1] is first), None)
                if entry is not None:
                    self.duration_queue.remove(entry)
                    worker = threading.Thread(target=self._priority_duration_read, args=(entry,),
                                              name='sonos-current-duration', daemon=True)
                    try:
                        worker.start()
                        self.duration_priority_thread = worker
                    except (RuntimeError, OSError):
                        self.duration_queue.appendleft(entry)
            self.duration_lock.notify_all()
        if first is not None and time.monotonic() < deadline:
            try:
                first.result(timeout=max(0, deadline - time.monotonic()))
            except Exception:
                pass
            return self.cached_durations(tids)
        return durations

    def prepare_start_duration(self, tid):
        """Keep one user-initiated start pending through a bounded cold read.

        Sonos may fail a user operation immediately on 503 even when background
        requests honor Retry-After. Reuse the same worker and revision-aware
        cache; never retry a player control or choose another recording.
        Ordinary warming retains its .75-second per-call ceiling.
        """
        deadline = time.monotonic() + START_DURATION_WAIT_SECONDS
        durations = {}
        for _ in range(4):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            durations = self.warm_durations([tid], wait_seconds=min(MAX_DURATION_WAIT_SECONDS, remaining))
            if tid in durations:
                break
        return durations

    def close(self):
        """Drain the active read before the owning Library/catalog is closed."""
        with self.duration_lock:
            self.duration_closed = True
            while self.duration_queue:
                self.duration_queue.popleft()[1].cancel()
            worker = self.duration_thread
            priority = self.duration_priority_thread
            self.duration_lock.notify_all()
        if worker is not None and worker is not threading.current_thread():
            worker.join()
        if priority is not None and priority is not threading.current_thread():
            priority.join()

    def metadata(self, tid, *, technical=False, durations=None, title_limit=200):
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
        result = {'title': display_title(row, max_length=title_limit) or 'Unknown song',
                  'artist': str(row.get('artist') or 'Unknown artist')[:200],
                  'album': str(row.get('album') or '')[:200]}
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
