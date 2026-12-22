"""Narrow HTTP routes for Alexa OAuth, account linking and receiver streams."""
from contextlib import nullcontext
import hashlib
import json
import logging
from pathlib import Path
import re
import time
from urllib.parse import parse_qs
from .alexa_auth import OAuthError, parameters
from .http_client import rate_limit_client, secure_transport
from .errors import HTTPError as Error

WEB = Path(__file__).resolve().parent.parent / 'web'

PREFIX = '/api/v1/alexa/'


def service(handler):
    value = getattr(handler.server, 'alexa', None)
    if value is None:
        raise Error(503, 'Alexa is not enabled on this Arrify server.')
    return value


def singular(data):
    if any(len(values) != 1 for values in data.values()):
        raise OAuthError('invalid_request')
    return {key: values[0] for key, values in data.items()}


def require_https(handler):
    if not secure_transport(handler):
        raise Error(400, 'Use HTTPS to link Alexa.')


def oauth_reply(handler, error):
    return handler.json({'error': error.code}, error.status)


def get(handler, path, query):
    if not (path.startswith(PREFIX) or path.startswith('/alexa-assets/') or path in ('/alexa/link', '/alexa/authorize', '/alexa-link.js', '/alexa-link.css')):
        return False
    integration = service(handler)
    require_https(handler)
    if path in ('/alexa-assets/en-US_smallIcon.png', '/alexa-assets/en-US_largeIcon.png'):
        handler.send(200, (WEB / 'assets/alexa' / path.rsplit('/', 1)[1]).read_bytes(), 'image/png',
                     {'Cache-Control': 'public, max-age=3600'})
    elif path == PREFIX + 'config':
        handler.json(integration.public())
    elif path in ('/alexa/link', '/alexa/authorize'):
        try:
            parameters(integration.config, singular(query))
        except OAuthError as error:
            oauth_reply(handler, error)
            return True
        if path == '/alexa/link' and 'broker_secret' not in integration.config:
            raise Error(503, 'Use the publisher account-linking page.')
        handler.send(200, (WEB / 'alexa-link.html').read_bytes(), 'text/html; charset=utf-8',
                     {'Referrer-Policy': 'no-referrer'})
    elif path in ('/alexa-link.js', '/alexa-link.css'):
        mime = 'text/javascript' if path.endswith('.js') else 'text/css'
        handler.send(200, (WEB / path.lstrip('/')).read_bytes(), mime)
    else:
        match = re.fullmatch(re.escape(PREFIX) + r'(music/|sonos/)?(audio|artwork)/([0-9]+)(\.mp3)?', path)
        if not match:
            raise Error(404, 'Alexa endpoint not found.')
        owner = getattr(integration, 'music', None) if match.group(1) == 'music/' else (
            getattr(integration, 'sonos_continuity', None) if match.group(1) == 'sonos/' else integration)
        if match.group(1) == 'sonos/' and getattr(getattr(owner, 'playback', None), 'protocol', None) != 'alexa-sonos':
            owner = None
        if owner is None:
            raise Error(503, 'This Alexa media service is not enabled.')
        role, tid = match.group(2), int(match.group(3))
        logging.warning('Alexa media request: %s', json.dumps({'role': role, 'track': tid,
            'method': handler.command}, separators=(',', ':')))
        if (role == 'audio') != bool(match.group(4)) or set(query) != {'grant'} or len(query['grant']) != 1:
            raise Error(403, 'Invalid Alexa media link.')
        token = query['grant'][0]
        try:
            user = owner.playback.stream_identity(token, tid, role)
        except PermissionError:
            # Fixed reason labels only; credentials/URLs and user IDs are never
            # included. A denial cannot authorize a grant renewal or LAN write.
            logging.warning('Alexa media denied: scope=%s role=%s track=%s reason=authorization',
                            match.group(1) or 'legacy', role, tid)
            raise
        logging.warning('Alexa media authorized: %s', json.dumps({'role': role, 'track': tid,
            'method': handler.command}, separators=(',', ':')))
        handler.server.accounts.rate_limit(('alexa-media', user['id']), 180, 60)
        work = getattr(handler.server, 'playback_work', None)
        with work.admit('media', user['id']) if work else nullcontext():
            if role == 'artwork':
                # Existing bounded artwork/fallback path; never provider credentials.
                handler.artwork(tid, {'grant': ['alexa']})
            else:
                stream(handler, owner, user['id'], token, tid)
    return True


def stream(handler, integration, uid, token, tid):
    server = handler.server
    row, filename = server.library.music._track_file(tid)
    row = dict(row)
    handler.stream_prepare_started = time.perf_counter()
    handler.active_stream_key = server.active_streams.open(uid, tid, 'mp3')
    checked = 0

    def authorized():
        nonlocal checked
        if time.monotonic() - checked < 1:
            return True
        checked = time.monotonic()
        try:
            integration.playback.stream_identity(token, tid, 'audio', check_expiry=False)
            return True
        except PermissionError:
            return False

    try:
        if row.get('mime_type') == 'audio/mpeg' or str(filename).lower().endswith('.mp3'):
            with open(filename, 'rb') as audio:
                integration.playback.stream_identity(token, tid, 'audio')
                handler.serve_audio(audio, 'audio/mpeg', authorized)
        else:
            from .render_cache import RenderBusy
            try:
                with server.render_cache.open(filename, 'mp3', 0, server.transcodes) as audio:
                    integration.playback.stream_identity(token, tid, 'audio')
                    handler.serve_audio(audio, 'audio/mpeg', authorized, immutable=True)
            except RenderBusy:
                raise Error(503, 'Audio preparation is busy. Try playback again.') from None
    finally:
        server.active_streams.close(handler.active_stream_key)


def post(handler, path):
    if not path.startswith(PREFIX):
        return False
    integration = service(handler)
    require_https(handler)
    try:
        if path == PREFIX + 'music':
            native, verifier = getattr(integration, 'music', None), getattr(integration, 'music_relay', None)
            if native is None or verifier is None:
                raise Error(503, 'Native Alexa Music publisher is not enabled.')
            size = int(handler.headers.get('Content-Length', '0'))
            if not 1 <= size <= 128000 or handler.headers.get_content_type() != 'application/json':
                raise Error(400, 'Invalid native Alexa Music request.')
            handler.server.accounts.rate_limit(('alexa-music-relay', rate_limit_client(handler)), 180, 60)
            raw = handler.rfile.read(size)
            verifier.verify(handler.headers, raw)
            event = json.loads(raw)
            handler.json(native.gateway(event))
        elif path == PREFIX + 'music/playback':
            native = getattr(integration, 'music', None)
            if native is None:
                raise Error(503, 'Native Alexa Music is not enabled.')
            supplied = handler.headers.get('Authorization', '')
            if not supplied.startswith('Bearer '):
                raise OAuthError('invalid_token', 401)
            user = integration.auth.identity(supplied[7:])
            handler.server.accounts.rate_limit(('alexa-music-playback', user['id']), 180, 60)
            handler.json(native.local(handler.body(maximum=128000), user))
        elif path == PREFIX + 'server':
            if 'broker_secret' not in integration.config or not handler.valid_origin():
                raise Error(403, 'Use the publisher account-linking page.')
            data = handler.body(maximum=16384)
            parameters(integration.config, data.get('authorization', {}))
            handler.server.accounts.rate_limit(('alexa-server-discovery', rate_limit_client(handler)), 12, 900)
            from . import alexa_transport as transport
            try:
                selected = transport.origin(data.get('server'))
                if selected == integration.auth.origin:
                    status, metadata = 200, integration.public()
                else:
                    status, metadata = transport.request(selected, PREFIX + 'config')
                if (status != 200 or metadata.get('service') != 'arrify' or metadata.get('alexa_version') != 1
                        or metadata.get('enabled') is not True or metadata.get('origin') != selected
                        or metadata.get('client_id') != integration.config['client_id']
                        or data['authorization'].get('redirect_uri') not in metadata.get('redirect_uris', [])):
                    raise ValueError()
                handler.json({'origin': selected})
            except (ValueError, OSError, TypeError, KeyError):
                raise Error(400, 'Use a public HTTPS Arrify server with Alexa enabled.') from None
        elif path == PREFIX + 'skill':
            if integration.verifier is None:
                raise Error(503, 'The Alexa publisher endpoint is not configured.')
            size = int(handler.headers.get('Content-Length', '0'))
            if not 1 <= size <= 128000 or handler.headers.get_content_type() != 'application/json':
                raise Error(400, 'Invalid Alexa request.')
            handler.server.accounts.rate_limit(('alexa-webhook', rate_limit_client(handler)), 120, 60)
            from .alexa_verify import VerificationError
            from .alexa_skill import handle
            try:
                event = integration.verifier.verify(handler.headers, handler.rfile.read(size))
            except VerificationError as error:
                logging.warning('Alexa webhook rejected: %s (SHA256=%s, legacy=%s)', error,
                    bool(handler.headers.get('Signature-256')), bool(handler.headers.get('Signature')))
                raise Error(401, 'Alexa request verification failed.') from None
            result = handle(event, integration.perform)
            request = event.get('request', {})
            system = event.get('context', {}).get('System', {})
            item_token = request.get('token')
            try:
                device = integration.playback.device_key(system.get('device', {}).get('deviceId'))[:12]
            except ValueError:
                device = None
            # Record protocol outcomes, never raw requests, credentials or URLs.
            logging.warning('Alexa webhook: %s', json.dumps({
                'at': int(time.time()), 'type': request.get('type'), 'device': device,
                'hasAccessToken': bool(system.get('user', {}).get('accessToken')
                    or event.get('session', {}).get('user', {}).get('accessToken')),
                'item': hashlib.sha256(item_token.encode()).hexdigest()[:12] if isinstance(item_token, str) else None,
                'directives': [{'type': d.get('type'), 'behavior': d.get('playBehavior')}
                    for d in result.get('response', {}).get('directives', [])],
            }, separators=(',', ':')))
            handler.json(result)
        elif path in (PREFIX + 'oauth/token', PREFIX + 'broker/token'):
            size = int(handler.headers.get('Content-Length', '0'))
            if not 1 <= size <= 16384:
                raise OAuthError('invalid_request')
            if handler.headers.get_content_type() != 'application/x-www-form-urlencoded':
                raise OAuthError('invalid_request')
            try:
                data = singular(parse_qs(handler.rfile.read(size).decode('ascii'), keep_blank_values=True,
                                          strict_parsing=True, max_num_fields=12))
            except (ValueError, UnicodeError):
                raise OAuthError('invalid_request') from None
            handler.server.accounts.rate_limit(('alexa-token', rate_limit_client(handler)), 60, 900)
            result = integration.broker(handler.headers.get('Authorization'), data) if path.endswith('broker/token') else integration.auth.token(data)
            handler.json(result, extra={'Pragma': 'no-cache'})
        elif path == PREFIX + 'authorize':
            user = handler.identity(write=True)
            token, kind = handler.token()
            if kind != 'web':
                raise Error(403, 'Link Alexa from the signed-in browser.')
            data = handler.body(maximum=16384)
            handler.server.accounts.rate_limit(('alexa-consent', user['id']), 12, 900)
            handler.json({'redirect': integration.auth.authorize(user['id'], token, data)})
        elif path == PREFIX + 'playback':
            supplied = handler.headers.get('Authorization', '')
            if not supplied.startswith('Bearer '):
                raise OAuthError('invalid_token', 401)
            token = supplied[7:]
            user = integration.auth.identity(token)
            handler.server.accounts.rate_limit(('alexa-playback', user['id']), 180, 60)
            data = handler.body(maximum=16384)
            continuity = getattr(integration, 'sonos_continuity', None)
            handler.json(continuity.execute(token, data) if continuity else integration.playback.command(token, data))
        else:
            raise Error(404, 'Alexa endpoint not found.')
    except OAuthError as error:
        oauth_reply(handler, error)
    return True
