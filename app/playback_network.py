"""Ephemeral, bounded observations of Arrify playback requests and audio egress."""
from collections import OrderedDict
import ipaddress
import math
import threading
import time

WINDOW = 10
MAX_USERS = 4096


class PlaybackNetwork:
    def __init__(self, trusted_proxies='', clock=time.monotonic):
        self.trusted = tuple(ipaddress.ip_network(x.strip()) for x in trusted_proxies.split(',') if x.strip())
        self.clock = clock
        self.started = math.ceil(clock())
        self.lock = threading.Lock()
        self.addresses = OrderedDict()
        self.traffic = OrderedDict()

    def address(self, handler):
        try: peer = ipaddress.ip_address(handler.client_address[0])
        except (AttributeError, ValueError, IndexError): return None, None
        trusted = lambda address: any(address in network for network in self.trusted)
        if trusted(peer):
            value = handler.headers.get('X-Forwarded-For', '')
            if value and len(value) <= 2048:
                try:
                    chain = [ipaddress.ip_address(x.strip()) for x in value.split(',')]
                    # Proxies append the real peer. Never trust a client-supplied leftmost value.
                    for address in reversed(chain):
                        if not trusted(address): return str(address), 'forwarded_for'
                except ValueError: pass
        return str(peer), 'socket_peer'

    def observe(self, uid, source, owner, epoch, handler):
        address, origin = self.address(handler)
        if not owner or address is None: return
        now = self.clock()
        with self.lock:
            self._prune(now)
            key = (uid, source)
            self.addresses[key] = (owner, epoch, address, origin, now)
            self.addresses.move_to_end(key)
            if len(self.addresses) > MAX_USERS: self.addresses.popitem(last=False)

    def client(self, uid, source, owner, epoch):
        with self.lock:
            self._prune(self.clock())
            record = self.addresses.get((uid, source))
            if record and record[:2] == (owner, epoch): return record[2:4]
        return None, None

    def _prune(self, now):
        while self.addresses and next(iter(self.addresses.values()))[-1] <= now - 60:
            self.addresses.popitem(last=False)
        while self.traffic and math.floor(next(iter(self.traffic.values()))[0]) < math.floor(now) - WINDOW:
            self.traffic.popitem(last=False)

    def sent(self, uid, count):
        if count <= 0: return
        now = self.clock(); second = math.floor(now)
        with self.lock:
            self._prune(now)
            buckets = self.traffic.get(uid, (now, {}))[1]
            buckets = {s: n for s, n in buckets.items() if s >= second - WINDOW}
            buckets[second] = buckets.get(second, 0) + count
            self.traffic[uid] = (now, buckets)
            self.traffic.move_to_end(uid)
            if len(self.traffic) > MAX_USERS: self.traffic.popitem(last=False)

    def bandwidth(self, uid):
        now = self.clock(); end = math.floor(now)
        with self.lock:
            self._prune(now)
            if end - self.started < WINDOW: return None, None
            buckets = self.traffic.get(uid, (now, {}))[1]
            count = sum(n for s, n in buckets.items() if end - WINDOW <= s < end)
            return count, count * 8 / WINDOW

    def forget(self, uid):
        with self.lock:
            self.traffic.pop(uid, None)
            for key in list(self.addresses):
                if key[0] == uid: del self.addresses[key]


def observe_music(handler, uid, data):
    network = getattr(handler.server, 'playback_network', None)
    if network is None or not data or data.get('action') != 'heartbeat': return
    with handler.server.accounts.lock:
        state = handler.server.listening.load(uid); d = state['listening']
        if (d.get('owner') == data.get('device_id') and d.get('epoch') == data.get('owner_epoch')
                and d.get('intent') == data.get('intent') and state.get('current') == data.get('expected_current')):
            network.observe(uid, 'library', d['owner'], d['epoch'], handler)


def observe_provider(handler, uid, provider, data, result):
    network = getattr(handler.server, 'playback_network', None)
    if network is None or data.get('action') not in ('start', 'heartbeat'): return
    d = result.get(provider + '_playback', {})
    if d.get('device_id') == data.get('device_id'):
        network.observe(uid, 'apple_music' if provider == 'apple' else 'spotify', d['device_id'], d.get('epoch'), handler)
