"""Opt-in Sonos handoffs when its Alexa renderer ignores AudioPlayer ENQUEUE.

Only configured LAN players holding a live, signed item can be controlled. The
first transfer requires a fresh PlaybackFinished event and a stopped renderer;
later tracks use Sonos's next-URI slot. A pause or different source never starts
playback. Echo and unconfigured players retain the ordinary AudioPlayer path.
"""
import hashlib
import http.client
import json
import logging
import math
import re
import secrets
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree
from .alexa_sonos import PLAYER_TIMEOUT, query
from .alexa_sonos_control import control, metadata

FAILURES = (OSError, ValueError, TypeError, KeyError, PermissionError,
            http.client.HTTPException, ElementTree.ParseError)
CONTROLS = ('play', 'pause', 'stop', 'resume', 'next', 'previous', 'start_over',
            'repeat', 'shuffle_on', 'shuffle_off', 'loop_on', 'loop_off')


class PlayReplyMissing(http.client.RemoteDisconnected):
    """Play was transmitted, but getresponse did not receive its reply."""


class SonosContinuity:
    def __init__(self, playback, observer, *, send=control, get=query, clock=time.time,
                 monotonic=time.monotonic, start=True):
        self.p, self.a, self.observer = playback, playback.a, observer
        self.send, self.get, self.clock, self.monotonic = send, get, clock, monotonic
        self.lock, self.closed = threading.RLock(), threading.Event()
        self.prepared = {}
        self.prepared_at = {}
        self.duration_worker, self.duration_reads = None, {}
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_sonos_routes(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, address TEXT NOT NULL, renderer TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(family,device))''')
        if start and (self.addresses or observer.discovery):
            self.thread = threading.Thread(target=self.run, name='alexa-sonos-continuity', daemon=True)
            self.thread.start()

    def close(self):
        self.closed.set()
        with self.lock:
            if self.duration_worker:
                self.duration_worker.shutdown(wait=False, cancel_futures=True)

    def metadata_item(self, item):
        """Resolve only this authorized occurrence's duration, with bounded wait."""
        uri = urlsplit(item['url'])
        match = re.fullmatch(r'/api/v1/alexa/audio/([0-9]+)\.mp3', uri.path)
        query = parse_qs(uri.query)
        if (uri.scheme + '://' + uri.netloc != self.p.auth.origin or not match
                or set(query) != {'grant'} or len(query['grant']) != 1):
            raise ValueError('Invalid Sonos media item.')
        tid = int(match[1])
        claims = self.p.stream_claims(query['grant'][0], tid, 'audio')
        duration = item.get('durationInSeconds')
        if type(duration) is int and 0 < duration <= 86400:
            return item
        reader = getattr(self.p.s.library, 'technical', None)
        if not callable(reader) or self.closed.is_set():
            return item
        key = (tid, claims['item'])
        with self.lock:
            if self.closed.is_set():
                return item
            future = self.duration_reads.get(key)
            if future is None:
                # One worker and a bounded pending set keep a slow NAS from
                # consuming the voice/control workers or growing an unbounded
                # metadata backlog. Completed reads live only for an occurrence.
                if len(self.duration_reads) >= 64:
                    old = next((key for key, job in self.duration_reads.items() if job.done()), None)
                    if old is None:
                        return item
                    self.duration_reads.pop(old)
                if self.duration_worker is None:
                    self.duration_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix='sonos-audio-details')
                future = self.duration_worker.submit(reader, tid)
                self.duration_reads[key] = future
        try:
            details = future.result(timeout=0.15)
            duration = details.get('duration') if isinstance(details, dict) else None
        except Exception:
            # Metadata errors may contain private filenames. Playback continues
            # without a guessed duration; a slow read can finish before the next
            # observation and refresh the queued metadata then.
            duration = None
        if not self.p.item_valid(claims):
            raise PermissionError('The speaker item is no longer authorized.')
        if type(duration) in (int, float) and math.isfinite(duration) and 0 < duration <= 86400:
            return dict(item, durationInSeconds=max(1, round(duration)))
        return item

    @property
    def addresses(self):
        return {player['address']: player for player in self.observer.players}

    def run(self):
        while not self.closed.wait(1):
            try:
                self.tick()
            except FAILURES as error:
                # Exceptions can contain private URLs. Record only their class.
                logging.warning('Alexa Sonos continuity unavailable: %s', type(error).__name__)

    def state(self, claims):
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                (claims['f'], claims['d'])).fetchone()
        return json.loads(row['state']) if row else {}

    def transition(self, claims, action):
        return self.p._command({'id': claims['u'], 'family': claims['f']}, claims['d'], {
            'action': action, 'token': claims['item'], 'offset_ms': 0,
            'request_id': 'sonos-' + action + '-' + secrets.token_hex(12)})

    def observe(self, address, *, deadline=None, include_starting=False):
        return self.observer.observe(self.addresses[address], include_stopped=True,
                                     include_starting=include_starting, deadline=deadline)

    def unchanged(self, row):
        position = self.get(row['address'], 'GetPositionInfo', self.monotonic() + PLAYER_TIMEOUT)
        return hashlib.sha256(position.get('TrackURI', '').encode()).hexdigest() == row['uri_digest']

    def send_to(self, address, action, values):
        try:
            self.send(address, action, values, self.monotonic() + PLAYER_TIMEOUT)
        except FAILURES as error:
            # A lost SOAP reply does not prove the player rejected the action.
            # Never log its values: they can contain signed media URLs.
            logging.warning('Alexa Sonos control unconfirmed: action=%s error=%s',
                            action, type(error).__name__)
            raise

    def mark(self, claims, enabled):
        with self.a.transaction():
            self.a.db.execute('UPDATE alexa_sonos_routes SET enabled=? WHERE family=? AND device=?',
                (int(enabled), claims['f'], claims['d']))

    def routes(self, family, device):
        with self.a.lock:
            return list(self.a.db.execute('''SELECT * FROM alexa_sonos_routes
                WHERE family=? AND enabled=1 AND (device=? OR renderer=?)''', (family, device, device)))

    def tick(self):
        # Unreachable rooms must not hold up a voice command to another room.
        observed = self.observer.observations(include_stopped=True)
        with self.lock:
            # A grouped or copied URI must not select several rooms to control.
            counts = {}
            for row in observed:
                claims = row['claims']
                key = (claims['f'], claims['d'])
                counts[key] = counts.get(key, 0) + 1
            for row in observed:
                claims = row['claims']
                if counts[(claims['f'], claims['d'])] != 1:
                    continue
                try:
                    self.poll(row)
                except FAILURES as error:
                    logging.warning('Alexa Sonos handoff deferred: %s', type(error).__name__)

    def poll(self, row):
        claims = row['claims']
        state = self.state(claims)
        if not self.p.item_valid(claims):
            return
        with self.a.transaction():
            route = self.a.db.execute('SELECT * FROM alexa_sonos_routes WHERE family=? AND device=?',
                (claims['f'], claims['d'])).fetchone()
            enabled = bool(route and route['address'] == row['address'] and route['enabled'])
            self.a.db.execute('INSERT OR REPLACE INTO alexa_sonos_routes VALUES(?,?,?,?,?)',
                (claims['f'], claims['d'], row['address'], state.get('renderer_device')
                 or (route['renderer'] if route else ''), int(enabled)))
        if not enabled:
            age = self.clock() - state.get('finished_at', 0)
            if (row['state'] not in ('paused', 'stopped') or not 1 <= age <= 12
                    or state.get('playing') or not state.get('queued')
                    or state.get('finished_item') != claims['item']
                    or (state.get('current') or {}).get('token') != claims['item']):
                return
            # A second read closes the gap between the completion event and LAN
            # control. Never take over a source selected after our observation.
            if not self.unchanged(row) or not self.p.item_valid(claims):
                return
            latest = self.state(claims)
            if latest.get('finished_item') != claims['item'] or latest.get('queued') != state['queued']:
                return
            item = self.p.item({'id': claims['u'], 'family': claims['f']}, claims['d'], state['queued'])
            # Persist eligibility before sending controls. Sonos can start the
            # next song and then lose the Play reply; waiting for that reply to
            # enable the route strands the queue on its finished first item.
            # Only a later authenticated PLAYING observation promotes an item.
            self.mark(claims, True)
            self.replace(row, item)
            logging.warning('Alexa Sonos local continuity activated')
            return
        if row['state'] != 'playing':
            if row['state'] == 'stopped' and state.get('playing') and not state.get('queued'):
                self.transition(claims, 'finished')
            return
        # The renderer's signed URI, rather than downloaded bytes or elapsed
        # wall time, proves which item has actually started.
        if (state.get('current') or {}).get('token') != claims['item'] or not state.get('playing'):
            self.transition(claims, 'started')
        state = self.state(claims)
        more = state.get('channel') or state.get('loop') or state['index'] + 1 < len(state['ids'])
        if not state.get('queued') and more:
            self.transition(claims, 'nearly_finished')
            state = self.state(claims)
        queued = state.get('queued')
        if queued and self.unchanged(row) and self.p.item_valid(claims):
            item = self.metadata_item(self.p.item({'id': claims['u'], 'family': claims['f']}, claims['d'], queued))
            if not self.unchanged(row) or not self.p.item_valid(claims):
                return
            # Setting the same next URI is idempotent. Avoid rewriting it every
            # second; retry after an error or a restart rather than losing music.
            key = (claims['f'], claims['d'], claims['item'], queued['token'], item.get('durationInSeconds'))
            if (self.prepared.get(row['address']) != key
                    or not 0 <= self.clock() - self.prepared_at.get(row['address'], 0) < 1800):
                self.send_to(row['address'], 'SetNextAVTransportURI',
                    {'NextURI': item['url'], 'NextURIMetaData': metadata(item)})
                self.prepared[row['address']] = key
                self.prepared_at[row['address']] = self.clock()
        elif not queued and not more:
            key = (claims['f'], claims['d'], claims['item'], None)
            if self.prepared.get(row['address']) != key and self.unchanged(row):
                self.send_to(row['address'], 'SetNextAVTransportURI', {'NextURI': '', 'NextURIMetaData': ''})
                self.prepared[row['address']] = key

    def replace(self, row, item):
        item = self.metadata_item(item)
        if not self.unchanged(row):
            raise ValueError('The Sonos source changed.')
        self.send_to(row['address'], 'SetAVTransportURI',
            {'CurrentURI': item['url'], 'CurrentURIMetaData': metadata(item)})
        offset = item.get('offsetInMilliseconds', 0) // 1000
        if offset:
            self.send_to(row['address'], 'Seek', {'Unit': 'REL_TIME',
                'Target': '%d:%02d:%02d' % (offset // 3600, offset // 60 % 60, offset % 60)})
        try:
            self.send_to(row['address'], 'Play', {'Speed': '1'})
        except http.client.RemoteDisconnected:
            # HTTPConnection raises this while reading the response, after the
            # complete request was sent. It does not establish physical play.
            raise PlayReplyMissing() from None
        self.prepared.pop(row['address'], None)

    def confirmed(self, row, reply, action):
        # A SOAP reply can time out after the player has applied the command.
        # Read back the signed item and actual transport state within one short
        # shared deadline. Never retry Play or claim success for another source.
        # True: completed; None: authorized request still pending/unknown;
        # False: observed mismatch or authorization no longer valid.
        expected = dict(row['claims'])
        item = reply.get('play')
        if item:
            current = self.state(expected).get('current')
            if not current or current['token'] != item['token']:
                return False
            expected.update(item=current['token'], t=current['id'])
        if not self.p.item_valid(expected):
            return False
        try:
            actual = self.observer.observe(self.addresses[row['address']], include_stopped=True,
                include_starting=True, deadline=self.monotonic() + 0.75)
            if (not actual or not self.p.item_valid(actual['claims'])
                    or any(actual['claims'][key] != row['claims'][key] for key in ('u', 'f', 'd'))):
                return False
            if item and reply.get('behavior') == 'REPLACE_ALL':
                if actual['claims']['item'] == item['token'] and actual['state'] in ('starting', 'stopped'):
                    return None
                return (actual['state'] == 'playing' and actual['claims']['item'] == item['token']
                        and abs(actual['position'] - item.get('offsetInMilliseconds', 0) // 1000) <= 2)
            if reply.get('stop') and actual['claims']['item'] == row['claims']['item']:
                return actual['state'] == ('paused' if action == 'pause' else 'stopped')
        except FAILURES:
            return None if self.p.item_valid(expected) else False
        return False

    def command(self, token, data):
        if data.get('action') not in CONTROLS:
            return None
        user = self.p.auth.identity(token)
        device = self.p.device_key(data.get('device_id'))
        with self.lock:
            known = self.routes(user['family'], device)
            routes = [route for route in known
                      if route['address'] in self.addresses]
            if len(known) == 1 and not routes and self.observer.discovery:
                # Expired topology is not evidence of a source change. Keep the
                # native route fenced instead of sending a second AudioPlayer
                # start to a destination that is temporarily undiscoverable.
                return {'message': 'Your speaker is unavailable. Please try again in a moment.',
                        'control_unconfirmed': True}
            if len(routes) != 1:
                return None
            route = routes[0]
            try:
                row = self.observe(route['address'], include_starting=True)
            except FAILURES:
                # An unavailable preflight is not proof that Arrify is down,
                # and cannot safely select the ordinary AudioPlayer fallback.
                return {'message': 'Your speaker is busy. Please try again in a moment.',
                        'control_unconfirmed': True}
            if not row or (row['claims']['f'], row['claims']['d']) != (user['family'], route['device']):
                self.mark({'f': user['family'], 'd': route['device']}, False)
                return None
            claims = row['claims']
            data = dict(data, token=claims['item'], offset_ms=row['position'] * 1000)
            reply = self.p._command(user, route['device'], data)
            try:
                if not self.unchanged(row):
                    raise ValueError('The Sonos source changed.')
                if reply.get('stop'):
                    self.send_to(row['address'], 'Pause' if data['action'] == 'pause' else 'Stop', {})
                elif reply.get('play') and reply.get('behavior') == 'REPLACE_ALL':
                    self.replace(row, reply['play'])
                elif reply.get('clear_enqueued'):
                    self.send_to(row['address'], 'SetNextAVTransportURI', {'NextURI': '', 'NextURIMetaData': ''})
                # Queued changes are installed from the next authenticated LAN
                # observation, including after a pause/resume or shuffle change.
                self.prepared.pop(row['address'], None)
            except FAILURES as error:
                # The command may already have reached the speaker. Keep its
                # fenced route so observations can reconcile actual playback;
                # replaying an AudioPlayer directive could replace that source
                # and leave the native next-URI chain unmanaged again.
                self.prepared.pop(row['address'], None)
                confirmation = self.confirmed(row, reply, data['action'])
                if confirmation is None and isinstance(error, PlayReplyMissing):
                    # The read-back may still be blocked by Sonos startup. An
                    # acknowledgement of the request does not mark it playing;
                    # authenticated PLAYING observations still own that state.
                    return {'message': 'Playback requested.', 'control_pending': True}
                if confirmation is not True:
                    return {'message': 'I could not confirm the speaker control. Please try again if needed.',
                            'control_unconfirmed': True}
            return {'message': ('Playing ' + str(reply.get('label', 'your music')) + '.')
                    if data['action'] == 'play' else reply.get('message', 'Okay.')}

    def execute(self, token, data):
        # Serialize even ordinary commands with the finish-event takeover.
        # A new selection must not race a previously observed queue's handoff.
        with self.lock:
            reply = self.command(token, data)
            return reply if reply is not None else self.p.command(token, data)
