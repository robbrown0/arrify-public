"""Bounded LAN controls for an explicitly configured Sonos continuity fallback."""
import http.client
import socket
import threading
import time
from xml.etree import ElementTree
from .alexa_sonos import PATH, SERVICE, XML_LIMIT

ACTIONS = {
    'SetAVTransportURI': ('CurrentURI', 'CurrentURIMetaData'),
    'SetNextAVTransportURI': ('NextURI', 'NextURIMetaData'),
    'Play': ('Speed',), 'Pause': (), 'Stop': (), 'Seek': ('Unit', 'Target'),
}


def control(address, action, values, deadline):
    if action not in ACTIONS or set(values) != set(ACTIONS[action]):
        raise ValueError('Unsupported Sonos continuity control.')
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError()
    envelope = ElementTree.Element('{http://schemas.xmlsoap.org/soap/envelope/}Envelope')
    body = ElementTree.SubElement(envelope, '{http://schemas.xmlsoap.org/soap/envelope/}Body')
    command = ElementTree.SubElement(body, '{' + SERVICE + '}' + action)
    for key, value in {'InstanceID': '0', **values}.items():
        ElementTree.SubElement(command, key).text = str(value)
    connection = http.client.HTTPConnection(address, 1400, timeout=remaining)
    timer = None
    try:
        connection.connect()
        sock = connection.sock

        def abort():
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            sock.close()

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError()
        timer = threading.Timer(remaining, abort)
        timer.daemon = True
        timer.start()
        connection.request('POST', PATH, ElementTree.tostring(envelope), {
            'Content-Type': 'text/xml; charset="utf-8"',
            'SOAPACTION': '"' + SERVICE + '#' + action + '"'})
        response = connection.getresponse()
        raw = response.read(XML_LIMIT + 1)
        if (response.status != 200 or len(raw) > XML_LIMIT or b'<!DOCTYPE' in raw.upper()
                or b'<!ENTITY' in raw.upper() or b'\x00' in raw):
            raise ValueError('Sonos continuity control was rejected.')
        tree = ElementTree.fromstring(raw)
        if tree.find('{http://schemas.xmlsoap.org/soap/envelope/}Body/{' + SERVICE + '}' + action + 'Response') is None:
            raise ValueError('Invalid Sonos continuity response.')
    finally:
        if timer:
            timer.cancel()
        connection.close()


def metadata(item):
    root = ElementTree.Element('{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}DIDL-Lite')
    entry = ElementTree.SubElement(root, '{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}item',
        {'id': 'arrify', 'parentID': '-1', 'restricted': 'true'})
    ElementTree.SubElement(entry, '{http://purl.org/dc/elements/1.1/}title').text = item['title']
    ElementTree.SubElement(entry, '{urn:schemas-upnp-org:metadata-1-0/upnp/}class').text = 'object.item.audioItem.musicTrack'
    ElementTree.SubElement(entry, '{urn:schemas-upnp-org:metadata-1-0/upnp/}artist').text = item['subtitle']
    if item.get('album'):
        ElementTree.SubElement(entry, '{urn:schemas-upnp-org:metadata-1-0/upnp/}album').text = item['album']
    ElementTree.SubElement(entry, '{urn:schemas-upnp-org:metadata-1-0/upnp/}albumArtURI').text = item['artwork']
    resource = {'protocolInfo': 'http-get:*:audio/mpeg:*'}
    duration = item.get('durationInSeconds')
    if type(duration) is int and 0 < duration <= 86400:
        resource['duration'] = '%d:%02d:%02d' % (duration // 3600, duration // 60 % 60, duration % 60)
    ElementTree.SubElement(entry, '{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}res', resource).text = item['url']
    return ElementTree.tostring(root, encoding='unicode')
