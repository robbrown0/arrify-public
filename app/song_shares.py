"""Preview-only song links. Playback always uses the recipient's own account."""
import hashlib
import html
import json
import re
import secrets
import time
from urllib.parse import urlsplit
from .native_auth import NativeError, NativeSessions
from .native_library import track

LINK = re.compile(r'/s/([0-9a-f]{32})/([A-Za-z0-9_-]{43})(/artwork)?')
TOKEN = re.compile(r'[A-Za-z0-9_-]{43}')


def migrate(db):
    db.execute('''CREATE TABLE IF NOT EXISTS song_shares(
        digest TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        track_id INTEGER NOT NULL, identity TEXT NOT NULL, created INTEGER NOT NULL)''')
    db.execute('CREATE INDEX IF NOT EXISTS song_shares_by_user ON song_shares(user_id)')


def origin(server):
    value = getattr(server, 'public_origin', '')
    parsed = urlsplit(value)
    if (parsed.scheme != 'https' or not parsed.hostname or parsed.username or parsed.password
            or parsed.path not in ('', '/') or parsed.query or parsed.fragment):
        raise NativeError(503, 'sharing_unavailable', 'Song sharing needs a public HTTPS server address.')
    return value.rstrip('/')


def identity(row):
    # A removed/reused catalog ID must never make an old link play a different song.
    value = [row.get(k) for k in ('id', 'title', 'artist', 'album', 'relative_path')]
    return hashlib.sha256(json.dumps(value, ensure_ascii=False).encode()).hexdigest()


def create(server, uid, data, authorize):
    if not isinstance(data, dict) or set(data) != {'track_id'} or type(data['track_id']) is not int or data['track_id'] <= 0:
        raise NativeError(400, 'invalid_request', 'Choose a song to share.')
    public = origin(server)
    try: row = dict(server.library.track(data['track_id']))
    except (KeyError, ValueError): raise NativeError(404, 'song_unavailable', 'This song is no longer available.') from None
    token = secrets.token_urlsafe(32)
    with server.accounts.transaction():
        authorize()
        server.accounts.db.execute('INSERT INTO song_shares VALUES(?,?,?,?,?)',
            (hashlib.sha256(token.encode()).hexdigest(), uid, row['id'], identity(row), int(time.time())))
    server_id = NativeSessions(server.accounts).capabilities()['server_id']
    url = public + '/s/' + server_id + '/' + token
    return {'url': url, 'title': (row.get('title') or '')[:500], 'artist': (row.get('artist') or '')[:500], 'artwork_url': url + '/artwork'}


def resolve(server, token):
    if not isinstance(token, str) or not TOKEN.fullmatch(token):
        raise NativeError(404, 'song_unavailable', 'This shared song is no longer available.')
    with server.accounts.lock:
        saved = server.accounts.db.execute('''SELECT s.track_id,s.identity FROM song_shares s JOIN users u ON u.id=s.user_id
            WHERE s.digest=? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
            (hashlib.sha256(token.encode()).hexdigest(),)).fetchone()
    try: row = dict(server.library.track(saved['track_id'])) if saved else None
    except (KeyError, ValueError): row = None
    if row is None or identity(row) != saved['identity']:
        raise NativeError(404, 'song_unavailable', 'This shared song is no longer available.')
    return row


def resolve_for_account(server, data):
    if not isinstance(data, dict) or set(data) != {'server_id', 'token'}:
        raise NativeError(400, 'invalid_request', 'Open a valid Arrify song link.')
    if data['server_id'] != NativeSessions(server.accounts).capabilities()['server_id']:
        raise NativeError(409, 'different_server', 'Sign in to the server this song was shared from.')
    return {'track': track(resolve(server, data['token']))}


def public_get(handler, path):
    if not path.startswith('/s/'):
        return False
    try:
        match = LINK.fullmatch(path)
        if not match or match[1] != NativeSessions(handler.server.accounts).capabilities()['server_id']:
            raise NativeError(404, 'song_unavailable', 'This shared song is no longer available.')
        row = resolve(handler.server, match[2])
        headers = {'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', 'X-Robots-Tag': 'noindex, nofollow'}
        if match[3]:
            # Reuse the bounded cover/fallback chain, scoped to this exact song.
            handler.artwork(row['id'], {})
            return True
        public = origin(handler.server)
        url = public + path
        escape = html.escape
        title = escape((row.get('title') or 'Shared song')[:500], quote=True)
        artist = escape((row.get('artist') or '')[:500], quote=True)
        preview_title = title + (' — ' + artist if artist else '')
        app_link = 'arrify://song/' + match[1] + '/' + match[2]
        body = f'''<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>{title} — {artist} · Arrify</title>
<meta property="og:type" content="music.song"><meta property="og:site_name" content="Arrify">
<meta property="og:title" content="{preview_title}"><meta property="og:description" content="{artist}">
<meta property="og:url" content="{escape(url, quote=True)}"><meta property="og:image" content="{escape(url, quote=True)}/artwork">
<meta name="twitter:card" content="summary"><link rel="icon" href="/assets/icon-192.png"><link rel="apple-touch-icon" href="/assets/apple-touch-icon.png">
<link rel="stylesheet" href="/song-share.css"></head><body><main>
<img class="cover" src="{escape(path, quote=True)}/artwork" alt=""><h1>{title}</h1><p class="artist">{artist}</p>
<p class="brand">Arrify</p><a class="open" href="{app_link}">Open in Arrify</a>
<p class="hint">Listen with your account on this Arrify server.</p></main></body></html>'''
        handler.send(200, body.encode(), 'text/html; charset=utf-8', headers)
    except NativeError as exc:
        handler.json({'error': {'code': exc.code, 'message': exc.message}}, exc.status, {'Cache-Control': 'no-store'})
    return True
