"""Small native Alexa Music Lambda adapter; music and queues stay on Arrify.

Only the pinned Alexa skill may invoke the deployed function (resource policy).
No function URL, SDK, media proxy, request logging or persistent credentials are
needed. The server separately verifies each authenticated, single-use relay.
"""
import base64
import hashlib
import hmac
import http.client
import json
import os
import re
import secrets
import ssl
import time
from urllib.parse import urlsplit

PATH = '/api/v1/alexa/music'
MAX_BYTES = 128000
NAMESPACES = frozenset(('Alexa.Media.Search', 'Alexa.Media.Playback',
    'Alexa.Audio.PlayQueue', 'Alexa.Media.PlayQueue', 'Alexa.Media.PlaybackSession'))
SECRET = re.compile(r'[A-Za-z0-9_-]{43,128}')


def signature(secret, timestamp, nonce, body):
    message = ('arrify-alexa-music-relay-v1\nPOST\n' + PATH + '\n'
               + timestamp + '\n' + nonce + '\n').encode() + body
    return hmac.new(secret.encode(), message, hashlib.sha256).hexdigest()


def relay_headers(secret, body, now=None):
    if not isinstance(secret, str) or not SECRET.fullmatch(secret):
        raise ValueError('Configure a dedicated relay secret.')
    timestamp, nonce = str(int(time.time() if now is None else now)), secrets.token_hex(16)
    return {'Content-Type': 'application/json', 'Accept': 'application/json',
            'User-Agent': 'Arrify-Alexa-Music/1',
            'X-Arrify-Relay-Time': timestamp, 'X-Arrify-Relay-Nonce': nonce,
            'X-Arrify-Relay-Signature': signature(secret, timestamp, nonce, body)}


def event_bytes(event):
    if not isinstance(event, dict) or set(event) != {'header', 'payload'}:
        raise ValueError('Invalid Music Skill request.')
    header, payload = event['header'], event['payload']
    if (not isinstance(header, dict) or not isinstance(payload, dict)
            or header.get('namespace') not in NAMESPACES or header.get('payloadVersion') != '1.0'
            or not isinstance(header.get('name'), str)
            or not re.fullmatch(r'[A-Za-z]{1,80}', header['name'])
            or not isinstance(header.get('messageId'), str)
            or not 1 <= len(header['messageId']) <= 512):
        raise ValueError('Invalid Music Skill request.')
    try:
        raw = json.dumps(event, allow_nan=False, ensure_ascii=False, separators=(',', ':')).encode()
    except (TypeError, ValueError, RecursionError):
        raise ValueError('Invalid Music Skill request.') from None
    if len(raw) > MAX_BYTES:
        raise ValueError('Music Skill request is too large.')
    return raw


def error_response(kind='INTERNAL_ERROR'):
    return {'header': {'namespace': 'Alexa', 'name': 'ErrorResponse',
        'messageId': secrets.token_hex(16), 'payloadVersion': '3.0'},
        'payload': {'type': kind, 'message': 'Arrify could not complete this request. Please try again.'}}


def endpoint_host(value):
    if not isinstance(value, str) or any(ord(c) <= 32 for c in value):
        raise ValueError('Configure a public HTTPS publisher endpoint.')
    parsed = urlsplit(value)
    if (parsed.scheme != 'https' or parsed.username is not None or parsed.password is not None
            or parsed.port not in (None, 443) or parsed.path != PATH or parsed.query or parsed.fragment
            or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9.-]{0,251}[a-zA-Z0-9]', parsed.hostname or '')
            or '.' not in parsed.hostname or '..' in parsed.hostname
            or re.fullmatch(r'[0-9.]+', parsed.hostname)
            or parsed.hostname.lower().endswith(('.local', '.internal', '.localhost', '.lan', '.home'))):
        raise ValueError('Configure a public HTTPS publisher endpoint.')
    return parsed.hostname


def allowed_origins(host, configured=None):
    """Additional destinations are an explicit operator setting, never a wildcard."""
    values = json.loads(configured) if configured is not None else []
    if not isinstance(values, list) or len(values) > 8:
        raise ValueError('Configure a bounded list of operator-owned native servers.')
    result = {'https://' + host.lower()}
    for value in values:
        if not isinstance(value, str):
            raise ValueError('Configure HTTPS native server origins.')
        result.add('https://' + endpoint_host(value.rstrip('/') + PATH).lower())
    return result


def account_matches_origins(event, origins):
    """Only the server operator's linked accounts may use this AWS adapter."""
    try:
        supplied = event['payload']['requestContext']['user']['accessToken']
        if not isinstance(supplied, str) or not 1 <= len(supplied) <= 8192:
            return False
        data = json.loads(base64.b64decode(supplied + '=' * (-len(supplied) % 4),
                                           altchars=b'-_', validate=True))
        return (isinstance(data, dict) and set(data) == {'v', 'server', 'token'}
                and data['v'] == 1 and isinstance(data['server'], str) and data['server'] in origins
                and isinstance(data['token'], str)
                and re.fullmatch(r'[A-Za-z0-9_-]{43}', data['token']) is not None)
    except (ValueError, TypeError, KeyError, UnicodeError, RecursionError):
        return False


def forward(event, endpoint, secret, *, timeout=2.5, connection=None, allowed_servers=None):
    raw = event_bytes(event)
    host = endpoint_host(endpoint)
    if not account_matches_origins(event, allowed_origins(host, allowed_servers)):
        raise PermissionError('Link an account on this Arrify server.')
    headers = relay_headers(secret, raw)
    if connection is None:
        context = ssl.create_default_context()
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        connection = http.client.HTTPSConnection(host, 443, timeout=timeout, context=context)
    try:
        # http.client never follows an HTTP redirect. In particular, the linked
        # account's access token cannot be redirected to another origin.
        connection.request('POST', PATH, body=raw, headers=headers)
        response = connection.getresponse()
        if response.status != 200 or response.headers.get_content_type() != 'application/json':
            raise ValueError('Arrify publisher unavailable.')
        result = response.read(MAX_BYTES + 1)
        if len(result) > MAX_BYTES:
            raise ValueError('Arrify publisher response is too large.')
        result = json.loads(result)
        if (not isinstance(result, dict) or set(result) != {'header', 'payload'}
                or not isinstance(result['header'], dict) or not isinstance(result['payload'], dict)
                or not isinstance(result['header'].get('name'), str)
                or result['header'].get('namespace') not in NAMESPACES | {'Alexa', 'Alexa.Media'}):
            raise ValueError('Invalid Arrify publisher response.')
        return result
    finally:
        connection.close()


def handler(event, context):
    try:
        event_bytes(event)
    except (ValueError, TypeError, RecursionError):
        return error_response('INVALID_DIRECTIVE')
    try:
        remaining = context.get_remaining_time_in_millis() / 1000 - .25
        if remaining <= 0:
            raise TimeoutError()
        return forward(event, os.environ.get('ARRIFY_MUSIC_ENDPOINT'),
                       os.environ.get('ARRIFY_MUSIC_RELAY_SECRET'), timeout=min(2.5, remaining),
                       allowed_servers=os.environ.get('ARRIFY_MUSIC_ALLOWED_SERVERS'))
    except PermissionError:
        return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
    except (OSError, http.client.HTTPException, ValueError, TypeError, RecursionError):
        # Error text, raw events, account tokens and URLs never enter AWS logs.
        return error_response()
