"""Background, read-only proof of native Arrify playback on Sonos groups.

HTTP snapshots read a bounded cache. Audio requests, programmed-radio usage
reports and stored queues never assert that a receiver is currently playing.
No player controls, media fetches or credential-bearing URLs leave this module.
"""
from concurrent.futures import CancelledError, ThreadPoolExecutor, wait
import http.client
import re
import sqlite3
import threading
import time
from urllib.parse import parse_qs, unquote, urlsplit
from xml.etree import ElementTree as E

from .alexa_sonos import query, seconds, PLAYER_TIMEOUT, FRESH_SECONDS, POLL_SECONDS
from .alexa_sonos_discovery import address, MAX_PLAYERS, SonosDiscovery

DIDL = '{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}'
UPNP = '{urn:schemas-upnp-org:metadata-1-0/upnp/}'
UUID = re.compile(r'RINCON_[A-Fa-f0-9]{12,24}')
ERRORS = (OSError, ValueError, TypeError, KeyError, LookupError, PermissionError,
          http.client.HTTPException, E.ParseError, sqlite3.Error, CancelledError)
CREATION_LOCK = threading.Lock()


class NativeSonosObserver:
    def __init__(self, service, discovery, *, get=query, clock=time.time,
                 monotonic=time.monotonic, start=True, owns_discovery=False):
        self.service, self.discovery = service, discovery
        self.owns_discovery = owns_discovery
        self.origin = urlsplit(service.auth.origin)
        self.get, self.clock, self.monotonic = get, clock, monotonic
        self.lock, self.closed = threading.Lock(), threading.Event()
        self.cached, self.cursor, self.inflight = [], 0, []
        self.workers = ThreadPoolExecutor(max_workers=4, thread_name_prefix='native-sonos-observe')
        if start:
            threading.Thread(target=self.run, name='native-sonos-observe', daemon=True).start()

    def close(self):
        self.closed.set()
        if self.owns_discovery:
            self.discovery.close()
        self.workers.shutdown(wait=False, cancel_futures=True)

    def players(self):
        result = {}
        for row in self.discovery.snapshot()[:MAX_PLAYERS]:
            try:
                coordinator, ip, name = row['coordinator'], address(row['address']), row['name']
                if (not UUID.fullmatch(coordinator) or not isinstance(name, str)
                        or not 1 <= len(name) <= 80 or any(ord(c) < 32 for c in name)
                        or coordinator in result):
                    continue
                result[coordinator] = {'coordinator': coordinator, 'address': ip, 'name': name}
            except ERRORS:
                continue
        return result

    def link(self, raw, tid, role):
        """Authenticate this server's current media link without fetching it."""
        uri = urlsplit(raw)
        if (uri.scheme != 'https' or uri.username is not None or uri.password is not None
                or uri.fragment or (uri.hostname, uri.port or 443)
                != (self.origin.hostname, self.origin.port or 443)
                or uri.path != '/api/v1/sonos/' + role + '/' + str(tid)
                + ('.mp3' if role == 'audio' else '')):
            raise ValueError('Not this server\'s Sonos media.')
        params = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
        if set(params) != {'grant'} or len(params['grant']) != 1:
            raise ValueError('Invalid native Sonos media link.')
        grant = params['grant'][0]
        user = self.service.playback.stream_identity(grant, tid, role, check_expiry=False)
        return user, self.service.a.digest(grant)

    def current(self, position):
        raw = position.get('TrackURI', '')
        if not isinstance(raw, str) or not 1 <= len(raw) <= 4096:
            raise ValueError('Missing current Sonos item.')
        uri = urlsplit(raw)
        if uri.scheme == 'https':
            match = re.fullmatch(r'/api/v1/sonos/audio/([1-9][0-9]{0,15})\.mp3', uri.path)
            if not match:
                raise ValueError('Not native Sonos audio.')
            tid = int(match[1])
            user, proof = self.link(raw, tid, 'audio')
            return tid, user, proof, 'audio'
        if uri.scheme != 'x-sonos-http' or uri.netloc or uri.fragment or not uri.path.endswith('.mp3'):
            raise ValueError('Not native Sonos playback.')
        params = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
        if (not set(params) <= {'sid', 'flags', 'sn'} or 'sid' not in params
                or any(len(values) != 1 or not re.fullmatch(r'[0-9]{1,10}', values[0])
                       for values in params.values())):
            raise ValueError('Invalid native Sonos transport item.')
        kind, ident = self.service.unpack(unquote(uri.path[:-4]))
        if kind != 'track' or not re.fullmatch(r'[1-9][0-9]{0,15}', ident):
            raise ValueError('Not this server\'s Sonos track.')
        tid = int(ident)
        metadata = position.get('TrackMetaData', '')
        if (not isinstance(metadata, str) or len(metadata) > 65536 or '\x00' in metadata
                or '<!DOCTYPE' in metadata.upper() or '<!ENTITY' in metadata.upper()):
            raise ValueError('Invalid current Sonos metadata.')
        root = E.fromstring(metadata)
        if root.tag != DIDL + 'DIDL-Lite' or len(root) != 1 or root[0].tag != DIDL + 'item':
            raise ValueError('Ambiguous current Sonos item.')
        item = root[0]
        resources, artwork = item.findall(DIDL + 'res'), item.findall(UPNP + 'albumArtURI')
        if (len(resources) != 1 or resources[0].text != raw or len(artwork) != 1
                or item.findtext(UPNP + 'class') != 'object.item.audioItem.musicTrack'):
            raise ValueError('Unverified native Sonos item.')
        user, proof = self.link(artwork[0].text or '', tid, 'artwork')
        return tid, user, proof, 'artwork'

    def observe(self, player, deadline):
        deadline = min(deadline, self.monotonic() + PLAYER_TIMEOUT)
        first = self.get(player['address'], 'GetPositionInfo', deadline)
        tid, user, proof, role = self.current(first)
        transport = self.get(player['address'], 'GetTransportInfo', deadline)
        state = {'PLAYING': 'playing', 'PAUSED_PLAYBACK': 'paused'}.get(transport.get('CurrentTransportState'))
        if state is None or transport.get('CurrentTransportStatus') != 'OK':
            return None
        last = self.get(player['address'], 'GetPositionInfo', deadline)
        if first.get('TrackURI') != last.get('TrackURI') or self.current(last) != (tid, user, proof, role):
            return None
        current = self.players().get(player['coordinator'])
        if current is None or current['address'] != player['address']:
            return None
        return {'user_id': user['id'], 'family': user['family'], 'track': tid,
                'proof': proof, 'role': role, 'coordinator': player['coordinator'],
                'address': player['address'], 'device': current['name'], 'state': state,
                'position': seconds(last.get('RelTime')), 'duration': seconds(last.get('TrackDuration')),
                'seen': self.clock()}

    def refresh(self):
        # A previous bounded batch may still be finishing local authorization.
        # Do not accumulate executor jobs behind a blocked account lock.
        self.inflight = [future for future in self.inflight if not future.done()]
        if self.inflight:
            return
        players = list(self.players().values())
        if players:
            offset = self.cursor % len(players)
            players = players[offset:] + players[:offset]
            self.cursor = (offset + 4) % len(players)
        deadline = self.monotonic() + 3
        futures = [self.workers.submit(self.observe, player, deadline) for player in players]
        done, pending = wait(futures, timeout=3)
        for future in pending:
            future.cancel()
        self.inflight = [future for future in pending if not future.done()]
        observed = []
        for future in done:
            try:
                row = future.result()
                if row:
                    observed.append(row)
            except ERRORS:
                pass
        with self.lock:
            self.cached = observed

    def valid(self, row):
        with self.service.a.lock:
            found = self.service.a.db.execute('''SELECT 1 FROM sonos_media_links
                WHERE digest=? AND family=? AND track=? AND role=?''',
                (row['proof'], row['family'], row['track'], row['role'])).fetchone()
            return bool(found and self.service.auth.family_valid(row['user_id'], row['family']))

    def snapshot(self):
        """Cache and local authorization only; never perform a network read."""
        now, players = self.clock(), self.players()
        with self.lock:
            cached = [dict(row) for row in self.cached]
        result = []
        for row in cached:
            current = players.get(row['coordinator'])
            if (current and current['address'] == row['address']
                    and 0 <= now - row['seen'] < FRESH_SECONDS and self.valid(row)):
                row['device'] = current['name']
                result.append(row)
        return result

    def run(self):
        while not self.closed.is_set():
            try:
                self.refresh()
            except ERRORS:
                with self.lock:
                    self.cached = []
            self.closed.wait(POLL_SECONDS)


def observer(server):
    service = getattr(server, 'sonos', None)
    if service is None:
        return None
    with CREATION_LOCK:
        current = getattr(service, '_edgewatch_observer', None)
        if current is None:
            discovery = getattr(getattr(getattr(server, 'alexa', None), 'sonos', None), 'discovery', None)
            owns_discovery = discovery is None
            if owns_discovery:
                discovery = SonosDiscovery()
            current = NativeSonosObserver(service, discovery, owns_discovery=owns_discovery)
            service._edgewatch_observer = current
        return current


def sessions(server):
    from .edgewatch import item, PREFIX, MUSIC_WINDOW
    current = observer(server)
    if current is None:
        return []
    result = []
    for observed in current.snapshot():
        with server.accounts.lock:
            user = server.accounts.db.execute('''SELECT u.id,u.username,
                coalesce(nullif(p.display_name,''),u.username) display_name FROM users u
                LEFT JOIN profiles p ON p.user_id=u.id
                WHERE u.id=? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (observed['user_id'],)).fetchone()
        with server.library.index_lock:
            source = server.library.tracks.get(observed['track'])
            track = dict(source) if source else None
        if user is None or track is None:
            continue
        identity = observed['coordinator'] + ':' + observed['proof']
        row = item(user, 'music', 'sonos', track['id'], track.get('title'), track.get('artist'),
            track.get('album'), observed['device'], observed['state'], observed['position'],
            observed['duration'] or track.get('duration'), observed['seen'], MUSIC_WINDOW,
            identity, f'{PREFIX}/artwork/{user["id"]}/music/{track["id"]}', 'Sonos')
        row.update(client_type='sonos', client_ip=observed['address'], client_ip_source='sonos_receiver',
                   encoding='MP3', encoding_source='delivery_format')
        result.append(row)
    return result
