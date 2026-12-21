"""Recover invalid duration caches using audio content, off the request thread."""
import json
import logging
import os

from tinytag import TinyTag

LOG = logging.getLogger(__name__)


def recover(library, tid, revision, valid):
    """Repair only the selected, unchanged file; never publish a guessed length.

    Legacy technical caches can contain zero when a file's suffix identifies
    the wrong audio format. Passing only a file object lets TinyTag inspect the
    contents. The caller's bounded worker owns the I/O and failure backoff.
    """
    music = library.music
    row, filename = music._track_file(tid)
    if row['modified_ns'] != revision:
        return {}
    with open(filename, 'rb') as audio:
        before = os.fstat(audio.fileno())
        if before.st_mtime_ns != revision:
            return {}
        tag = TinyTag.get(file_obj=audio, image=False, duration=True)
        after = os.fstat(audio.fileno())
    identity = lambda st: (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)
    if (identity(before) != identity(after) or identity(after) != identity(os.stat(filename))
            or not valid(tag.duration)):
        return {}
    with music.lock:
        # Do not commit or publish another operation's pending transaction.
        if music.db.in_transaction:
            return {}
        current = music.db.execute('SELECT modified_ns FROM tracks WHERE id=? AND available=1', (tid,)).fetchone()
        if current is None or current[0] != revision:
            return {}
        saved = music.db.execute('SELECT payload FROM arrify_audio_details WHERE track_id=? AND modified_ns=?',
                                 (tid, revision)).fetchone()
        try:
            details = json.loads(saved[0]) if saved and len(saved[0]) <= 16384 else {}
        except (ValueError, TypeError):
            details = {}
        if not isinstance(details, dict):
            details = {}
        if valid(details.get('duration')):
            return details
        details.update(duration=float(tag.duration), sample_rate=int(tag.samplerate or 0),
                       bit_depth=int(tag.bitdepth or 0))
        music.db.execute('''INSERT OR REPLACE INTO arrify_audio_details(track_id,modified_ns,payload)
            SELECT ?,?,? WHERE EXISTS(SELECT 1 FROM tracks WHERE id=? AND modified_ns=? AND available=1)''',
            (tid, revision, json.dumps(details), tid, revision))
    LOG.warning('Sonos duration recovered: track=%d source=audio-content', tid)
    return details
