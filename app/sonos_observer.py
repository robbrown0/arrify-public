"""Background, read-only proof of native Arrify playback on Sonos groups.

HTTP snapshots read a bounded cache. Audio requests, programmed-radio usage
reports and stored queues never assert that a receiver is currently playing.
No player controls, media fetches or credential-bearing URLs leave this module.
"""
from concurrent.futures import CancelledError, ThreadPoolExecutor, wait
import http.client
import json
import re
import sqlite3
import threading
import time
from urllib.parse import parse_qs, unquote, urlsplit
from xml.etree import ElementTree as E

from .alexa_sonos import query, seconds, PLAYER_TIMEOUT, FRESH_SECONDS, POLL_SECONDS
from .alexa_sonos_discovery import address, MAX_PLAYERS, SonosDiscovery
from .alexa_sonos_native_program import (xml as program_xml, REFERENCE, RINCON,
    NativeProgramBinding, validate_reference)

DIDL = '{urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/}'
UPNP = '{urn:schemas-upnp-org:metadata-1-0/upnp/}'
UUID = re.compile(r'RINCON_[A-Fa-f0-9]{12,24}')
ERRORS = (OSError, ValueError, TypeError, KeyError, LookupError, PermissionError,
          http.client.HTTPException, E.ParseError, sqlite3.Error, CancelledError, RecursionError)
CREATION_LOCK = threading.Lock()


def program_media(ip, deadline):
    """One fixed read-only action, sharing the observer's original deadline."""
    from .alexa_sonos_queue_client import call
    return call(ip, 'GetMediaInfo', {}, deadline)


def account_household(ip, service_id, origin, deadline):
    # Fixed read-only receiver properties; never fetch artwork or follow a URL.
    from .alexa_sonos_native_handoff import household, registered_service
    base = household(ip, deadline)
    if not registered_service(ip, service_id, origin, deadline):
        raise ValueError('The receiver service belongs to another server.')
    return base


class NativeSonosObserver:
    def __init__(self, service, discovery, *, get=query, clock=time.time,
                 monotonic=time.monotonic, start=True, owns_discovery=False, get_media=program_media, get_account_household=account_household):
        self.service, self.discovery = service, discovery
        self.owns_discovery = owns_discovery
        self.origin = urlsplit(service.auth.origin)
        self.get, self.clock, self.monotonic = get, clock, monotonic
        self.get_media = get_media
        self.get_account_household = get_account_household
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
        tid, item, _ = self.transport_item(position)
        user, proof = self.link(item.findtext(UPNP + 'albumArtURI') or '', tid, 'artwork')
        return tid, user, proof, 'artwork'

    def transport_item(self, position):
        raw = position.get('TrackURI', '')
        if not isinstance(raw, str) or not 1 <= len(raw) <= 4096:
            raise ValueError('Missing current Sonos item.')
        uri = urlsplit(raw)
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
        return tid, item, params

    def wrapped_item(self, position):
        tid, item, params = self.transport_item(position)
        if (set(params) != {'sid', 'flags', 'sn'} or int(params['sid'][0]) == 0
                or any(int(value[0]) > 4294967295 for value in params.values())):
            raise ValueError('Missing native service account reference.')
        art = item.findtext(UPNP + 'albumArtURI') or ''
        if len(art) > 16384 or any(ord(c) < 32 for c in art):
            raise ValueError('Invalid local artwork reference.')
        uri = urlsplit(art)
        query = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=3)
        if (uri.scheme or uri.netloc or uri.fragment or uri.path != '/getaa'
                or set(query) != {'s', 'u'} or query['s'] != ['1']
                or query['u'] != [position['TrackURI']]):
            raise ValueError('Not the current item local artwork reference.')
        return tid, int(params['sid'][0]), int(params['sn'][0])

    def wrapped_current(self, position, player, deadline):
        """Observation-only account proof; current() still requires signed media.

        Queue playback can replace signed artwork with /getaa?s=1&u=<TrackURI>.
        Only an independently captured account receipt, the receiver's physical
        household and current service endpoint, and an issued track grant can
        attribute that item. This proof never authorizes handoff or controls.
        """
        tid, service_id, serial = self.wrapped_item(position)
        base = self.get_account_household(player['address'], service_id, self.service.auth.origin, deadline)
        if self.monotonic() >= deadline:
            raise TimeoutError('Sonos observation deadline elapsed.')
        if not self.service.a.lock.acquire(timeout=max(0, min(.05, deadline - self.monotonic()))):
            raise TimeoutError('Account observation unavailable.')
        try:
            rows = self.service.a.db.execute('''SELECT family,uid,binding FROM sonos_program_accounts
                WHERE household=? LIMIT 65''', (self.service.a.digest(base),)).fetchall()
            if len(rows) > 64:
                raise ValueError('Ambiguous native account receipts.')
            matches = []
            for row in rows:
                binding = NativeProgramBinding(**json.loads(row['binding']))
                if binding.service_id != service_id or binding.serial != serial:
                    continue
                if binding.family != row['family'] or binding.user_id != row['uid']:
                    raise ValueError('Invalid saved account receipt.')
                validate_reference(self, binding, base, user_id=row['uid'], historical=True)
                matches.append(row)
            if len(matches) != 1:
                raise ValueError('Native playback account is not uniquely verified.')
            row = matches[0]
            link = self.service.a.db.execute('''SELECT digest FROM sonos_media_links
                WHERE family=? AND track=? AND role='artwork' ORDER BY expires DESC,digest LIMIT 1''',
                (row['family'], tid)).fetchone()
            if link is None:
                raise ValueError('No authenticated artwork grant for this account and track.')
            return (tid, {'id': row['uid'], 'family': row['family']}, link['digest'], 'artwork'), self.service.a.digest(row['binding'])
        finally:
            self.service.a.lock.release()

    def origin_candidate(self, user, coordinator, deadline):
        legacy = getattr(getattr(getattr(self.service, 's', None), 'alexa', None), 'playback', None)
        if getattr(self.service, 'program_handoffs', None) is None or legacy is None:
            return False
        if not self.service.a.lock.acquire(timeout=max(0, min(.05, deadline - self.monotonic()))):
            return False
        try:
            return self.service.a.db.execute('''SELECT 1 FROM sonos_program_handoffs
                WHERE native_family=? AND uid=? AND coordinator=?
                AND phase IN ('uri_sent','play_sent','confirmed') AND expires>? LIMIT 1''',
                (user['family'], user['id'], coordinator, self.clock())).fetchone() is not None
        except ERRORS:
            return False
        finally:
            self.service.a.lock.release()

    def origin_record(self, ident, user, coordinator, deadline=None):
        """Local provenance authorization; never a playback or control signal."""
        store = getattr(self.service, 'program_handoffs', None)
        wait = .05 if deadline is None else max(0, min(.05, deadline - self.monotonic()))
        legacy = getattr(getattr(getattr(self.service, 's', None), 'alexa', None), 'playback', None)
        if store is None or legacy is None or not self.service.a.lock.acquire(timeout=wait):
            return None
        try:
            record = store.read(ident)
            if (record is None or record['uid'] != user['id'] or record['native_family'] != user['family']
                    or record['coordinator'] != coordinator):
                return None
            container = store.container(record)
            store.resolve(user, container)
            raw = record['evidence']
            if not isinstance(raw, str) or len(raw) > 65536:
                return None
            evidence = json.loads(raw)
            binding, target = evidence['binding'], evidence['target']
            household = self.service.a.db.execute('SELECT household FROM sonos_families WHERE family=?',
                                                 (user['family'],)).fetchone()
            descriptor = REFERENCE.fullmatch(binding['descriptor'])
            if (binding['user_id'] != user['id'] or binding['family'] != user['family']
                    or household is None or household['household'] != record['household']
                    or binding['seeded_household_digest'] != record['household']
                    or descriptor is None or type(binding['service_id']) is not int
                    or int(descriptor[1]) != int(descriptor[2])
                    or int(descriptor[1]) != binding['service_id'] * 256 + 7):
                return None
            return container, binding, target
        except ERRORS:
            return None
        finally:
            self.service.a.lock.release()

    def program_origin(self, user, coordinator, media, deadline):
        raw = media.get('CurrentURI', '')
        if not isinstance(raw, str) or not 1 <= len(raw) <= 4096:
            return None
        uri = urlsplit(raw)
        if uri.scheme != 'x-sonosapi-radio' or uri.netloc or uri.fragment:
            return None
        container = unquote(uri.path)
        kind, ident = self.service.unpack(container)
        if kind != 'alexa-program' or not re.fullmatch(r'[a-f0-9]{32}', ident):
            return None
        resolved = self.origin_record(ident, user, coordinator, deadline)
        if resolved is None:
            return None
        expected, binding, target = resolved
        params = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
        query = dict(binding['query'])
        if (expected != container or raw != target['CurrentURI']
                or set(params) != {'sid', 'flags', 'sn'} or len(binding['query']) != 3
                or set(query) != set(params) or type(binding['serial']) is not int
                or any(len(values) != 1 or values[0] != query[key]
                    or not re.fullmatch(r'[0-9]{1,10}', values[0]) or int(values[0]) > 4294967295
                    for key, values in params.items())
                or int(params['sid'][0]) != binding['service_id']
                or int(params['sn'][0]) != binding['serial']):
            return None
        item = program_xml(media.get('CurrentURIMetaData', ''))
        descriptors = item.findall(DIDL + 'desc')
        if (len(descriptors) != 1 or descriptors[0].attrib != {'id': 'cdudn', 'nameSpace': RINCON}
                or descriptors[0].text != binding['descriptor']
                or unquote(item.get('id', '')) != binding['item_prefix'] + container
                or item.get('parentID') != binding['parent_id'] or item.get('restricted') != binding['restricted']
                or item.findtext(UPNP + 'class') != 'object.item.audioItem.audioBroadcast'):
            return None
        return {'id': ident, 'uri': self.service.a.digest(raw),
                'descriptor': self.service.a.digest(descriptors[0].text)}

    def observed_origin(self, player, user, current, track_uri, deadline):
        if self.monotonic() >= deadline or not self.origin_candidate(user, player['coordinator'], deadline):
            return None
        try:
            first = self.program_origin(user, player['coordinator'], self.get_media(player['address'], deadline), deadline)
            if first is None or self.monotonic() >= deadline:
                return None
            # A normal Sonos selection of the same recording can keep TrackURI
            # unchanged. Fence the opaque programme source on both sides too.
            position = self.get(player['address'], 'GetPositionInfo', deadline)
            if (position.get('TrackURI') != track_uri or self.current(position) != current
                    or self.monotonic() >= deadline):
                return None
            last = self.program_origin(user, player['coordinator'], self.get_media(player['address'], deadline), deadline)
            return first if first == last and self.monotonic() < deadline else None
        except ERRORS:
            return None

    def valid_origin(self, row):
        try:
            proof = row['origin']
            resolved = self.origin_record(proof['id'], {'id': row['user_id'], 'family': row['family']}, row['coordinator'])
            return bool(resolved and self.service.a.digest(resolved[2]['CurrentURI']) == proof['uri']
                        and self.service.a.digest(resolved[1]['descriptor']) == proof['descriptor'])
        except ERRORS:
            return False

    def observe(self, player, deadline):
        deadline = min(deadline, self.monotonic() + PLAYER_TIMEOUT)
        first = self.get(player['address'], 'GetPositionInfo', deadline)
        account_proof = None
        try:
            current = self.current(first)
        except ValueError:
            current, account_proof = self.wrapped_current(first, player, deadline)
        tid, user, proof, role = current
        transport = self.get(player['address'], 'GetTransportInfo', deadline)
        state = {'PLAYING': 'playing', 'PAUSED_PLAYBACK': 'paused'}.get(transport.get('CurrentTransportState'))
        if state is None or transport.get('CurrentTransportStatus') != 'OK':
            return None
        last = self.get(player['address'], 'GetPositionInfo', deadline)
        if first.get('TrackURI') != last.get('TrackURI'):
            return None
        if account_proof:
            if self.wrapped_item(first) != self.wrapped_item(last):
                return None
        elif self.current(last) != current:
            return None
        if self.monotonic() >= deadline:
            return None
        seen = self.clock()
        origin = None if account_proof else self.observed_origin(player, user, current, last.get('TrackURI'), deadline)
        current = self.players().get(player['coordinator'])
        if current is None or current['address'] != player['address']:
            return None
        result = {'user_id': user['id'], 'family': user['family'], 'track': tid,
                'proof': proof, 'role': role, 'coordinator': player['coordinator'],
                'address': player['address'], 'device': current['name'], 'state': state,
                'position': seconds(last.get('RelTime')), 'duration': seconds(last.get('TrackDuration')),
                'seen': seen}
        if account_proof:
            result['account_proof'] = account_proof
        if origin:
            result['origin'] = origin
        return result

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
            if row.get('account_proof'):
                account = self.service.a.db.execute(
                    '''SELECT r.binding,r.household,f.household seeded FROM sonos_program_accounts r
                    JOIN sonos_families f ON f.family=r.family WHERE r.family=? AND r.uid=?''',
                    (row['family'], row['user_id'])).fetchone()
                if account is None or self.service.a.digest(account['binding']) != row['account_proof']:
                    return False
                binding = json.loads(account['binding'])
                if (binding.get('household_digest') != account['household']
                        or binding.get('seeded_household_digest') != account['seeded']):
                    return False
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
                if row.get('origin') and not self.valid_origin(row):
                    row.pop('origin')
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
        row.update(client_type='alexa' if observed.get('origin') else 'sonos',
                   client_ip=observed['address'], client_ip_source='sonos_receiver',
                   encoding='MP3', encoding_source='delivery_format')
        result.append(row)
    return result
