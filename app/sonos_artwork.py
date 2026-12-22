"""Public Sonos PNG derivatives of the instance's existing channel logos."""
from collections import OrderedDict
import hashlib
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import threading

MAX_SOURCE = 1024 * 1024
MAX_IMAGE = 1024 * 1024
MAX_CACHE = 8 * 1024 * 1024
SLUG = re.compile(r'(?:sirius-[a-z0-9-]{1,80}|the-spectrum)')
PREFIX = '/sonos-assets/channels/'


class ArtworkBusy(Exception):
    pass


class SonosArtwork:
    def __init__(self, origin, directory=Path('/spectrum-channel/artwork')):
        self.origin, self.directory = origin, Path(directory)
        self.cache = OrderedDict()
        self.cache_bytes = 0
        self.lock = threading.Lock()
        self.renderers = threading.BoundedSemaphore(2)

    def source(self, slug):
        if not isinstance(slug, str) or not SLUG.fullmatch(slug):
            return None
        try:
            directory = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                descriptor = os.open(slug + '.webp', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                     dir_fd=directory)
                with os.fdopen(descriptor, 'rb') as stream:
                    before = os.fstat(stream.fileno())
                    if not stat.S_ISREG(before.st_mode) or not 12 <= before.st_size <= MAX_SOURCE:
                        return None
                    data = stream.read(MAX_SOURCE + 1)
                    after = os.fstat(stream.fileno())
            finally:
                os.close(directory)
        except OSError:
            return None
        if ((before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                (after.st_size, after.st_mtime_ns, after.st_ctime_ns)
                or len(data) != before.st_size or data[:4] != b'RIFF' or data[8:12] != b'WEBP'):
            return None
        return data, hashlib.sha256(data).hexdigest()[:24]

    def url(self, slug):
        source = self.source(slug)
        return self.origin + PREFIX + slug + '.png?v=' + source[1] if source else None

    def image(self, slug, revision=None):
        source = self.source(slug)
        if source is None or (revision is not None and revision != source[1]):
            return None
        data, version = source
        key = (slug, version)
        with self.lock:
            cached = self.cache.get(key)
            if cached is not None:
                self.cache.move_to_end(key)
                return cached, version
        if not self.renderers.acquire(timeout=.25):
            raise ArtworkBusy()
        try:
            # Only bounded local bytes enter ffmpeg. No paths, URLs or network
            # protocols are passed to its decoder; the output is one PNG tile.
            result = subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-max_alloc', '67108864',
                '-threads', '1', '-filter_threads', '1', '-protocol_whitelist', 'pipe',
                '-f', 'image2pipe', '-c:v', 'webp', '-i', 'pipe:0', '-frames:v', '1',
                '-vf', 'scale=512:512:force_original_aspect_ratio=decrease,pad=512:512:(ow-iw)/2:(oh-ih)/2:color=black@0',
                '-map_metadata', '-1', '-threads', '1', '-c:v', 'png', '-f', 'image2pipe', 'pipe:1'],
                input=data, capture_output=True, check=True, timeout=4)
            image = result.stdout
            if (not 24 <= len(image) <= MAX_IMAGE or image[:8] != b'\x89PNG\r\n\x1a\n'
                    or struct.unpack('>II', image[16:24]) != (512, 512)):
                return None
        except (OSError, subprocess.SubprocessError):
            return None
        finally:
            self.renderers.release()
        with self.lock:
            old = self.cache.pop(key, None)
            if old is not None:
                self.cache_bytes -= len(old)
            self.cache[key] = image
            self.cache_bytes += len(image)
            while self.cache_bytes > MAX_CACHE or len(self.cache) > 60:
                _, removed = self.cache.popitem(last=False)
                self.cache_bytes -= len(removed)
        return image, version
