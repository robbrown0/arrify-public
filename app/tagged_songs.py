"""Account-owned recognition metadata, ordered retry watermarks and deletion markers.

Imports never replace an existing record, including a deletion marker. Explicit
tag/remove intents are serialized in server arrival order. Replaying an intent
after an ambiguous network failure never applies it twice. No audio/signatures.
"""
import json
import math
import re
import time
import uuid
from urllib.parse import parse_qs, urlparse
from .native_auth import NativeError


def migrate(db):
    db.executescript('''
      CREATE TABLE IF NOT EXISTS tagged_song_state(
        user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
        revision INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS tagged_songs(
        user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        shazam_id TEXT NOT NULL, song TEXT, revision INTEGER NOT NULL,
        PRIMARY KEY(user_id,shazam_id));
      CREATE TABLE IF NOT EXISTS tagged_song_devices(
        user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        device_id TEXT NOT NULL, sequence INTEGER NOT NULL,
        PRIMARY KEY(user_id,device_id));
    ''')


def _invalid():
    raise NativeError(400, 'invalid_request', 'Invalid tagged song.')


def _song(value, identifier):
    fields = {'shazam_id', 'title', 'artist', 'discovered_at'}
    optional = {'artwork_url', 'apple_music_url', 'shazam_url'}
    if not isinstance(value, dict) or not fields <= value.keys() or value.keys() - fields - optional:
        _invalid()
    if value['shazam_id'] != identifier:
        _invalid()
    for key in ('title', 'artist'):
        if not isinstance(value[key], str) or len(value[key].encode()) > 2048:
            _invalid()
    if not value['title'].strip():
        _invalid()
    stamp = value['discovered_at']
    if type(stamp) not in (int, float) or not math.isfinite(stamp) or not 0 <= stamp <= time.time() + 86400:
        _invalid()
    for key in optional:
        address = value.get(key)
        if address is None:
            continue
        if not isinstance(address, str) or len(address.encode()) > 4096:
            _invalid()
        try:
            url = urlparse(address)
            if url.scheme != 'https' or not url.hostname or url.username or url.password or url.port not in (None, 443):
                _invalid()
            if key == 'apple_music_url' and url.hostname != 'music.apple.com':
                _invalid()
            if key == 'shazam_url' and url.hostname not in ('shazam.com', 'www.shazam.com'):
                _invalid()
        except ValueError:
            _invalid()
    return {key: value[key] for key in fields | optional if value.get(key) is not None}


def apply(accounts, uid, value, validate_only=False):
    if not isinstance(value, dict) or set(value) - {'operation_id', 'sequence', 'kind', 'shazam_id', 'song'}:
        _invalid()
    identifier = value.get('shazam_id')
    if not isinstance(identifier, str) or not re.fullmatch(r'[0-9]{1,128}', identifier):
        _invalid()
    operation = value.get('operation_id')
    try:
        if not isinstance(operation, str) or str(uuid.UUID(operation)) != operation.lower():
            _invalid()
    except (ValueError, AttributeError):
        _invalid()
    kind = value.get('kind')
    if kind not in ('import', 'upsert', 'delete'):
        _invalid()
    if kind == 'delete':
        if value.get('song') is not None:
            _invalid()
        song = None
    else:
        song = _song(value.get('song'), identifier)
    if validate_only:
        return {'operation_id': operation.lower()}
    with accounts.transaction():
        # Authorization may have been revoked while waiting for the DB lock.
        user = accounts.db.execute('SELECT approved,frozen,deleted_at FROM users WHERE id=?', (uid,)).fetchone()
        if not user or not user['approved'] or user['frozen'] or user['deleted_at']:
            raise PermissionError('Account unavailable')
        accounts.db.execute('INSERT OR IGNORE INTO tagged_song_state(user_id) VALUES(?)', (uid,))
        revision = accounts.db.execute('SELECT revision FROM tagged_song_state WHERE user_id=?', (uid,)).fetchone()[0]
        existing = accounts.db.execute('SELECT song FROM tagged_songs WHERE user_id=? AND shazam_id=?', (uid, identifier)).fetchone()
        if existing is None and accounts.db.execute('SELECT count(*) FROM tagged_songs WHERE user_id=?', (uid,)).fetchone()[0] >= 100000:
            raise NativeError(409, 'tagged_history_full', 'Tagged-song history storage is full. Contact your administrator.')
        if kind != 'import' or existing is None:
            count = accounts.db.execute('SELECT count(*) FROM tagged_songs WHERE user_id=? AND song IS NOT NULL', (uid,)).fetchone()[0]
            if song is not None and (existing is None or existing['song'] is None) and count >= 10000:
                raise NativeError(409, 'tagged_songs_full', 'Remove some Tagged songs before saving more.')
            revision += 1
            accounts.db.execute('INSERT INTO tagged_songs VALUES(?,?,?,?) ON CONFLICT(user_id,shazam_id) DO UPDATE SET song=excluded.song,revision=excluded.revision',
                                (uid, identifier, json.dumps(song, separators=(',', ':')) if song else None, revision))
            accounts.db.execute('UPDATE tagged_song_state SET revision=? WHERE user_id=?', (revision, uid))
        result = {'operation_id': operation.lower(), 'revision': revision}
        return result


def synchronize(accounts, uid, value, authorize):
    if not isinstance(value, dict) or set(value) != {'device_id', 'mutations'} or not isinstance(value['mutations'], list) or not 1 <= len(value['mutations']) <= 20:
        _invalid()
    device = value['device_id']
    try:
        if not isinstance(device, str) or str(uuid.UUID(device)) != device.lower(): _invalid()
    except (ValueError, AttributeError): _invalid()
    sequences = [item.get('sequence') if isinstance(item, dict) else None for item in value['mutations']]
    if any(type(number) is not int or not 1 <= number <= 9_007_199_254_740_991 for number in sequences) or sequences != sorted(set(sequences)):
        _invalid()
    validated = [apply(accounts, uid, item, validate_only=True) for item in value['mutations']]
    with accounts.transaction():
        authorize()
        current = accounts.db.execute('SELECT sequence FROM tagged_song_devices WHERE user_id=? AND device_id=?', (uid, device.lower())).fetchone()
        if current is None and accounts.db.execute('SELECT count(*) FROM tagged_song_devices WHERE user_id=?', (uid,)).fetchone()[0] >= 1024:
            raise NativeError(409, 'tagged_devices_full', 'Tagged-song device storage is full.')
        watermark = current[0] if current else 0
        acknowledged = []
        for item, checked in zip(value['mutations'], validated):
            if item['sequence'] > watermark:
                acknowledged.append(apply(accounts, uid, item)['operation_id'])
                watermark = item['sequence']
            else:
                # A durable per-device watermark makes even arbitrarily old
                # retries harmless, without retaining an unbounded event log.
                acknowledged.append(checked['operation_id'])
        if current is None or watermark > current[0]:
            accounts.db.execute('INSERT INTO tagged_song_devices VALUES(?,?,?) ON CONFLICT(user_id,device_id) DO UPDATE SET sequence=excluded.sequence',
                                (uid, device.lower(), watermark))
        return {'acknowledged': acknowledged}


def page(accounts, uid, path):
    query = parse_qs(urlparse(path).query, keep_blank_values=True)
    if query.keys() - {'offset', 'revision'} or any(len(v) != 1 for v in query.values()):
        _invalid()
    try:
        offset = int(query.get('offset', ['0'])[0])
        supplied = int(query['revision'][0]) if 'revision' in query else None
    except ValueError:
        _invalid()
    if not 0 <= offset <= 10000 or (offset and supplied is None):
        _invalid()
    with accounts.lock:
        row = accounts.db.execute('SELECT revision FROM tagged_song_state WHERE user_id=?', (uid,)).fetchone()
        revision = row[0] if row else 0
        if supplied is not None and supplied != revision:
            raise NativeError(409, 'tagged_songs_changed', 'Tagged songs changed. Refresh to continue.')
        rows = accounts.db.execute('SELECT song FROM tagged_songs WHERE user_id=? AND song IS NOT NULL ORDER BY shazam_id LIMIT 51 OFFSET ?', (uid, offset)).fetchall()
        return {'revision': revision, 'entries': [json.loads(r[0]) for r in rows[:50]],
                'next_offset': offset + 50 if len(rows) > 50 else None}
