"""Bounded native media preparation and session-family scoped capabilities."""
from contextlib import ExitStack, nullcontext
from .manifest_timings import ManifestTimings
from .catalog_lookup import observe_lookup
from .playback_work import PlaybackWorkBusy
from .work_deferrals import work_deferrals
from .render_cache import RenderBusy
import base64
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
import hmac
import json
import math
import os
from pathlib import Path
import threading
import time
from urllib.parse import urlencode
from app.errors import CatalogError
from .native_auth import NativeError


from .media_identity import source_revision, cache_source_revision
from .media_type import original_mime
from .native_library import track as track_metadata
from tinytag import TinyTag, TinyTagException


class NativeMedia:
    TTL = 3600
    DEFAULT_WINDOW = 4
    MAX_WINDOW = 64
    MAX_DURATION_JOBS = 4
    MAX_DURATIONS = 128

    def __init__(self, server, now=time.time):
        self.s, self.a, self.now = server, server.accounts, now
        self.lock = threading.Lock()
        diagnostic_directory = getattr(self.a, 'directory', None)
        self.timings = ManifestTimings(directory=Path(diagnostic_directory) / 'playback-diagnostics' if diagnostic_directory else None)
        self.slot = threading.BoundedSemaphore(1)
        self.pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix='native-prepare')
        self.current_slot = threading.BoundedSemaphore(1)
        self.current_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix='native-current')
        self.jobs = {}
        # Reading headers from a slow media mount must not block a manifest or
        # open dozens of files concurrently. Unknown duration is not coverage.
        self.duration_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix='native-duration')
        self.duration_jobs = {}
        self.durations = OrderedDict()

    def close(self):
        self.timings.close()
        self.pool.shutdown(wait=True, cancel_futures=True)
        self.current_pool.shutdown(wait=True, cancel_futures=True)
        self.duration_pool.shutdown(wait=True, cancel_futures=True)

    def queue_window(self, uid: int, device: str, epoch: int, count: int = DEFAULT_WINDOW) -> list:
        if type(count) is not int or not self.DEFAULT_WINDOW <= count <= self.MAX_WINDOW:
            raise NativeError(400, 'invalid_request', 'Choose a playback window between 4 and 64 items.')
        state = self.s.player.load(uid)
        listening = state.get('listening', {})
        if listening.get('owner') != device or listening.get('epoch') != epoch or not device:
            raise NativeError(409, 'output_changed', 'Playback belongs to another output.')
        return [tid for tid in [state.get('current')] + state.get('upcoming', [])[:count - 1] if tid is not None]

    def window(self, uid: int, device: str, epoch: int, count: int = DEFAULT_WINDOW) -> list:
        return list(dict.fromkeys(self.queue_window(uid, device, epoch, count)))

    def duration(self, filename, revision):
        """Return only parser-confirmed seconds; schedule bounded work on a miss.

        The representation revision includes inode, size, mtime and ctime. A
        failed parse is cached too, so malformed media cannot cause retry churn.
        No full-file decode, ffprobe subprocess or account data is involved.
        """
        with self.lock:
            if revision in self.durations:
                self.durations.move_to_end(revision)
                return self.durations[revision]
            if revision in self.duration_jobs or len(self.duration_jobs) >= self.MAX_DURATION_JOBS:
                return None

            def read():
                duration = None
                try:
                    value = TinyTag.get(filename, image=False, tags=False, duration=True).duration
                    if not isinstance(value, bool) and value is not None:
                        value = float(value)
                        if math.isfinite(value) and 0 < value <= 86400 and source_revision(filename) == revision:
                            duration = value
                except (OSError, TinyTagException, ValueError, TypeError, OverflowError):
                    pass
                finally:
                    with self.lock:
                        self.duration_jobs.pop(revision, None)
                        self.durations[revision] = duration
                        self.durations.move_to_end(revision)
                        while len(self.durations) > self.MAX_DURATIONS:
                            self.durations.popitem(last=False)

            try:
                self.duration_jobs[revision] = self.duration_pool.submit(read)
            except RuntimeError:
                # Shutdown races never make a media request fail.
                pass
            return None

    def family(self, uid: int, access: str):
        row = self.a.db.execute('''SELECT f.id,f.expires FROM native_access n
            JOIN native_families f ON f.id=n.family JOIN sessions s ON s.digest=f.anchor
            WHERE n.digest=? AND f.user_id=? AND s.expires>?''',
            (self.a.digest(access), uid, int(self.now()))).fetchone()
        if not row:
            raise NativeError(401, 'native_session_required', 'Sign in with a renewable native session.')
        return row

    @staticmethod
    def encode(value):
        return base64.urlsafe_b64encode(value).rstrip(b'=').decode('ascii')

    def grant(self, uid, family, expires, tid, device, epoch, profile, revision, window_count=DEFAULT_WINDOW, *, stable_revision=False):
        claims = {'v': 3 if stable_revision else 2, 'u': uid, 'f': family, 't': tid, 'd': device,
                  'e': epoch, 'p': profile, 'r': revision, 'x': expires}
        # Existing links retain their four-item scope. The client cannot widen
        # this bound through URL parameters: the extended bound is signed.
        if window_count != self.DEFAULT_WINDOW:
            claims['w'] = window_count
        body = self.encode(json.dumps(claims, sort_keys=True, separators=(',', ':')).encode())
        return body + '.' + self.encode(hmac.digest(self.s.stream_grants.key, body.encode(), 'sha256'))

    def identity(self, tid: int, q: dict, check_expiry: bool = True, file_stat=None) -> dict:
        try:
            for name in ('native_grant', 'device_id', 'owner_epoch', 'profile', 'level'):
                if len(q.get(name, [])) != 1: raise ValueError()
            token = q['native_grant'][0]
            if len(token) > 1800 or 'grant' in q: raise ValueError()
            body, signature = token.split('.')
            expected = self.encode(hmac.digest(self.s.stream_grants.key, body.encode('ascii'), 'sha256'))
            if not hmac.compare_digest(signature, expected): raise ValueError()
            c = json.loads(base64.b64decode(body + '=' * (-len(body) % 4), altchars=b'-_', validate=True))
            if type(c['v']) is not int or c['v'] not in (2, 3) or c['t'] != tid or c['d'] != q['device_id'][0] or str(c['e']) != q['owner_epoch'][0]: raise ValueError()
            if c['p'] != q['profile'][0] or q['level'][0] != 'off': raise ValueError()
            if check_expiry and self.now() >= c['x']: raise ValueError()
            with self.a.lock:
                row = self.a.db.execute('''SELECT f.id FROM native_families f
                    JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
                    WHERE f.id=? AND f.user_id=? AND s.expires>? AND u.approved=1
                    AND u.frozen=0 AND u.deleted_at=0''', (c['f'], c['u'], int(self.now()))).fetchone()
                window = self.queue_window(c['u'], c['d'], c['e'], c.get('w', self.DEFAULT_WINDOW))
                if not row or tid not in window: raise ValueError()
            work = getattr(self.s, 'playback_work', None)
            with work.admit('media' if window[0] == tid else 'background', c['u']) if work and check_expiry else nullcontext():
                _, filename = self.s.library.music._track_file(tid)
                revision = cache_source_revision if c['v'] == 3 else source_revision
                if revision(filename, file_stat) != c['r']: raise ValueError()
            return {'id': c['u']}
        except (ValueError, TypeError, KeyError, UnicodeError, AttributeError, OverflowError, OSError, NativeError, CatalogError):
            raise PermissionError('Native playback link expired or is no longer authorized.') from None

    def prepare(self, filename: str, profile: str, retry: bool = False, current: bool = False, account=None) -> str:
        target = self.s.render_cache.target(filename, profile, 0)
        if target.is_file(): return 'ready'
        key = str(target)
        with self.lock:
            previous = self.jobs.get(key)
            busy = False
            if previous:
                if not previous['future'].done(): return 'preparing'
                error = previous['future'].exception()
                busy = isinstance(error, (RenderBusy, PlaybackWorkBusy))
                if error is not None and not busy:
                    if previous['attempts'] >= 3 and not retry: return 'failed'
                    if not retry and self.now() - previous['completed'] < 30: return 'retrying'
            slot, pool = (self.current_slot, self.current_pool) if current else (self.slot, self.pool)
            if not slot.acquire(blocking=False): return 'queued'
            # No unbounded executor queue or retained task history.
            for old in list(self.jobs):
                if len(self.jobs) < 128: break
                if self.jobs[old]['future'].done(): del self.jobs[old]
            job = {'future': None, 'completed': None, 'attempts': 1 if retry or not previous or previous['future'].exception() is None else previous['attempts'] if busy else previous['attempts'] + 1}
            def work():
                try:
                    gate = getattr(self.s, 'playback_work', None)
                    with gate.admit('media' if current else 'background', account) if gate else nullcontext():
                        # Both lanes still share the existing global transcode cap.
                        # A rendition already running for this key is coalesced above.
                        self.s.render_cache.render(filename, profile, 0, self.s.transcodes)
                except PlaybackWorkBusy as exc:
                    # This job runs after the manifest response; distinguish a
                    # deferred rendition from an HTTP 503 without logging files.
                    work_deferrals.record('POST', '/api/v1/native/playback/manifest',
                                          'media' if current else 'background', exc, operation='rendition')
                    raise
                finally:
                    job['completed'] = self.now()
                    slot.release()
            try:
                future = pool.submit(work)
            except RuntimeError:
                slot.release()
                return 'retrying'
            job['future'] = future
            self.jobs[key] = job
            return 'preparing'

    def manifest(self, uid: int, access: str, data: dict) -> dict:
        work = getattr(self.s, 'playback_work', None)
        queue_ms = getattr(work.local, 'queue_ms', 0) if work else 0
        with self.timings.request(data.get('current_only') is True, queue_ms) as trace, ExitStack() as admission:
            return self._manifest(uid, access, data, trace, admission)

    def _manifest(self, uid: int, access: str, data: dict, trace, admission) -> dict:
        device, epoch = data.get('device_id'), data.get('owner_epoch')
        profile = data.get('profile', 'original')
        window_count = data.get('window_count', self.DEFAULT_WINDOW)
        current_only = data.get('current_only', False)
        stable_revision = data.get('stable_source_revisions', False)
        if type(stable_revision) is not bool:
            raise NativeError(400, 'invalid_request', 'Provide a Boolean source revision hint.')
        if type(current_only) is not bool:
            raise NativeError(400, 'invalid_request', 'Provide a Boolean current-only hint.')
        if not isinstance(device, str) or type(epoch) is not int or profile not in ('original', 'aac', 'mp3'):
            raise NativeError(400, 'invalid_request', 'Provide the output device, epoch and a supported profile.')
        if data.get('level', 'off') != 'off':
            raise NativeError(400, 'unsupported_profile', 'Native preparation currently supports leveling off.')
        with self.a.transaction():
            family = self.family(uid, access)
            queue_ids = self.queue_window(uid, device, epoch, window_count)
            trace.mark('admission')
            work = getattr(self.s, 'playback_work', None)
            if work: admission.enter_context(work.admit('media' if current_only else 'background', uid))
            trace.mark('queue')
            if current_only:
                # Do not widen a startup grant merely because a caller also
                # supplied a large speculative-cache window.
                window_count = self.DEFAULT_WINDOW
            state = self.s.player.load(uid)
            if not current_only and state.get('channel') and state.get('current') is not None and len(queue_ids) < window_count:
                try:
                    self.s.player.extend_channel(state, window_count - 1)
                except CatalogError:
                    # Additional lookahead is optional. A catalog refresh must
                    # not invalidate the already reserved queue or its grants.
                    pass
                else:
                    if state['upcoming'] != queue_ids[1:]:
                        # Appending future channel choices preserves revision,
                        # intent and the existing prefix. A cached Next already
                        # prepared against that prefix must remain valid.
                        self.s.player.save(uid, state)
                        queue_ids = self.queue_window(uid, device, epoch, window_count)
            # Initial media readiness must not wait for optional channel choices
            # or filesystem/header reads of future assets on a slow mount.
            # Keep the existing grant/owner checks; this response proves only
            # the current position, not an expanded cached-transition window.
            if current_only:
                queue_ids = queue_ids[:1]
            ids = list(dict.fromkeys(queue_ids))
            queue_revision = state.get('listening', {}).get('revision', 0)
        expires = min(int(self.now()) + self.TTL, family['expires'])
        items = []
        for tid in ids:
            if tid is None: continue
            try:
                trace.mark('lookup')
                with observe_lookup(trace.mark_lookup):
                    row, filename = self.s.library.music._track_file(tid)
                trace.mark('revision')
                file_stat = os.stat(filename)
                legacy_revision = source_revision(filename, file_stat)
                revision = cache_source_revision(filename, file_stat) if stable_revision else legacy_revision
                trace.mark('mime')
                mime = original_mime(filename, row['mime_type']) if profile == 'original' else 'audio/mp4' if profile == 'aac' else 'audio/mpeg'
                trace.mark('prepare')
                state = 'ready' if profile == 'original' else self.prepare(filename, profile, data.get('retry') is True, current=current_only, account=uid)
                target = filename if profile == 'original' else self.s.render_cache.target(filename, profile, 0)
                trace.mark('size')
                size = os.stat(target).st_size if state == 'ready' else None
                if size is not None and size <= 0: raise ValueError('Empty audio')
                url = None
                if state == 'ready':
                    trace.mark('grant')
                    token = self.grant(uid, family['id'], expires, tid, device, epoch, profile, revision, window_count,
                                       stable_revision=stable_revision)
                    url = '/api/v1/stream/' + str(tid) + '?' + urlencode({'native_grant': token,
                        'device_id': device, 'owner_epoch': epoch, 'profile': profile, 'level': 'off'})
                trace.mark('duration')
                duration = self.duration(filename, legacy_revision)
                trace.mark('metadata')
                items.append({'track_id': tid, 'source_revision': revision, 'profile': profile,
                    'state': state, 'duration_seconds': duration, 'mime_type': mime, 'size_bytes': size, 'url': url,
                    'url_expires': expires if url else None, 'range_supported': True,
                    'track': track_metadata({**dict(row), 'id': tid, 'artwork': '/api/v1/artwork/' + str(tid)})})
                if stable_revision:
                    # A current legacy fingerprint allows a new client to retain
                    # an exactly matching completed cache during migration.
                    items[-1]['legacy_source_revision'] = legacy_revision
            except (OSError, ValueError, CatalogError):
                items.append({'track_id': tid, 'state': 'unavailable', 'source_revision': None,
                    'profile': profile, 'duration_seconds': None, 'mime_type': None, 'size_bytes': None,
                    'url': None, 'url_expires': None, 'range_supported': False})
        return {'device_id': device, 'owner_epoch': epoch, 'queue_revision': queue_revision, 'items': items,
                'retry_after_seconds': 2, 'window_count': window_count, 'queue_track_ids': queue_ids}
