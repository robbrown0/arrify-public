"""Small inline covers for Live Activities, including updates while iOS sleeps."""
import base64
from collections import OrderedDict
import subprocess
import threading
import time
from .errors import CatalogError
from .artwork_local import ArtworkError
from .artwork_reads import ArtworkReads


class ActivityArtwork:
    _workers = None
    _workers_lock = threading.Lock()

    def __init__(self, catalog, now=time.monotonic):
        self.catalog = catalog
        self.cache = OrderedDict()
        self.ready = OrderedDict()
        self.lock = threading.Lock()
        self.now = now

    @classmethod
    def _renderer(cls):
        # One bounded daemon pool for the process. A stalled NAS must neither
        # accumulate workers nor delay shutdown or account/playback requests.
        with cls._workers_lock:
            if cls._workers is None:
                cls._workers = ArtworkReads(workers=2, capacity=4, timeout=0)
            return cls._workers

    def cached(self, track_id):
        """Return decoration immediately; all version/NAS/ffmpeg work is deferred.

        Safe to call while the authoritative account snapshot is locked. A miss
        returns no artwork; later reads/push ticks pick up the completed cover.
        """
        if not self.catalog or not track_id:
            return None
        with self.lock:
            previous = self.ready.get(track_id)
            if previous is not None:
                self.ready.move_to_end(track_id)
                if self.now() < previous[1]:
                    return previous[0]
        def render():
            try:
                value = self.get(track_id)
            except Exception:
                # Decoration is optional even if a catalog implementation
                # fails unexpectedly. Keep the failure off command threads.
                value = None
            with self.lock:
                # Recheck versions in the worker at most once per 30 seconds,
                # including failed/missing covers. No filesystem lookup on hits.
                self.ready[track_id] = (value, self.now() + 30)
                self.ready.move_to_end(track_id)
                while len(self.ready) > 64:
                    self.ready.popitem(last=False)
            return value
        try:
            self._renderer().read((self, track_id), render, None)
        except Exception:
            # A failed optional worker must not fail the locked state request.
            pass
        return previous[0] if previous is not None else None

    def get(self, track_id):
        if not self.catalog or not track_id:
            return None
        try:
            key = (track_id, self.catalog.artwork_version(track_id))
            with self.lock:
                if key in self.cache:
                    self.cache.move_to_end(key)
                    return self.cache[key]
            mime, data, source = self.catalog.artwork(track_id)
            result = None
            if source != 'fallback' and mime in ('image/jpeg', 'image/png', 'image/webp', 'image/gif') and len(data) <= 5 * 1024 * 1024:
                for size in (44, 32, 24):
                    image = subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-threads', '1',
                        '-protocol_whitelist', 'pipe', '-i', 'pipe:0', '-frames:v', '1',
                        '-vf', f'scale={size}:{size}', '-threads', '1', '-q:v', '8',
                        '-f', 'image2pipe', '-vcodec', 'mjpeg', 'pipe:1'], input=data,
                        capture_output=True, check=True, timeout=3).stdout
                    if image.startswith(b'\xff\xd8') and len(image) <= 1400:
                        result = base64.b64encode(image).decode('ascii'); break
            with self.lock:
                self.cache[key] = result
                while len(self.cache) > 64:
                    self.cache.popitem(last=False)
            return result
        except (OSError, ValueError, KeyError, CatalogError, ArtworkError, subprocess.SubprocessError):
            # Missing artwork must not prevent transport controls or status updates.
            return None
