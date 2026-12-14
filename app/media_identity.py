"""Filesystem representation fingerprint; contains no exposed paths."""
import hashlib
import json
import os


def source_revision(filename, stat=None):
    stat = stat if stat is not None else os.stat(filename)
    return hashlib.sha256(json.dumps([str(filename), stat.st_dev, stat.st_ino,
        stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns]).encode()).hexdigest()


def cache_source_revision(filename, stat=None):
    """A media version that survives network-filesystem inode reassignment.

    Preserve both data and change timestamps so ordinary same-size replacements
    with a restored mtime still invalidate their former version. Device/inode
    numbers describe a mount's current lookup, not the cached audio's version.
    Legacy grants and clients retain source_revision until they opt in.
    """
    stat = stat if stat is not None else os.stat(filename)
    return hashlib.sha256(json.dumps(['cache-v1', str(filename), stat.st_size,
        stat.st_mtime_ns, stat.st_ctime_ns]).encode()).hexdigest()
