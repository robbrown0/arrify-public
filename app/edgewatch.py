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
from .sonos_observer import sessions as sonos_sessions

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


def alexa_sessions(server):
    integration = getattr(server, 'alexa', None)
    observer = getattr(integration, 'sonos', None)
    if observer is None:
        return []
    # Network reads happen outside account/library locks. Only verified Alexa
    # audio on configured Sonos players is eligible; intent is not playback.
    result = []
    owned = getattr(integration, 'sonos_continuity', None)
    observations = [(row, False) for row in observer.snapshot()]
    if callable(getattr(owned, 'snapshot', None)):
        observations += [(row, True) for row in owned.snapshot()]
    for observed, locally_owned in observations:
        claims = observed['claims']
        with server.accounts.lock:
            user = server.accounts.db.execute('''SELECT u.id,u.username,
                coalesce(nullif(p.display_name,''),u.username) display_name FROM users u
                LEFT JOIN profiles p ON p.user_id=u.id
                WHERE u.id=? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''', (claims['u'],)).fetchone()
            if not user or not (owned.item_valid(claims) if locally_owned else integration.playback.item_valid(claims)):
                continue
        with server.library.index_lock:
            track = server.library.tracks.get(claims['t'])
            track = dict(track) if track else None
        if track:
            tid = track['id']
            identity = f'{claims["d"]}:{claims["item"]}:{observed["address"]}'
            row = item(user, 'music', 'alexa', tid, track.get('title'), track.get('artist'), track.get('album'),
                observed['device'], observed['state'], observed['position'], observed['duration'] or track.get('duration'),
                observed['seen'], MUSIC_WINDOW, identity, f'{PREFIX}/artwork/{user["id"]}/music/{tid}', 'Sonos')
            row['client_type'] = 'alexa'
            result.append(row)
    return result


def alexa_activity(server, now):
    integration = getattr(server, 'alexa', None)
    playback = getattr(integration, 'playback', None)
    if playback is None:
        return []
    a = server.accounts
    with a.lock:
        rows = list(a.db.execute('''SELECT p.family,p.device,p.state,f.user_id
            FROM alexa_playback p JOIN native_families f ON f.id=p.family'''))
    result = []
    for row in rows:
        state = json.loads(row['state'])
        last = state.get('last_control', {})
        if not fresh(now, last.get('at'), 86400) or not playback.auth.family_valid(row['user_id'], row['family']):
            continue
        event = (state.get('events') or [{}])[-1]
        # These are authenticated control requests, not evidence that a speaker
        # is playing. Actual playback remains the independently observed feed.
        result.append({
            'activity_id': hashlib.sha256(('alexa:' + row['family'] + ':' + row['device']).encode()).hexdigest()[:24],
            'user_id': row['user_id'], 'source': 'alexa',
            'selection_kind': state.get('selection_kind'), 'selection_label': state.get('label', ''),
            'control_count': state.get('control_count', 0),
            'last_control': last.get('action'), 'last_control_at': last.get('at'),
            'last_event': event.get('type'), 'last_event_at': event.get('at'),
        })
    return sorted(result, key=lambda row: row['last_control_at'], reverse=True)[:64]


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
        if candidates: result.append(max(candidates, key=lambda x: x['last_seen_at']))
    # Alexa owns a separate queue and may play alongside the user's native app.
    result.extend(alexa_sessions(server))
    result.extend(sonos_sessions(server))
    result.sort(key=lambda x: (x['user']['id'], x['session_id']))
    return {'schema_version': 1, 'server_time': now, 'poll_after_seconds': 5,
            'sessions': result, 'alexa_activity': alexa_activity(server, now),
            'summary': {'sessions': len(result), 'playing': sum(x['playing'] for x in result)}}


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
