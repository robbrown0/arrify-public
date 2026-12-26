"""Opt-in, bounded LAN discovery of Sonos group coordinators.

Names are display labels only. Discovery sends no playback commands. A discovered
address alone never authorizes control: the observer must still verify this
server's signed current item and linked family before a continuity handoff.
"""
import http.client
import ipaddress
import re
import socket
import threading
import time
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

NETWORKS = tuple(ipaddress.ip_network(n) for n in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))
LIMIT = 131072
MAX_PLAYERS = 32
REFRESH_SECONDS = 30
EXPIRY_SECONDS = 90
SERVICE = 'urn:schemas-upnp-org:service:ZoneGroupTopology:1'
NS = 'http://schemas.xmlsoap.org/soap/envelope/'
ERRORS = (OSError, ValueError, KeyError, TypeError, http.client.HTTPException, ET.ParseError)


def address(value):
    ip = ipaddress.IPv4Address(value)
    if not any(ip in network for network in NETWORKS):
        raise ValueError('Sonos discovery requires a private LAN address.')
    return str(ip)


def xml(raw):
    if (len(raw) > LIMIT or b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper() or b'\x00' in raw):
        raise ValueError('Invalid Sonos discovery response.')
    return ET.fromstring(raw)


def fetch(ip, topology=False):
    """Only literal private IPv4, port 1400 and these two fixed local paths."""
    connection = http.client.HTTPConnection(address(ip), 1400, timeout=1)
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

        timer = threading.Timer(1, abort)
        timer.daemon = True
        timer.start()
        if topology:
            body = ('<s:Envelope xmlns:s="' + NS + '"><s:Body><u:GetZoneGroupState xmlns:u="' + SERVICE +
                    '"></u:GetZoneGroupState></s:Body></s:Envelope>')
            connection.request('POST', '/ZoneGroupTopology/Control', body=body.encode(), headers={
                'Content-Type': 'text/xml; charset=utf-8', 'SOAPACTION': '"' + SERVICE + '#GetZoneGroupState"'})
        else:
            connection.request('GET', '/xml/device_description.xml')
        response = connection.getresponse()
        raw = response.read(LIMIT + 1)
        if response.status != 200:
            raise ValueError('Sonos discovery unavailable.')
        return xml(raw)
    finally:
        if timer:
            timer.cancel()
        connection.close()


def ssdp():
    """Collect at most 32 literal LAN addresses; never follow response URLs."""
    request = ('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n'
               'MAN: "ssdp:discover"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\n\r\n')
    result = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP) as sock:
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 2)
        sock.sendto(request.encode(), ('239.255.255.250', 1900))
        deadline = time.monotonic() + 1.2
        packets = 0
        while len(result) < MAX_PLAYERS and packets < 128:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            sock.settimeout(remaining)
            try:
                raw, sender = sock.recvfrom(8192)
            except socket.timeout:
                break
            packets += 1
            try:
                lines = raw.decode('ascii').split('\r\n')
                headers = dict(line.split(':', 1) for line in lines[1:] if ':' in line)
                headers = {key.strip().lower(): value.strip() for key, value in headers.items()}
                location = urlsplit(headers.get('location', ''))
                ip = address(location.hostname)
                if (not lines[0].startswith('HTTP/1.1 200') or ip != address(sender[0])
                        or location.scheme != 'http' or location.port != 1400
                        or location.path != '/xml/device_description.xml' or location.query or location.fragment
                        or location.username is not None or location.password is not None
                        or headers.get('st') != 'urn:schemas-upnp-org:device:ZonePlayer:1'):
                    continue
                if ip not in result:
                    result.append(ip)
            except (ValueError, TypeError, UnicodeError):
                continue
    return result


def groups(tree, seed):
    raw = tree.findtext('{' + NS + '}Body/{' + SERVICE + '}GetZoneGroupStateResponse/ZoneGroupState')
    topology = xml((raw or '').encode())
    result, identities, seen = [], set(), False
    for group in topology.findall('.//ZoneGroup'):
        members = group.findall('ZoneGroupMember')
        if len(members) > MAX_PLAYERS:
            raise ValueError('Sonos household is too large.')
        for member in members:
            location = urlsplit(member.get('Location', ''))
            if location.hostname == seed:
                seen = True
        coordinator = group.get('Coordinator')
        matches = [member for member in members if member.get('UUID') == coordinator]
        if len(matches) != 1 or not re.fullmatch(r'RINCON_[A-Fa-f0-9]{12,24}', coordinator or ''):
            raise ValueError('Invalid Sonos group coordinator.')
        member = matches[0]
        location = urlsplit(member.get('Location', ''))
        ip = address(location.hostname)
        name = member.get('ZoneName', '').strip()
        if (location.scheme != 'http' or location.port != 1400 or location.username is not None
                or location.password is not None or location.path != '/xml/device_description.xml'
                or location.query or location.fragment or not 1 <= len(name) <= 80
                or any(ord(char) < 32 for char in name) or ip in identities):
            raise ValueError('Invalid Sonos group.')
        identities.add(ip)
        suffix = ' + ' + str(len(members) - 1) if len(members) > 1 else ''
        result.append({'address': ip, 'name': name[:80 - len(suffix)] + suffix,
                       'coordinator': coordinator})
    if not seen or not result or len(result) > MAX_PLAYERS:
        raise ValueError('Unverified Sonos household.')
    return tuple(result)


class SonosDiscovery:
    def __init__(self, seeds=(), *, get=fetch, search=ssdp, clock=time.monotonic, start=True):
        self.seeds, self.get, self.search, self.clock = tuple(seeds), get, search, clock
        self.lock, self.closed = threading.Lock(), threading.Event()
        self.cached, self.seen = (), None
        if start:
            threading.Thread(target=self.run, name='alexa-sonos-discovery', daemon=True).start()

    def close(self):
        self.closed.set()

    def snapshot(self):
        with self.lock:
            return self.cached if self.seen is not None and 0 <= self.clock() - self.seen < EXPIRY_SECONDS else ()

    def refresh(self):
        # A known device is only a discovery seed, not a room-specific selector.
        candidates = list(dict.fromkeys([row['address'] for row in self.snapshot()] + list(self.seeds)))[:4]
        for attempt in range(2):
            for ip in candidates:
                try:
                    description = self.get(ip)
                    ns = '{urn:schemas-upnp-org:device-1-0}'
                    device = description.find(ns + 'device')
                    if (device is None or device.findtext(ns + 'manufacturer') != 'Sonos, Inc.'
                            or device.findtext(ns + 'deviceType') != 'urn:schemas-upnp-org:device:ZonePlayer:1'):
                        continue
                    found = groups(self.get(ip, True), ip)
                    with self.lock:
                        self.cached, self.seen = found, self.clock()
                    return True
                except ERRORS:
                    continue
            if attempt == 0:
                try:
                    candidates = self.search()[:4]
                except ERRORS:
                    candidates = []
        return False

    def run(self):
        while not self.closed.is_set():
            self.refresh()
            self.closed.wait(REFRESH_SECONDS)
