"""Bounded public-HTTPS transport for user-selected Arrify servers.

Resolve once, reject every non-public answer, pin the connection to a checked
address and retain hostname/SNI certificate verification. Never follow redirects.
The linking broker and voice gateway use the same policy, without dependencies.
"""
import base64
import http.client
import ipaddress
import json
import re
import socket
import ssl
import threading
import time
from urllib.parse import urlsplit

MAX_RESPONSE = 128 * 1024
OUTBOUND_SLOTS = threading.BoundedSemaphore(2)


def origin(value):
    if not isinstance(value, str) or len(value) > 2048 or any(ord(c) < 33 for c in value):
        raise ValueError('Enter a public HTTPS server address.')
    try:
        parsed = urlsplit(value)
        host = (parsed.hostname or '').rstrip('.').encode('idna').decode('ascii').lower()
        if (parsed.scheme != 'https' or parsed.username is not None or parsed.password is not None
                or parsed.port not in (None, 443) or parsed.path not in ('', '/') or parsed.query or parsed.fragment
                or not re.fullmatch(r'[a-z0-9][a-z0-9.-]{0,251}[a-z0-9]', host) or '..' in host
                or '.' not in host or host.endswith(('.localhost', '.local', '.internal', '.lan', '.home'))):
            raise ValueError()
        try:
            ipaddress.ip_address(host)
        except ValueError:
            pass
        else:
            raise ValueError()
        return 'https://' + host
    except (ValueError, UnicodeError):
        raise ValueError('Use a public HTTPS hostname on port 443, without a path or credentials.') from None


def envelope(server, token):
    server = origin(server)
    if not isinstance(token, str) or not 1 <= len(token) <= 4096 or not token.isascii():
        raise ValueError('Invalid account-link token.')
    return base64.urlsafe_b64encode(json.dumps({'v': 1, 'server': server, 'token': token},
        separators=(',', ':')).encode()).decode().rstrip('=')


def unpack(value):
    try:
        if not isinstance(value, str) or not 1 <= len(value) <= 8192:
            raise ValueError()
        data = json.loads(base64.b64decode(value + '=' * (-len(value) % 4), altchars=b'-_', validate=True))
        if not isinstance(data, dict) or set(data) != {'v', 'server', 'token'} or data['v'] != 1:
            raise ValueError()
        server = origin(data['server'])
        token = data['token']
        if not isinstance(token, str) or not 1 <= len(token) <= 4096 or not token.isascii():
            raise ValueError()
        return server, token
    except (ValueError, TypeError, KeyError, UnicodeError):
        raise ValueError('Link your Arrify account again.') from None


def public_addresses(host):
    answers = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM, proto=socket.IPPROTO_TCP)
    addresses = list(dict.fromkeys(answer[4][0] for answer in answers))
    if not addresses:
        raise ValueError('The Arrify server could not be reached.')
    for value in addresses:
        address = ipaddress.ip_address(value)
        address = getattr(address, 'ipv4_mapped', None) or address
        if not address.is_global or address.is_multicast or address.is_reserved or address.is_unspecified:
            raise ValueError('Alexa requires a public HTTPS Arrify server.')
    return addresses


class PinnedHTTPS(http.client.HTTPSConnection):
    def __init__(self, host, address, timeout):
        context = ssl.create_default_context()
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        super().__init__(host, 443, timeout=timeout, context=context)
        self.address = address
        self.deadline = time.monotonic() + timeout
        self.guard_socket = None

    def connect(self):
        raw = socket.create_connection((self.address, 443), self.timeout)
        self.guard_socket = raw.dup()
        try:
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError()
            raw.settimeout(remaining)
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host, do_handshake_on_connect=False)
            self.sock.do_handshake()
        except BaseException:
            raw.close()
            self.guard_socket.close()
            raise


def request(server, path, *, data=None, bearer=None, form=False, timeout=4):
    if not OUTBOUND_SLOTS.acquire(blocking=False):
        raise ValueError('The Arrify connection is busy. Try again shortly.')
    try:
        return _request(server, path, data=data, bearer=bearer, form=form, timeout=timeout)
    finally:
        OUTBOUND_SLOTS.release()


def _request(server, path, *, data=None, bearer=None, form=False, timeout=4):
    started = time.monotonic()
    server = origin(server)
    if not isinstance(path, str) or not path.startswith('/api/v1/alexa/') or any(c in path for c in '\r\n?#'):
        raise ValueError('Invalid Arrify integration endpoint.')
    host = urlsplit(server).hostname
    addresses = public_addresses(host)
    remaining = timeout - (time.monotonic() - started)
    if remaining <= 0:
        raise ValueError('The Arrify server lookup timed out.')
    body = None
    headers = {'Accept': 'application/json', 'User-Agent': 'Arrify-Alexa/1'}
    if data is not None:
        if form:
            from urllib.parse import urlencode
            body = urlencode(data).encode()
            headers['Content-Type'] = 'application/x-www-form-urlencoded'
        else:
            body = json.dumps(data, separators=(',', ':')).encode()
            headers['Content-Type'] = 'application/json'
        if len(body) > 128 * 1024:
            raise ValueError('Request is too large.')
    if bearer:
        if not isinstance(bearer, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', bearer):
            raise ValueError('Invalid account-link token.')
        headers['Authorization'] = 'Bearer ' + bearer
    connection = PinnedHTTPS(host, addresses[0], remaining)
    def expire():
        current = connection.guard_socket
        if current is not None:
            try:
                current.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
    timer = threading.Timer(remaining, expire)
    timer.daemon = True
    timer.start()
    try:
        connection.request('POST' if data is not None else 'GET', path, body=body, headers=headers)
        response = connection.getresponse()
        if 300 <= response.status < 400:
            raise ValueError('The server must not redirect Alexa integration requests.')
        payload = response.read(MAX_RESPONSE + 1)
        if len(payload) > MAX_RESPONSE:
            raise ValueError('The Arrify response is too large.')
        result = json.loads(payload)
        if not isinstance(result, dict):
            raise ValueError('The server returned an invalid response.')
        return response.status, result
    except (OSError, http.client.HTTPException):
        raise ValueError('The Arrify server could not be reached securely.') from None
    finally:
        timer.cancel()
        connection.close()
        if connection.guard_socket is not None:
            connection.guard_socket.close()
