"""Bounded, identifier-free evidence for server work-admission deferrals."""
from collections import deque
from datetime import datetime, timezone
import logging
import threading
import time
from urllib.parse import urlsplit

# Closed route names. Dynamic routes below replace every identifier and grant.
FIXED_ENDPOINTS = frozenset("""
    /api/v1/account/delete /api/v1/admin/acquisition /api/v1/admin/approve /api/v1/admin/audiobooks
    /api/v1/admin/branding /api/v1/admin/connections /api/v1/admin/library/folders
    /api/v1/admin/locations /api/v1/admin/metadata /api/v1/admin/overview /api/v1/admin/requests
    /api/v1/admin/summary /api/v1/admin/users /api/v1/albums /api/v1/apple-music
    /api/v1/apple-music/token /api/v1/artists /api/v1/audiobooks /api/v1/audiobooks/authors
    /api/v1/audiobooks/bookmark /api/v1/audiobooks/continue /api/v1/audiobooks/download
    /api/v1/audiobooks/library /api/v1/audiobooks/offline-progress /api/v1/audiobooks/play
    /api/v1/audiobooks/preferences /api/v1/audiobooks/progress /api/v1/audiobooks/queue
    /api/v1/audiobooks/remote-media /api/v1/audiobooks/remote-owner /api/v1/audiobooks/series
    /api/v1/audiobooks/state /api/v1/audiobooks/status /api/v1/auth/login /api/v1/auth/logout
    /api/v1/auth/recover /api/v1/auth/recovery-check /api/v1/auth/recovery-link /api/v1/auth/register
    /api/v1/auth/setup /api/v1/auth/token /api/v1/branding /api/v1/branding/icon /api/v1/browse
    /api/v1/browse/charts /api/v1/browse/request /api/v1/catalog /api/v1/collections /api/v1/discover
    /api/v1/discover/album /api/v1/discover/artist-albums /api/v1/discover/explore /api/v1/favorites
    /api/v1/history /api/v1/home /api/v1/integrations/edgewatch /api/v1/listening
    /api/v1/listening/events /api/v1/me /api/v1/native/account/email /api/v1/native/capabilities
    /api/v1/native/catalog /api/v1/native/favorites /api/v1/native/library /api/v1/native/library/detail
    /api/v1/native/live-activity /api/v1/native/local-presence /api/v1/native/playback
    /api/v1/native/playback/manifest /api/v1/native/playback/queue /api/v1/native/playlists
    /api/v1/native/refresh /api/v1/native/remote-media /api/v1/native/remote-media/discovery
    /api/v1/native/remote-media/extension /api/v1/native/server-proof /api/v1/native/sessions
    /api/v1/notifications /api/v1/notifications/dismiss /api/v1/notifications/read /api/v1/parties
    /api/v1/parties/guest-wifi /api/v1/player /api/v1/player/diagnostics /api/v1/playlists
    /api/v1/profile /api/v1/profile/refresh /api/v1/profile/sharing /api/v1/profile/stats
    /api/v1/radio/seed /api/v1/request-markers /api/v1/request-notifications
    /api/v1/request-notifications/read /api/v1/requests /api/v1/search /api/v1/search/history
    /api/v1/setup /api/v1/sound /api/v1/spotify /api/v1/spotify/callback /api/v1/spotify/player
    /api/v1/spotify/playlists /api/v1/spotify/token /api/v1/stations
""".split())
DYNAMIC_ENDPOINTS = (
    ('/api/v1/audiobooks/stream/', '/api/v1/audiobooks/stream/:grant/:part'),
    ('/api/v1/stream/', '/api/v1/stream/:id'),
    ('/api/v1/artwork/', '/api/v1/artwork/:id'),
    ('/api/v1/artist-artwork/', '/api/v1/artist-artwork/:id'),
    ('/api/v1/catalog-artwork/', '/api/v1/catalog-artwork/:id'),
    ('/api/v1/avatar/', '/api/v1/avatar/:id'),
    ('/api/v1/tracks/', '/api/v1/tracks/:id'),
    ('/api/v1/albums/', '/api/v1/albums/:id'),
    ('/api/v1/artists/', '/api/v1/artists/:id'),
    ('/api/v1/playlists/', '/api/v1/playlists/:id'),
    ('/api/v1/sound/', '/api/v1/sound/:id'),
    ('/api/v1/technical/', '/api/v1/technical/:id'),
    ('/api/v1/radio/resolve/', '/api/v1/radio/resolve/:kind/:id/:request'),
    ('/api/v1/radio/', '/api/v1/radio/:kind/:id'),
)
REASONS = frozenset(('global_classified', 'global_background', 'global_metadata',
                     'account_classified', 'account_supporting', 'account_background',
                     'account_metadata'))


def endpoint_name(path):
    path = urlsplit(path).path
    if path in FIXED_ENDPOINTS: return path
    for prefix, label in DYNAMIC_ENDPOINTS:
        if path.startswith(prefix): return label
    return 'other'


class WorkDeferralLog:
    def __init__(self, clock=time.monotonic, wall=time.time, emit=None):
        self.clock, self.wall = clock, wall
        self.emit = emit or logging.getLogger(__name__).warning
        self.lock = threading.Lock()
        self.recent = deque(maxlen=60)
        self.suppressed = 0

    def record(self, method, path, request_class, refusal, operation='http'):
        # Logging is best effort and cannot change admission or its HTTP reply.
        try:
            now = self.clock()
            with self.lock:
                while self.recent and now - self.recent[0] >= 60: self.recent.popleft()
                if len(self.recent) >= 60:
                    self.suppressed = min(1_000_000_000, self.suppressed + 1)
                    return
                self.recent.append(now)
                suppressed, self.suppressed = self.suppressed, 0
            operation = 'rendition' if operation == 'rendition' else 'http'
            method = method if method in {'GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS'} else 'other'
            request_class = request_class if request_class in {'media', 'background', 'metadata', 'events'} else 'control'
            reason = refusal.reason if refusal.reason in REASONS else 'unknown'
            active = refusal.active if type(refusal.active) is int and 0 <= refusal.active <= 1_000_000 else -1
            limit = refusal.limit if type(refusal.limit) is int and 0 <= refusal.limit <= 1_000_000 else -1
            at = datetime.fromtimestamp(self.wall(), timezone.utc).isoformat(timespec='milliseconds')
            status, retry_after = ('503', '1') if operation == 'http' else ('deferred', 'none')
            self.emit('work-deferred at=%s method=%s endpoint=%s request_class=%s operation=%s reason=%s active=%s limit=%s status=%s retry_after=%s suppressed=%s',
                      at, method, endpoint_name(path), request_class, operation, reason, active, limit,
                      status, retry_after, suppressed)
        except Exception:
            pass


work_deferrals = WorkDeferralLog()
