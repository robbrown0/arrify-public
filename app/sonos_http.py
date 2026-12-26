"""Bounded HTTPS SMAPI, local browser consent and receiver media routes."""
from contextlib import nullcontext
from io import BytesIO
from pathlib import Path
import logging
import re
from urllib.parse import unquote
from zipfile import ZipFile, ZIP_DEFLATED
from . import alexa_http
from .http_client import rate_limit_client, secure_transport
from .errors import HTTPError as Error
from .sonos_auth import SonosAuthError
from .sonos_artwork import ArtworkBusy, PREFIX as CHANNEL_ART_PREFIX, SLUG
from .sonos_radio import DurationPending
from .sonos_service import MAX_REQUEST, NS, STARTUP_OPERATIONS, client_type

PREFIX = '/api/v1/sonos/'
LOG = logging.getLogger(__name__)
WEB = Path(__file__).resolve().parent.parent / 'web'
ASSETS = {**{'service-logo-' + str(size) + '.png': 'image/png' for size in (20, 40, 80, 112, 200, 400)},
          'service-logo-40.svg': 'image/svg+xml', 'service-logo-400.svg': 'image/svg+xml',
          'full-logo.svg': 'image/svg+xml', 'badge.svg': 'image/svg+xml',
          'localization.json': 'application/json', 'presentation.xml': 'text/xml'}
CATEGORY_ASSETS = {'category-' + name + '.png' for name in ('tracks', 'artists', 'albums', 'playlists', 'channels')}


def bearer(handler):
    value = handler.headers.get('Authorization')
    if value is None:
        return None
    return value[7:] if value[:7].lower() == 'bearer ' else ''


def browse(handler, current):
    try:
        user = current.request_identity({}, bearer(handler) or '', handler.headers.get('X-Sonos-Device-Id'))
    except SonosAuthError:
        handler.json({'error': 'authorization_required'}, 401)
        return
    current.a.rate_limit(('sonos-browse', user['id']), 180, 60)
    from .sonos_browse import page
    handler.json(page(current, user))


def service(handler):
    current = getattr(handler.server, 'sonos', None)
    if current is None:
        raise Error(503, 'Sonos is not enabled on this Arrify server.')
    if not secure_transport(handler):
        raise Error(400, 'Use HTTPS to connect Sonos.')
    return current


def radio_route(path):
    return re.fullmatch(re.escape(PREFIX) + r'radio/v2\.1/([^/]{1,128})/(context|version|itemWindow|timePlayed)', path)


def radio(handler, current, match, query, *, writing=False):
    authorization = handler.headers.get('Authorization', '')
    access = authorization[7:] if authorization.startswith('Bearer ') else authorization
    try:
        user = current.auth.bearer_identity(access)
    except SonosAuthError:
        handler.json({'error': 'authorization_required'}, 401)
        return
    current.a.rate_limit(('sonos-radio', user['id']), 180, 60)
    container, action = match.groups()
    if writing != (action == 'timePlayed'):
        raise Error(405, 'Unsupported Sonos request method.')
    if any(len(values) != 1 for values in query.values()):
        raise Error(400, 'Invalid Sonos queue parameters.')
    params = {key: values[0] for key, values in query.items()}
    try:
        queue = current.radio.session(user, container, handler.headers.get('X-Sonos-Playback-Id'),
                                      create=not writing)
        if action == 'context':
            result = current.radio.context(user, queue, params, wait_for_start=True)
        elif action == 'version':
            result = current.radio.versions(user, queue)
        elif action == 'itemWindow':
            result = current.radio.window(user, queue, params)
        else:
            result = current.radio.report(user, queue, handler.body(maximum=128000))
        if writing:
            # Cloud Queue v2.1 requires no content, or a complete context.
            # An empty JSON object disables the player's periodic reports.
            handler.send(204)
        else:
            handler.json(result)
    except DurationPending as error:
        retry = max(2, min(10, error.retry_after))
        LOG.warning('Sonos radio deferred: operation=%s reason=duration-pending retry_after=%d', action, retry)
        message = 'Playback is preparing. Try again shortly.'
        handler.json({'error': {'errors': [{'domain': 'global', 'reason': 'backendError', 'message': message}],
                                'code': 503, 'message': message}}, 503, {'Retry-After': str(retry)})
    except LookupError:
        raise Error(404, 'Sonos queue item not found.') from None
    except PermissionError:
        handler.json({'error': 'authorization_required'}, 401)
    except (ValueError, TypeError, KeyError):
        raise Error(400, 'Sonos queue request unavailable. Try again.') from None


def reporting(handler, current):
    authorization = handler.headers.get('Authorization', '')
    access = authorization[7:] if authorization.startswith('Bearer ') else authorization
    try:
        user = current.auth.bearer_identity(access)
    except SonosAuthError:
        handler.json({'error': 'authorization_required'}, 401)
        return
    current.a.rate_limit(('sonos-report', user['id']), 180, 60)
    try:
        result = current.reporting.receive(user, handler.headers.get('X-Sonos-Playback-Id'),
                                           handler.body(maximum=128000))
        handler.json(result)
    except (ValueError, TypeError, KeyError, LookupError):
        raise Error(400, 'Invalid Sonos usage report.') from None


def get(handler, path, query):
    if path.startswith(CHANNEL_ART_PREFIX):
        slug = path.removeprefix(CHANNEL_ART_PREFIX).removesuffix('.png')
        if not path.endswith('.png') or not SLUG.fullmatch(slug):
            raise Error(404, 'Channel artwork not found.')
        if set(query) - {'v'} or ('v' in query and len(query['v']) != 1):
            raise Error(400, 'Invalid channel artwork version.')
        try:
            image = service(handler).artwork.image(slug, query.get('v', [None])[0])
        except ArtworkBusy:
            raise Error(503, 'Channel artwork is preparing. Try again.') from None
        if image is None:
            raise Error(404, 'Channel artwork not found.')
        data, version = image
        handler.send(200, data, 'image/png', {'Cache-Control': 'public, max-age=86400',
                                             'ETag': '"' + version + '"'})
        return True
    if path == '/sonos-assets/arrify-brand-assets.zip':
        content = BytesIO()
        with ZipFile(content, 'w', compression=ZIP_DEFLATED) as archive:
            for name in (*ASSETS, 'SOURCES.txt'):
                archive.writestr('Arrify Sonos/' + name, (WEB / 'assets/sonos' / name).read_bytes())
            archive.writestr('Arrify Sonos/outfit-OFL.txt', (WEB / 'assets/fonts/outfit-OFL.txt').read_bytes())
        handler.send(200, content.getvalue(), 'application/zip',
                     {'Content-Disposition': 'attachment; filename="arrify-sonos-brand-assets.zip"',
                      'Cache-Control': 'public, max-age=3600'})
        return True
    asset = path.removeprefix('/sonos-assets/') if path.startswith('/sonos-assets/') else None
    if asset in ASSETS or asset in CATEGORY_ASSETS:
        handler.send(200, (WEB / 'assets/sonos' / asset).read_bytes(), ASSETS.get(asset, 'image/png'),
                     {'Cache-Control': 'public, max-age=3600'})
        return True
    if path == '/sonos-assets/logo.png':
        handler.send(200, (WEB / 'assets/icon-512.png').read_bytes(), 'image/png', {'Cache-Control': 'public, max-age=3600'})
        return True
    if path not in ('/sonos/link', '/sonos-link.js', '/sonos-link.css') and not path.startswith(PREFIX):
        return False
    current = service(handler)
    match = radio_route(path)
    if match:
        radio(handler, current, match, query)
    elif path == PREFIX + 'browse':
        browse(handler, current)
    elif path == PREFIX + 'config':
        handler.json({'service': 'arrify', 'sonos_version': 1, 'enabled': True, 'origin': current.auth.origin})
    elif path == '/sonos/link':
        if not query:
            handler.send(200, (WEB / 'sonos-start.html').read_bytes(), 'text/html; charset=utf-8',
                         {'Referrer-Policy': 'no-referrer', 'Cache-Control': 'private, no-store'})
            return True
        if set(query) != {'code'} or len(query['code']) != 1:
            raise Error(400, 'Open the connection link from Sonos.')
        try:
            with current.a.lock:
                current.auth.pending(query['code'][0])
        except SonosAuthError:
            raise Error(400, 'This connection link expired. Start again in Sonos.') from None
        handler.send(200, (WEB / 'sonos-link.html').read_bytes(), 'text/html; charset=utf-8',
                     {'Referrer-Policy': 'no-referrer', 'Cache-Control': 'private, no-store'})
    elif path in ('/sonos-link.js', '/sonos-link.css'):
        handler.send(200, (WEB / path.lstrip('/')).read_bytes(),
                     'text/javascript' if path.endswith('.js') else 'text/css')
    else:
        match = re.fullmatch(re.escape(PREFIX) + r'(audio|artwork)/([0-9]+)(\.mp3)?', path)
        if not match:
            raise Error(404, 'Sonos endpoint not found.')
        role, tid = match[1], int(match[2])
        if (role == 'audio') != bool(match[3]) or set(query) != {'grant'} or len(query['grant']) != 1:
            raise Error(403, 'Invalid Sonos media link.')
        token = query['grant'][0]
        user = current.playback.stream_identity(token, tid, role)
        current.a.rate_limit(('sonos-media', user['id']), 180, 60)
        work = getattr(handler.server, 'playback_work', None)
        with work.admit('media', user['id']) if work else nullcontext():
            if role == 'artwork':
                handler.artwork(tid, {'grant': ['sonos']})
            else:
                alexa_http.stream(handler, current, user['id'], token, tid)
    return True


def post(handler, path):
    if not path.startswith(PREFIX):
        return False
    # GET paths are decoded by the server. POST paths arrive encoded; resolve
    # the same opaque container once so usage reports find the GET session.
    path = unquote(path)
    try:
        current = service(handler)
    except Error as error:
        if path == PREFIX + 'smapi':
            LOG.warning('Sonos SMAPI HTTP rejected: status=%d reason=%s client=%s',
                        error.status, 'disabled' if error.status == 503 else 'https-required',
                        client_type(handler.headers.get('User-Agent', '')))
        raise
    match = radio_route(path)
    if path in (PREFIX + 'reporting/v2.1', PREFIX + 'reporting/v2.1/timePlayed'):
        reporting(handler, current)
    elif match:
        radio(handler, current, match, {}, writing=True)
    elif path == PREFIX + 'smapi':
        client = client_type(handler.headers.get('User-Agent', ''))
        try:
            size = int(handler.headers.get('Content-Length', '0'))
        except (TypeError, ValueError):
            size = 0
        reason = ('content-length' if not 1 <= size <= MAX_REQUEST else
                  'content-type' if handler.headers.get_content_type() != 'text/xml' else None)
        if reason:
            LOG.warning('Sonos SMAPI HTTP rejected: status=400 reason=%s client=%s', reason, client)
            raise Error(400, 'Invalid Sonos request.')
        current.a.rate_limit(('sonos-smapi', rate_limit_client(handler)), 180, 60)
        raw = handler.rfile.read(size)
        soap_action = handler.headers.get('SOAPAction', '')
        status, payload = current.dispatch(raw, soap_action,
                                           playback_id=handler.headers.get('X-Sonos-Playback-Id', 'smapi'), client=client,
                                           bearer=bearer(handler), household_id=handler.headers.get('X-Sonos-Device-Id'))
        action = soap_action.strip('"').removeprefix(NS + '#')
        action = action if soap_action.strip('"') == NS + '#' + action and action in STARTUP_OPERATIONS else None
        try:
            handler.send(status, payload, 'text/xml; charset=utf-8', {'Cache-Control': 'private, no-store'})
        except (BrokenPipeError, ConnectionResetError, TimeoutError) as error:
            if action:
                LOG.warning('Sonos SMAPI response write failed: operation=%s status=%d client=%s reason=%s',
                            action, status, client, type(error).__name__)
            raise
        if action and status == 200:
            LOG.warning('Sonos SMAPI response written: operation=%s status=200 client=%s', action, client)
    elif path == PREFIX + 'authorize':
        user = handler.identity(write=True)
        token, kind = handler.token()
        if kind != 'web':
            raise Error(403, 'Connect Sonos from the signed-in browser.')
        data = handler.body(maximum=4096)
        current.a.rate_limit(('sonos-consent', user['id']), 12, 900)
        try:
            handler.json(current.auth.approve(data.get('code'), token))
        except SonosAuthError:
            raise Error(400, 'This connection link expired. Start again in Sonos.') from None
    else:
        raise Error(404, 'Sonos endpoint not found.')
    return True
