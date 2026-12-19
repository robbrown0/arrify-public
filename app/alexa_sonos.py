"""Optional, read-only Sonos observations of this server's Alexa audio.

Only administrator-configured LAN addresses are queried. No discovery, playback
controls, queue changes, media downloads, or signed URLs in exported telemetry.
"""
import http.client
import hashlib
import ipaddress
import re
import socket
import threading
import time
from concurrent.futures import ThreadPoolExecutor, wait
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree

SERVICE = 'urn:schemas-upnp-org:service:AVTransport:1'
PATH = '/MediaRenderer/AVTransport/Control'
NETWORKS = tuple(ipaddress.ip_network(n) for n in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))
POLL_SECONDS = 5
FRESH_SECONDS = 20
PLAYER_TIMEOUT = 1.5
XML_LIMIT = 65536


def players(value):
    if value is None:
        return ()
    if not isinstance(value, list) or len(value) > 4:
        raise ValueError('Configure at most four Sonos observers.')
    result = []
    for row in value:
        if not isinstance(row, dict) or set(row) != {'address', 'name'}:
            raise ValueError('Configure a Sonos address and room name.')
        address, name = row['address'], row['name']
        if not isinstance(address, str) or not isinstance(name, str):
            raise ValueError('Invalid Sonos observer.')
        ip = ipaddress.IPv4Address(address)
        if not any(ip in network for network in NETWORKS) or not 1 <= len(name.strip()) <= 80 or any(ord(c) < 32 for c in name):
            raise ValueError('Use a private LAN IPv4 address and room name.')
        if any(previous['address'] == address for previous in result):
            raise ValueError('Duplicate Sonos observer.')
        result.append({'address': address, 'name': name.strip()})
    return tuple(result)


def seconds(value):
    if not re.fullmatch(r'\d{1,6}:[0-5]\d:[0-5]\d', value or ''):
        return 0
    hours, minutes, secs = map(int, value.split(':'))
    return hours * 3600 + minutes * 60 + secs


def query(address, action, deadline):
    if action not in ('GetPositionInfo', 'GetTransportInfo'):
        raise ValueError('Only read-only Sonos actions are allowed.')
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError()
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
        # A slow-drip HTTP header/body must not extend the overall player limit.
        timer = threading.Timer(remaining, abort)
        timer.daemon = True
        timer.start()
        body = ('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
                '<s:Body><u:' + action + ' xmlns:u="' + SERVICE + '">'
                '<InstanceID>0</InstanceID></u:' + action + '></s:Body></s:Envelope>')
        connection.request('POST', PATH, body=body.encode(), headers={
            'Content-Type': 'text/xml; charset="utf-8"', 'SOAPACTION': '"' + SERVICE + '#' + action + '"'})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError('Sonos observation unavailable.')
        raw = response.read(XML_LIMIT + 1)
        if len(raw) > XML_LIMIT or b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper() or b'\x00' in raw:
            raise ValueError('Invalid Sonos response.')
        root = ElementTree.fromstring(raw)
        result = root.find('{http://schemas.xmlsoap.org/soap/envelope/}Body/{' + SERVICE + '}' + action + 'Response')
        if result is None:
            raise ValueError('Invalid Sonos response.')
        return {node.tag: node.text or '' for node in result}
    finally:
        if timer:
            timer.cancel()
        connection.close()


class SonosObserver:
    def __init__(self, playback, origin, configured, get=query, clock=time.time, monotonic=time.monotonic,
                 discovery=None):
        self.playback, self.origin, self.configured = playback, urlsplit(origin), players(configured)
        self.discovery = discovery
        self.workers = ThreadPoolExecutor(max_workers=4, thread_name_prefix='sonos-observe') if discovery else None
        self.cursor = 0
        self.get, self.clock, self.monotonic = get, clock, monotonic
        self.lock, self.next_poll, self.cached = threading.Lock(), 0, []

    @property
    def players(self):
        return self.discovery.snapshot() if self.discovery else self.configured

    def close(self):
        if self.discovery:
            self.discovery.close()
        if self.workers:
            self.workers.shutdown(wait=False, cancel_futures=True)

    def observations(self, *, include_stopped=False):
        current = self.players
        if not self.workers:
            observed = []
            for player in current:
                try:
                    row = self.observe(player, include_stopped=include_stopped)
                    if row:
                        observed.append(row)
                except (OSError, ValueError, TypeError, KeyError, PermissionError,
                        http.client.HTTPException, ElementTree.ParseError):
                    pass
            return observed
        # One unreachable group must not use every other group's finish window.
        # Every request gets the same absolute deadline, including queued jobs.
        if current:
            offset = self.cursor % len(current)
            current = current[offset:] + current[:offset]
            # Rotate even when the shared deadline excludes late jobs, so an
            # unreachable set of rooms cannot permanently starve another room.
            self.cursor = (offset + 4) % len(current)
        deadline = self.monotonic() + 3
        futures = [self.workers.submit(self.observe, player, include_stopped=include_stopped, deadline=deadline)
                   for player in current]
        done, pending = wait(futures, timeout=3)
        for future in pending:
            future.cancel()
        observed = []
        for future in done:
            try:
                row = future.result()
                if row:
                    observed.append(row)
            except (OSError, ValueError, TypeError, KeyError, PermissionError,
                    http.client.HTTPException, ElementTree.ParseError):
                pass
        return observed

    def observe(self, player, *, include_stopped=False, include_starting=False, deadline=None):
        limit = self.monotonic() + PLAYER_TIMEOUT
        deadline = limit if deadline is None else min(deadline, limit)
        position = self.get(player['address'], 'GetPositionInfo', deadline)
        uri = urlsplit(position.get('TrackURI', ''))
        if (uri.scheme != 'https' or uri.username is not None or uri.password is not None or uri.fragment
                or (uri.hostname, uri.port or 443) != (self.origin.hostname, self.origin.port or 443)):
            return None
        match = re.fullmatch(r'/api/v1/alexa/audio/([0-9]{1,16})\.mp3', uri.path)
        params = parse_qs(uri.query, keep_blank_values=True)
        if not match or set(params) != {'grant'} or len(params['grant']) != 1:
            return None
        tid = int(match[1])
        # A buffered track may outlive URL expiry. Revocation and current-item
        # fencing still apply; the observer never uses this URL to fetch audio.
        claims = self.playback.stream_claims(params['grant'][0], tid, 'audio', check_expiry=False)
        transport = self.get(player['address'], 'GetTransportInfo', deadline)
        states = {'PLAYING': 'playing', 'PAUSED_PLAYBACK': 'paused'}
        if include_stopped:
            states['STOPPED'] = 'stopped'
        if include_starting:
            states['TRANSITIONING'] = 'starting'
        state = states.get(transport.get('CurrentTransportState'))
        if state is None:
            return None
        result = {'claims': {key: claims[key] for key in ('u', 'f', 'd', 't', 'item')},
                'device': player['name'], 'address': player['address'], 'state': state,
                'position': seconds(position.get('RelTime')), 'duration': seconds(position.get('TrackDuration')),
                'seen': self.clock()}
        if include_stopped:
            result['uri_digest'] = hashlib.sha256(position['TrackURI'].encode()).hexdigest()
        return result

    def snapshot(self):
        if self.players and self.monotonic() >= self.next_poll and self.lock.acquire(blocking=False):
            try:
                if self.monotonic() >= self.next_poll:
                    self.cached = self.observations()
                    self.next_poll = self.monotonic() + POLL_SECONDS
            finally:
                self.lock.release()
        now = self.clock()
        # Polling does not renew cached observations or user presence. Check
        # authorization on every read, including reads inside the poll interval.
        return [dict(row) for row in self.cached if 0 <= now - row['seen'] < FRESH_SECONDS
                and self.playback.item_valid(row['claims'])]
