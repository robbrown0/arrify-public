"""Bounded LAN SOAP transport; callers must establish queue/source ownership."""
import http.client
import ipaddress
import math
import socket
import threading
import time
from xml.etree import ElementTree

SOAP = 'http://schemas.xmlsoap.org/soap/envelope/'
AV_SERVICE = 'urn:schemas-upnp-org:service:AVTransport:1'
QUEUE_SERVICE = 'urn:schemas-sonos-com:service:Queue:1'
XML_LIMIT = 131072
REQUEST_SECONDS = 3
NETWORKS = tuple(ipaddress.ip_network(value) for value in
                 ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))
AV_ACTIONS = {
    'GetPositionInfo': (), 'GetTransportInfo': (), 'GetMediaInfo': (),
    'GetTransportSettings': (), 'SetPlayMode': ('NewPlayMode',),
    'SetAVTransportURI': ('CurrentURI', 'CurrentURIMetaData'),
    'Play': ('Speed',), 'Pause': (), 'Stop': (), 'Seek': ('Unit', 'Target'),
    'Next': (), 'Previous': (),
}
QUEUE_ACTIONS = {
    'CreateQueue': ('QueueOwnerID', 'QueueOwnerContext', 'QueuePolicy'),
    'AttachQueue': ('QueueOwnerID',),
    'AddURI': ('QueueID', 'UpdateID', 'EnqueuedURI', 'EnqueuedURIMetaData',
               'DesiredFirstTrackNumberEnqueued', 'EnqueueAsNext'),
    'Browse': ('QueueID', 'StartingIndex', 'RequestedCount'),
    'RemoveAllTracks': ('QueueID', 'UpdateID'),
    'RemoveTrackRange': ('QueueID', 'UpdateID', 'StartingIndex', 'NumberOfTracks'),
}
READ_ACTIONS = frozenset(('GetPositionInfo', 'GetTransportInfo', 'GetMediaInfo', 'GetTransportSettings', 'Browse'))
UINT_FIELDS = frozenset(('QueueID', 'UpdateID', 'DesiredFirstTrackNumberEnqueued',
                         'StartingIndex', 'RequestedCount', 'NumberOfTracks'))
NETWORK_ERRORS = (OSError, http.client.HTTPException)


class QueueWriteUncertain(OSError):
    """A write may have reached Sonos; inspect state before considering retry."""

    def __init__(self, action):
        self.action = action
        super().__init__('Sonos write outcome is unconfirmed: ' + action + '.')


class QueueActionRejected(ValueError):
    """A bounded, parsed Queue SOAP fault; never includes player text/URLs."""

    def __init__(self, action, code):
        self.action, self.code = action, code
        super().__init__('Sonos queue action was rejected: ' + action + ' (' + str(code) + ').')


def _rejection(raw, action):
    # Missing-queue recovery needs an actual SOAP rejection, not an HTTP status,
    # proxy page, timeout or malformed acknowledgement. Only read-only lookup
    # actions can provide this evidence; write faults remain conservative.
    if action not in ('AttachQueue', 'Browse') or (len(raw) > XML_LIMIT or b'\x00' in raw
            or b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper()):
        return None
    try:
        root = ElementTree.fromstring(raw)
        bodies = root.findall('{' + SOAP + '}Body')
        if root.tag != '{' + SOAP + '}Envelope' or len(bodies) != 1 or len(bodies[0]) != 1:
            return None
        fault = bodies[0][0]
        if fault.tag != '{' + SOAP + '}Fault':
            return None
        details = fault.findall('detail')
        if len(details) != 1 or len(details[0]) != 1:
            return None
        error = details[0][0]
        if error.tag != '{urn:schemas-upnp-org:control-1-0}UPnPError':
            return None
        codes = error.findall('{urn:schemas-upnp-org:control-1-0}errorCode')
        text = (codes[0].text or '') if len(codes) == 1 else ''
        if len(codes) != 1 or len(codes[0]) or len(text) != 3 or not text.isascii() or not text.isdigit():
            return None
        code = int(text)
        return code if 100 <= code <= 999 else None
    except (ElementTree.ParseError, ValueError):
        return None


def _address(value):
    try:
        if not isinstance(value, str):
            raise ValueError()
        address = ipaddress.IPv4Address(value)
        if not any(address in network for network in NETWORKS):
            raise ValueError()
        return str(address)
    except (ValueError, TypeError):
        raise ValueError('Use a literal private LAN IPv4 address.') from None


def _text(key, value):
    if key in UINT_FIELDS:
        if type(value) is not int or not 0 <= value <= 4294967295 or (key == 'QueueID' and value == 0):
            raise ValueError('Invalid Sonos queue number.')
    elif key == 'NewPlayMode':
        if value not in ('NORMAL', 'REPEAT_ALL', 'REPEAT_ONE', 'SHUFFLE_NOREPEAT',
                         'SHUFFLE', 'SHUFFLE_REPEAT_ONE'):
            raise ValueError('Invalid Sonos playback mode.')
    elif key == 'EnqueueAsNext':
        if type(value) not in (int, bool) or value not in (0, 1):
            raise ValueError('Invalid Sonos queue option.')
        value = int(value)
    elif not isinstance(value, str):
        raise ValueError('Invalid Sonos action value.')
    value = str(value)
    if len(value) > XML_LIMIT or any(not (char in '\t\n\r' or '\x20' <= char <= '\ud7ff'
            or '\ue000' <= char <= '\ufffd' or '\U00010000' <= char <= '\U0010ffff') for char in value):
        raise ValueError('Invalid Sonos action value.')
    return value


def _response(raw, service, action):
    if (len(raw) > XML_LIMIT or b'<!DOCTYPE' in raw.upper()
            or b'<!ENTITY' in raw.upper() or b'\x00' in raw):
        raise ValueError('Invalid Sonos SOAP response.')
    try:
        envelope = ElementTree.fromstring(raw)
        bodies = envelope.findall('{' + SOAP + '}Body')
        if envelope.tag != '{' + SOAP + '}Envelope' or len(bodies) != 1:
            raise ValueError()
        body = bodies[0]
        if len(body) != 1 or body[0].tag != '{' + service + '}' + action + 'Response':
            raise ValueError()
        result = {}
        for node in body[0]:
            key = node.tag
            if key.startswith('{' + service + '}'):
                key = key[len(service) + 2:]
            if key.startswith('{') or key in result or len(node):
                raise ValueError()
            result[key] = node.text or ''
        return result
    except (ElementTree.ParseError, ValueError):
        raise ValueError('Invalid Sonos SOAP response.') from None


def call(address, action, values, deadline, *, queue=False):
    """Call one allowlisted action at private IPv4:1400 before an absolute deadline.

    AVTransport InstanceID=0 is added here. Queue IDs are always nonzero. This
    transport does not authorize a room, account, source, or queue owner.
    """
    address = _address(address)
    actions = QUEUE_ACTIONS if queue is True else AV_ACTIONS
    if (type(queue) is not bool or not isinstance(action, str) or action not in actions
            or not isinstance(values, dict) or set(values) != set(actions[action])):
        raise ValueError('Unsupported Sonos SOAP action.')
    if type(deadline) not in (int, float) or not math.isfinite(deadline):
        raise ValueError('Invalid Sonos request deadline.')
    service = QUEUE_SERVICE if queue else AV_SERVICE
    envelope = ElementTree.Element('{' + SOAP + '}Envelope')
    body = ElementTree.SubElement(envelope, '{' + SOAP + '}Body')
    command = ElementTree.SubElement(body, '{' + service + '}' + action)
    if not queue:
        ElementTree.SubElement(command, 'InstanceID').text = '0'
    for key in actions[action]:
        ElementTree.SubElement(command, key).text = _text(key, values[key])
    payload = ElementTree.tostring(envelope, encoding='utf-8')
    if len(payload) > XML_LIMIT:
        raise ValueError('Sonos SOAP request is too large.')
    limit = min(deadline, time.monotonic() + REQUEST_SECONDS)
    remaining = limit - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('Sonos request deadline elapsed.')
    connection = http.client.HTTPConnection(address, 1400, timeout=remaining)
    timer, transmitting = None, False
    try:
        connection.connect()
        sock = connection.sock
        remaining = limit - time.monotonic()
        if remaining <= 0:
            raise TimeoutError('Sonos request deadline elapsed.')
        sock.settimeout(remaining)

        def abort():
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass

        timer = threading.Timer(remaining, abort)
        timer.daemon = True
        timer.start()
        # A failure during request() may follow a partial transmission. Treat
        # it conservatively; unlike a connect failure, a write could have run.
        transmitting = True
        connection.request('POST', '/MediaRenderer/' + ('Queue' if queue else 'AVTransport') + '/Control',
            payload, {'Content-Type': 'text/xml; charset="utf-8"',
                      'SOAPACTION': '"' + service + '#' + action + '"'})
        response = connection.getresponse()
        raw = response.read(XML_LIMIT + 1)
        if time.monotonic() >= limit:
            raise TimeoutError('Sonos request deadline elapsed.')
    except NETWORK_ERRORS as error:
        if transmitting and action not in READ_ACTIONS:
            raise QueueWriteUncertain(action) from None
        kind = TimeoutError if isinstance(error, TimeoutError) else OSError
        raise kind('Sonos SOAP request unavailable.') from None
    finally:
        if timer:
            timer.cancel()
        try:
            connection.close()
        except NETWORK_ERRORS:
            pass
    if response.status != 200:
        code = _rejection(raw, action) if queue and response.status == 500 else None
        if code is not None:
            raise QueueActionRejected(action, code)
        if action not in READ_ACTIONS:
            # HTTP failure alone is not a verified SOAP rejection: the action
            # could have run before a proxy or the player lost its reply.
            raise QueueWriteUncertain(action)
        raise ValueError('Sonos SOAP action was rejected.')
    try:
        return _response(raw, service, action)
    except ValueError:
        # A successful HTTP status with an unusable SOAP acknowledgement does
        # not establish whether the write ran. Do not invite a blind retry.
        if action not in READ_ACTIONS:
            raise QueueWriteUncertain(action) from None
        raise
