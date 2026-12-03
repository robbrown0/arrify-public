"""Instance-local CarPlay channel tiles; never a station catalog or remote fetch."""
import hashlib
import os
import re
import stat
from .artwork_local import image_type
from .channels import PersonalStations

MAX_BYTES = 1024 * 1024
PREFIX = '/api/v1/stations/carplay-artwork/'
SLUG = r'[a-z0-9][a-z0-9-]{0,99}'
FORMATS = (('.jpg', 'image/jpeg'), ('.jpeg', 'image/jpeg'),
           ('.png', 'image/png'), ('.webp', 'image/webp'))


def image(accounts, slug):
    """Return bounded bytes and their revision, without following config symlinks.

    The accounts directory is the server's trusted data root. Opening the child
    directory and files relative to descriptors prevents traversal and symlink
    replacement races. A missing/invalid tile is optional, never a browse error.
    """
    if not isinstance(slug, str) or not re.fullmatch(SLUG, slug):
        return None
    try:
        directory = os.open(accounts.directory / 'carplay-artwork',
                            os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        return None
    try:
        for suffix, expected in FORMATS:
            try:
                descriptor = os.open(slug + suffix, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                     dir_fd=directory)
                with os.fdopen(descriptor, 'rb') as stream:
                    before = os.fstat(stream.fileno())
                    if not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= MAX_BYTES:
                        continue
                    data = stream.read(MAX_BYTES + 1)
                    after = os.fstat(stream.fileno())
                if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                        after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                    continue
                if len(data) != before.st_size or image_type(data) != expected:
                    continue
                revision = hashlib.sha256(data).hexdigest()[:24]
                return expected, data, revision
            except OSError:
                continue
    finally:
        os.close(directory)
    return None


def url(accounts, slug):
    value = image(accounts, slug)
    return PREFIX + slug + '?v=' + value[2] if value else None


def authorized_image(library, accounts, uid, slug):
    """A tile cannot expose a hidden, unavailable, or other-instance channel."""
    if not isinstance(slug, str) or not re.fullmatch(SLUG, slug):
        return None
    collections = library.collections()
    if not any(row.get('section') == 'channels' and row.get('slug') == slug for row in collections):
        return None
    visible = PersonalStations(accounts).collections(uid, collections)
    if not any(row.get('section') == 'channels' and row.get('slug') == slug for row in visible):
        return None
    return image(accounts, slug)
