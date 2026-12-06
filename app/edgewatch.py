"""Read-only, independently authenticated live playback integration.

No queues, stream grants, account tokens, or media filesystem paths are exported.
Reads never refresh user presence or advance playback queues.
"""
import hashlib
import hmac
import json
import math
import re
import time
from pathlib import Path
from urllib.parse import urlsplit
from .errors import HTTPError as Error
from .playback_network import WINDOW

PREFIX = '/api/v1/integrations/edgewatch'
MUSIC_WINDOW = 20
BOOK_WINDOW = 60


def fresh(now, seen, window):
    return isinstance(seen, (int, float)) and 0 <= now - seen < window


def number(value):
    return float(value) if isinstance(value, (int, float)) and math.isfinite(value) and value >= 0 else 0


def item(user, kind, source, media_id, title, creator, album, device, state,
         position, duration, seen, window, identity, cover, output=''):
    return {
        'session_id': hashlib.sha256(f'{user["id"]}:{source}:{identity}'.encode()).hexdigest()[:24],
        'user': {'id': user['id'], 'username': user['username'], 'display_name': user['display_name']},
        'media_type': kind, 'source': source, 'media_id': str(media_id),
        'title': title or '', 'creator': creator or '', 'album': album or None,
        'device': device or '', 'output': output or '', 'state': state,
        'playing': state == 'playing', 'position_seconds': number(position),
        'duration_seconds': number(duration), 'last_seen_at': seen,
        'expires_at': seen + window, 'cover_url': cover,
        'cover_requires_auth': bool(cover and cover.startswith(PREFIX + '/')),
    }


def encoding(mime):
    value = str(mime or '').lower()
    if 'mp4a.' in value: return 'AAC'
    if 'alac' in value: return 'ALAC'
    if 'opus' in value: return 'Opus'
    if 'vorbis' in value: return 'Vorbis'
    return {'audio/flac':'FLAC', 'audio/x-flac':'FLAC', 'audio/mpeg':'MP3',
            'audio/aac':'AAC', 'audio/aacp':'AAC', 'audio/x-ms-wma':'WMA'}.get(value.split(';')[0].strip())


def music_details(library, track, playback):
    # Heartbeat profile describes the rendition being played, including cached audio.
    if playback.get('ack') != playback.get('intent'): return None, None, None, None
    profile = playback.get('profile')
    if profile in ('aac', 'mp3'): return 192, 'transcode_target', profile.upper(), 'transcode_profile'
    if profile == 'pcm': return 1411.2, 'pcm_format', 'PCM', 'transcode_profile'
    if profile == 'flac': return None, None, 'FLAC', 'transcode_profile'
    if profile != 'original': return None, None, None, None
    catalog = getattr(library, 'music', None)
    if catalog is None: return None, None, None, None
    with catalog.lock:
        row = catalog.db.execute("""SELECT q.bitrate_kbps,t.size,q.codec,t.mime_type FROM tracks t
            LEFT JOIN track_technical q ON t.id=q.track_id AND t.modified_ns=q.file_modified_ns
            WHERE t.id=? AND t.available=1""", (track['id'],)).fetchone()
    codec = encoding(row[2]) if row else None
    codec_source = 'source_metadata' if codec else None
    # An analyzed container can disagree with the filename/catalog (e.g. MP4 named .mp3).
    if row and not row[2]:
        codec = encoding(row[3]); codec_source = 'catalog_mime' if codec else None
    value = number(row[0]) if row else 0
    if value: return value, 'source_metadata', codec, codec_source
    duration = number(playback.get('duration')); size = number(row[1]) if row else 0
    if duration and size: return round(size * 8 / duration / 1000, 3), 'file_average', codec, codec_source
    return None, None, codec, codec_source


def book_details(book):
    position = number(book.get('position'))
    parts = book.get('book', {}).get('parts', [])
    for part in parts:
        duration = number(part.get('duration')); start = number(part.get('start'))
        if duration and start <= position < start + duration:
            codec = encoding(part.get('mime')); source = 'provider_metadata' if codec else None
            size = number(part.get('size_bytes'))
            if size: return round(size * 8 / duration / 1000, 3), 'file_average', codec, source
            return None, None, codec, source
    return None, None, None, None


def add_network(server, row, owner, epoch, media=(None, None, None, None)):
    network = getattr(server, 'playback_network', None)
    address, origin = network.client(row['user']['id'], row['source'], owner, epoch) if network else (None, None)
    # This is only Arrify audio egress; external provider delivery is not observable.
    measured = network and row['source'] in ('library', 'audiobookshelf')
    count, rate = network.bandwidth(row['user']['id']) if measured else (None, None)
    row.update(client_ip=address, client_ip_source=origin,
               bitrate_kbps=media[0], bitrate_source=media[1],
               encoding=media[2], encoding_source=media[3],
               bandwidth_bps=rate, bandwidth_bytes=count,
               bandwidth_window_seconds=WINDOW if measured else None,
               bandwidth_scope='arrify_audio_egress' if measured else None)


def snapshot(server, now=None):
    now = time.time() if now is None else now
    a, lib = server.accounts, server.library
    with a.lock:
        users = [dict(r) for r in a.db.execute('''SELECT u.id,u.username,
            coalesce(nullif(p.display_name,''),u.username) display_name FROM users u
            LEFT JOIN profiles p ON p.user_id=u.id
            WHERE u.approved=1 AND u.frozen=0 AND u.deleted_at=0
            AND EXISTS(SELECT 1 FROM sessions s WHERE s.user_id=u.id AND s.expires>?)''', (now,))]
        music = {u['id']: server.listening.load(u['id']) for u in users}
        external = {}
        for provider in ('apple', 'spotify'):
            table = provider + '_party_playback'
            if a.db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone():
                for row in a.db.execute('SELECT user_id,payload FROM ' + table):
                    d = json.loads(row['payload'])
                    if not d.get('party_id') or not d.get('device_id') or not fresh(now, d.get('seen'), MUSIC_WINDOW):
                        continue
                    entry = a.db.execute('SELECT metadata FROM party_entries WHERE id=? AND party_id=?', (d.get('entry_id'), d['party_id'])).fetchone()
                    if entry:
                        external.setdefault(row['user_id'], []).append((provider, d, json.loads(entry[0])))
    result = []
    books = getattr(server, 'audiobooks', None)
    for u in users:
        uid = u['id']; s = music[uid]; d = s.get('listening', {})
        candidates = []
        book = books.read('state', uid) if books else {}
        book_valid = bool(book and books.valid(uid, book))
        if book_valid and fresh(now, book.get('reported_at'), BOOK_WINDOW):
            meta = book.get('book', {}); bid = book['book_id']
            candidates.append(item(u, 'audiobook', 'audiobookshelf', bid, book.get('title'), meta.get('author'),
                None, d.get('device_name'), 'playing' if book.get('playing') else 'paused',
                book.get('position'), meta.get('duration'), book['reported_at'], BOOK_WINDOW,
                f'{bid}:{book.get("revision")}', f'{PREFIX}/artwork/{uid}/audiobook/{bid}'))
            add_network(server, candidates[-1], book.get('device_id'), book.get('revision'), book_details(book))
        # Audiobook ownership deliberately parks the old music cursor; it is not a paused music session.
        if not book_valid and d.get('owner') and fresh(now, d.get('seen'), MUSIC_WINDOW):
            with lib.index_lock:
                track = lib.tracks.get(s.get('current'))
                track = dict(track) if track else None
            if track:
                state = d.get('observed', 'paused')
                if state == 'playing' and d.get('ack') != d.get('intent'): state = 'buffering'
                if state not in ('playing', 'paused', 'buffering', 'interrupted', 'recovering', 'failed', 'needs-gesture'): state = 'paused'
                tid = track['id']
                candidates.append(item(u, 'music', 'library', tid, track.get('title'), track.get('artist'),
                    track.get('album'), d.get('device_name'), state, s.get('position'), d.get('duration') or track.get('duration'),
                    d['seen'], MUSIC_WINDOW, f'{d.get("epoch")}:{d.get("play_id")}:{tid}',
                    f'{PREFIX}/artwork/{uid}/music/{tid}', d.get('output')))
                add_network(server, candidates[-1], d.get('owner'), d.get('epoch'), music_details(lib, track, d))
        for provider, e, track in external.get(uid, []):
            cover = track.get('artwork')
            if not isinstance(cover, str): cover = None
            if cover:
                cover = cover.replace('{w}', '512').replace('{h}', '512').replace('{f}', 'jpg')
                parsed = urlsplit(cover); host = parsed.hostname or ''
                if parsed.scheme != 'https' or parsed.username or parsed.password or not any(host.endswith('.' + h) or host == h for h in ('mzstatic.com', 'scdn.co')): cover = None
            state = e.get('observed', 'paused')
            candidates.append(item(u, 'music', 'apple_music' if provider == 'apple' else 'spotify',
                track.get('id') or e['entry_id'], track.get('title'), track.get('artist'), track.get('album'),
                e.get('device_name'), state, e.get('position'), e.get('duration'), e['seen'], MUSIC_WINDOW,
                f'{e.get("epoch")}:{e["entry_id"]}', cover))
            add_network(server, candidates[-1], e.get('device_id'), e.get('epoch'))
        if candidates: result.append(max(candidates, key=lambda x: x['last_seen_at']))
    result.sort(key=lambda x: x['user']['id'])
    return {'schema_version': 1, 'server_time': now, 'poll_after_seconds': 5,
            'sessions': result, 'summary': {'sessions': len(result), 'playing': sum(x['playing'] for x in result)}}


def dispatch(handler, path):
    if not (path == PREFIX or path.startswith(PREFIX + '/')): return False
    try:
        expected = (Path(handler.server.accounts.directory) / 'secrets/edgewatch-token').read_text().strip()
    except OSError:
        raise Error(503, 'Edgewatch integration is not configured.') from None
    if len(expected) < 32: raise Error(503, 'Edgewatch integration is not configured.')
    supplied = handler.headers.get('Authorization', '')
    if not hmac.compare_digest(hashlib.sha256(supplied.encode()).digest(), hashlib.sha256(('Bearer ' + expected).encode()).digest()):
        raise Error(401, 'A valid Edgewatch bearer token is required.')
    try:
        handler.server.accounts.rate_limit(('edgewatch-integration',), 120, 60)
    except ValueError:
        raise Error(429, 'Too many integration requests. Retry shortly.') from None
    if path == PREFIX + '/now-playing':
        handler.json(snapshot(handler.server)); return True
    match = re.fullmatch(re.escape(PREFIX) + r'/artwork/([0-9]+)/(music|audiobook)/([A-Za-z0-9_-]+)', path)
    if match:
        uid, kind, media_id = match.groups()
        active = next((s for s in snapshot(handler.server)['sessions'] if s['user']['id'] == int(uid) and s['media_type'] == kind and s['media_id'] == media_id and s['cover_url'] == path), None)
        if not active: raise Error(404, 'This playback cover is no longer current.')
        if kind == 'music':
            handler.artwork(int(media_id), {'grant': ['integration']}); return True
        books = handler.server.audiobooks
        from .audiobook_provider import BookError
        try:
            with books.provider.user(int(uid), 'GET', '/api/items/' + media_id + '/cover', raw=True) as response:
                content = response.read(8 * 1024 * 1024 + 1)
                mime = response.headers.get('Content-Type', '').split(';')[0]
                if len(content) > 8 * 1024 * 1024 or mime not in ('image/jpeg', 'image/png', 'image/webp'):
                    raise Error(404, 'Book artwork is unavailable.')
            handler.send(200, content, mime, {'Cache-Control': 'private, no-store'})
        except BookError:
            raise Error(502, 'Book artwork is temporarily unavailable.') from None
        return True
    raise Error(404, 'Integration endpoint not found.')
