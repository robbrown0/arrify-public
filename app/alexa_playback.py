"""Per-linked-family Echo queues, with fenced/idempotent AudioPlayer events."""
import base64
import difflib
import hashlib
import hmac
import json
import random
import re
import secrets
import time
import unicodedata
from urllib.parse import urlencode
from .alexa_auth import OAuthError
from .channels import PersonalStations
from .errors import CatalogError
from .playback_work import PlaybackWorkBusy
from .playlists import Playlists
from .release_year import display_title

PLAYBACK_EVENTS = ('started', 'stopped', 'finished', 'failed', 'nearly_finished')


def name_key(value):
    return ' '.join(''.join(c if c.isalnum() else ' ' for c in
        unicodedata.normalize('NFKD', str(value)).casefold() if not unicodedata.combining(c)).split())


def channel_key(value):
    value = re.sub(r'^the\s+', '', name_key(value))
    for old, new in [('eighties', '80s'), ('eight', '8'), ('first', '1st')]:
        value = re.sub(r'\b' + old + r'\b', new, value)
    return re.sub(r'\b80 s\b', '80s', re.sub(r'\b1 st\b', '1st', value))


def choose(query, candidates):
    wanted = name_key(query)
    if not wanted:
        raise ValueError('Say the name you want to play.')
    exact = [item for item in candidates if name_key(item['name']) == wanted]
    if len(exact) == 1:
        return exact[0]
    if len(exact) > 1:
        raise ValueError('I found several matches. Include the artist or a more specific name.')
    prefixes = [item for item in candidates if name_key(item['name']).startswith(wanted + ' ')]
    if len(prefixes) == 1:
        return prefixes[0]
    ranked = sorted(((difflib.SequenceMatcher(None, wanted, name_key(item['name'])).ratio(), index, item)
                     for index, item in enumerate(candidates)), reverse=True)
    if not ranked or ranked[0][0] < .78:
        raise ValueError('I could not find that in your Arrify library.')
    if len(ranked) > 1 and ranked[0][0] - ranked[1][0] < .06:
        raise ValueError('I found several matches. Try a more specific name.')
    return ranked[0][2]


class AlexaPlayback:
    def __init__(self, server, auth, now=time.time):
        self.s, self.a, self.auth, self.now = server, server.accounts, auth, now
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_playback(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                device TEXT NOT NULL, state TEXT NOT NULL, PRIMARY KEY(family,device))''')

    def channel_track(self, slug, history):
        music, lib = self.s.library.music, self.s.library
        try:
            candidates = music.playback_channel_tracks(slug)
            if not lib.index_lock.acquire(blocking=False):
                raise ValueError('Your Arrify library is busy. Please try again.')
            try:
                candidates = [tid for tid in candidates if tid in lib.tracks]
            finally:
                lib.index_lock.release()
            if not candidates:
                raise ValueError('That channel has no available songs yet. Try another channel or try again later.')
            chosen = music.radio_pick(slug, history, candidates=candidates)
            if chosen not in candidates:
                raise ValueError('That channel has no available songs yet.')
            return chosen
        except CatalogError:
            raise ValueError('That channel is still preparing. Try another channel or try again later.') from None
        except PlaybackWorkBusy:
            raise ValueError('Your Arrify channel is busy. Please try again.') from None

    def select_channel(self, uid, query):
        if not isinstance(query, str) or not 1 <= len(query.strip()) <= 200:
            raise ValueError('Say a channel name.')
        music = self.s.library.music
        # Definitions and rotation hints are immutable reference replacements.
        # Avoid collections(), whose artwork/count reads wait on catalog writers.
        available = {row['slug']: row for row in music.playlist_definitions
                     if music.collection_section(row['slug']) == 'channels'}
        preferences = PersonalStations(self.a).get(uid, [dict(row, section='channels') for row in available.values()])
        channels = [{'name': available.get(pref['slug'], pref)['name'], 'slug': pref['slug']}
                    for pref in preferences['items'] if not pref.get('hidden')]
        exact = [row for row in channels if name_key(row['name']) == name_key(query)]
        selected = choose(query, exact) if exact else choose(channel_key(query),
            [dict(row, name=channel_key(row['name']), label=row['name']) for row in channels])
        slug = selected['slug']
        if slug not in available:
            raise ValueError('That channel is still preparing. Try another channel or try again later.')
        with self.a.lock:
            history = [row[0] for row in self.a.db.execute(
                'SELECT track_id FROM history WHERE user_id=? ORDER BY played_at DESC LIMIT 64', (uid,))]
        return {'ids': [self.channel_track(slug, list(reversed(history)))],
                'label': selected.get('label', selected['name']), 'channel': slug}

    def extend_channel(self, state, index):
        if state.get('channel') and index == len(state['ids']):
            state['ids'].append(self.channel_track(state['channel'], state['ids'][-64:]))

    def select(self, uid, kind, query, artist=''):
        if not isinstance(query, str) or not 1 <= len(query.strip()) <= 200:
            raise ValueError('Say a song, artist, album, playlist or channel name.')
        lib = self.s.library
        if not lib.index_lock.acquire(blocking=False):
            raise ValueError('Your Arrify library is busy. Please try again.')
        try:
            tracks = list(lib.tracks.values())
            album_rows = [dict(row, track_ids=list(row.get('track_ids', [])))
                          for row in getattr(lib, 'albums', {}).values()]
        finally:
            lib.index_lock.release()
        if kind == 'playlist':
            if name_key(query) in ('liked songs', 'my liked songs', 'favorites', 'favourites'):
                with self.a.lock:
                    ids = [row[0] for row in self.a.db.execute(
                        'SELECT track_id FROM favorites WHERE user_id=? ORDER BY track_id', (uid,))]
                selected = {'name': 'Liked songs', 'ids': ids}
            else:
                own = Playlists(self.a, lib).rows(uid)
                shared = Playlists(self.a, lib).rows(uid, 'shared')
                own_ids = {row['id'] for row in own}
                personal = own + [row for row in shared if row['id'] not in own_ids]
                exact_own = [row for row in own if name_key(row['name']) == name_key(query)]
                candidates = [{'name': row['name'], 'ids': row['track_ids']} for row in (exact_own or personal)]
                if not exact_own:
                    for row in lib.collections():
                        if row.get('section') != 'channels':
                            candidates.append({'name': row['name'], 'collection': row['slug']})
                selected = choose(query, candidates)
                ids = selected.get('ids')
                if ids is None:
                    ids = lib.collection_ids(selected['collection'])
        elif kind == 'artist':
            names = list(dict.fromkeys(row.get('artist') or '' for row in tracks if row.get('artist')))
            selected = choose(query, [{'name': name} for name in names])
            ids = [row['id'] for row in tracks if name_key(row.get('artist')) == name_key(selected['name'])]
        elif kind == 'album':
            albums = {}
            for row in tracks:
                key = row.get('album_id') or (row.get('album'), row.get('album_artist') or row.get('artist'))
                albums.setdefault(key, {'name': row.get('album') or '',
                    'artist': row.get('album_artist') or row.get('artist') or '', 'rows': []})['rows'].append(row)
            by_id = {row['id']: row for row in tracks}
            candidates = [{'name': row['name'], 'artist': row.get('artist', ''),
                           'rows': [by_id[tid] for tid in row['track_ids'] if tid in by_id]} for row in album_rows] or list(albums.values())
            if not artist and not any(name_key(row['name']) == name_key(query) for row in candidates) and ' by ' in query.casefold():
                parts = re.split(' by ', query, flags=re.I)
                query, artist = ' by '.join(parts[:-1]), parts[-1]
            if artist:
                candidates = [row for row in candidates if name_key(artist) == name_key(row['artist'])
                              or name_key(row['artist']).startswith(name_key(artist) + ' ')]
            selected = choose(query, candidates)
            rows = selected['rows']
            def order(row):
                try:
                    return (int(str(row.get('disc_number') or 1).split('/')[0]),
                            int(str(row.get('track_number') or 0).split('/')[0]))
                except ValueError:
                    return (0, 0)
            ids = [row['id'] for row in sorted(rows, key=order)]
        elif kind == 'song':
            candidates = [{'name': row.get('title') or '', 'artist': row.get('artist') or '', 'id': row['id']} for row in tracks]
            if artist:
                candidates = [row for row in candidates if name_key(artist) == name_key(row['artist'])
                              or name_key(row['artist']).startswith(name_key(artist) + ' ')]
            elif not any(name_key(row['name']) == name_key(query) for row in candidates) and ' by ' in query.casefold():
                parts = re.split(' by ', query, flags=re.I)
                query, artist = ' by '.join(parts[:-1]), parts[-1]
                candidates = [row for row in candidates if name_key(artist) == name_key(row['artist'])
                              or name_key(row['artist']).startswith(name_key(artist) + ' ')]
            recordings = {}
            for row in candidates:
                recordings.setdefault((name_key(row['name']), name_key(row['artist'])), row)
            candidates = list(recordings.values())
            selected = choose(query, candidates)
            ids = [selected['id']]
        else:
            raise ValueError('Choose a song, artist, album, playlist or channel.')
        available = {row['id'] for row in tracks}
        ids = [tid for tid in ids if tid in available][:10000]
        if not ids:
            raise ValueError('That selection has no available songs.')
        return ids, selected['name']

    def device_key(self, device):
        if not isinstance(device, str) or not 1 <= len(device) <= 2048 or any(ord(c) < 32 for c in device):
            raise ValueError('An Echo device is required.')
        return hmac.new(self.s.stream_grants.key, ('alexa-device:' + device).encode(), hashlib.sha256).hexdigest()

    def sign(self, claims):
        body = base64.urlsafe_b64encode(json.dumps(claims, sort_keys=True, separators=(',', ':')).encode()).decode().rstrip('=')
        signature = base64.urlsafe_b64encode(hmac.digest(self.s.stream_grants.key,
            ('alexa-stream-v1:' + body).encode(), 'sha256')).decode().rstrip('=')
        return body + '.' + signature

    def item_valid(self, claims):
        """Recheck a previously verified item without retaining its signed URL."""
        if not self.auth.family_valid(claims['u'], claims['f']):
            return False
        with self.a.lock:
            row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                (claims['f'], claims['d'])).fetchone()
        state = json.loads(row['state']) if row else {}
        return any(item and item['token'] == claims['item'] and item['id'] == claims['t']
                   for item in (state.get('current'), state.get('queued')))

    def stream_claims(self, token, tid, role, check_expiry=True):
        try:
            if not isinstance(token, str) or len(token) > 1800:
                raise ValueError()
            body, signature = token.split('.')
            claims = json.loads(base64.b64decode(body + '=' * (-len(body) % 4), altchars=b'-_', validate=True))
            if not hmac.compare_digest(self.sign(claims), token):
                raise ValueError()
            if claims['v'] != 1 or claims['t'] != tid or claims['role'] != role:
                raise ValueError()
            if check_expiry and int(self.now()) >= claims['x']:
                raise ValueError()
            if not self.item_valid(claims):
                raise ValueError()
            return claims
        except (ValueError, TypeError, KeyError, UnicodeError, OverflowError):
            raise PermissionError('This Alexa playback link is no longer authorized.') from None

    def stream_identity(self, token, tid, role, check_expiry=True):
        return {'id': self.stream_claims(token, tid, role, check_expiry)['u']}

    @staticmethod
    def new_item(tid):
        return {'id': tid, 'token': secrets.token_urlsafe(18)}

    def item(self, user, device, value, offset=0, expected=None):
        tid = value['id']
        lib = self.s.library
        if not lib.index_lock.acquire(blocking=False):
            raise ValueError('Your Arrify library is busy. Please try again.')
        try:
            row = lib.tracks.get(tid)
            if row is None:
                raise ValueError('That song is no longer available.')
        finally:
            lib.index_lock.release()
        claims = {'v': 1, 'u': user['id'], 'f': user['family'], 'd': device, 't': tid,
                  'item': value['token'], 'x': int(self.now()) + 3600}
        audio = self.auth.origin + '/api/v1/alexa/audio/' + str(tid) + '.mp3?' + urlencode(
            {'grant': self.sign(dict(claims, role='audio'))})
        artwork = self.auth.origin + '/api/v1/alexa/artwork/' + str(tid) + '?' + urlencode(
            {'grant': self.sign(dict(claims, role='artwork'))})
        result = {'url': audio, 'token': value['token'], 'offsetInMilliseconds': offset,
                  'title': display_title(row, max_length=200) or 'Unknown song',
                  'subtitle': str(row.get('artist') or 'Unknown artist')[:200], 'artwork': artwork,
                  'album': str(row.get('album') or '')[:200]}
        duration = row.get('duration')
        if type(duration) in (int, float) and 0 < duration <= 86400:
            result['durationInSeconds'] = round(duration)
        if expected:
            result['expectedPreviousToken'] = expected
        return result

    def queue_row(self, family, device, item_token=None):
        row = self.a.db.execute('SELECT state FROM alexa_playback WHERE family=? AND device=?',
                                (family, device)).fetchone()

        def matches(candidate):
            state = json.loads(candidate['state']) if candidate else {}
            return any(item and item['token'] == item_token
                       for item in (state.get('current'), state.get('queued')))

        if not item_token or matches(row):
            return device, row
        # A playback callback can identify the renderer differently from the
        # voice request. Only a live item in this exact linked family can select
        # its original queue; never move the queue or change its media grants.
        found = [(candidate['device'], candidate) for candidate in self.a.db.execute(
            'SELECT device,state FROM alexa_playback WHERE family=? AND device<>?', (family, device))
            if matches(candidate)]
        return found[0] if len(found) == 1 else (device, row)

    def command(self, token, data):
        user = self.auth.identity(token)
        device = self.device_key(data.get('device_id'))
        return self._command(user, device, data)

    def _command(self, user, device, data):
        """Shared state transition; callers must supply a verified identity."""
        uid, family = user['id'], user['family']
        action = data.get('action')
        request_id = data.get('request_id')
        if not isinstance(request_id, str) or not 1 <= len(request_id) <= 256:
            raise ValueError('An Alexa request ID is required.')
        request_id = hashlib.sha256(request_id.encode()).hexdigest()
        selection = None
        if action == 'play':
            if data.get('kind') == 'channel':
                selection = self.select_channel(uid, data.get('query'))
            else:
                ids, label = self.select(uid, data.get('kind'), data.get('query'), data.get('artist', ''))
                selection = {'ids': ids, 'label': label}
        with self.a.transaction():
            if not self.auth.family_valid(uid, family):
                raise OAuthError('invalid_token', 401)
            reported_device = device
            incoming = data.get('token')
            device, row = self.queue_row(family, device, incoming if action != 'play' else None)
            state = json.loads(row['state']) if row else {'ids': [], 'index': 0, 'offset': 0, 'requests': {}}
            if action in PLAYBACK_EVENTS and not any(item and item['token'] == incoming
                    for item in (state.get('current'), state.get('queued'))):
                return {}
            cache = state.setdefault('requests', {})
            if request_id in cache:
                cached = cache[request_id]
                active = [item['token'] for item in (state.get('current'), state.get('queued')) if item]
                played = cached.get('play')
                if played and (played['token'] not in active or
                        (cached.get('behavior') == 'REPLACE_ALL' and state.get('playing')) or
                        (cached.get('behavior') in ('ENQUEUE', 'REPLACE_ENQUEUED') and played.get('expectedPreviousToken') != (state.get('current') or {}).get('token'))):
                    return {}
                if cached.get('stop') and data.get('token') and data['token'] != (state.get('current') or {}).get('token'):
                    return {}
                return cached
            if action != 'finished':
                state.pop('finished_at', None)
                state.pop('finished_item', None)
            reply = {}
            current = state.get('current')
            queued = state.get('queued')
            if queued and incoming == queued['token'] and action not in ('play', 'failed'):
                state.update(current=queued, queued=None, index=queued['index'], offset=0)
                current = queued
            offset = data.get('offset_ms', 0)
            if type(offset) is not int or not 0 <= offset <= 86400000:
                raise ValueError('Invalid playback position.')
            if (action in ('next', 'previous', 'pause', 'stop', 'resume', 'repeat', 'start_over')
                    and incoming and current and incoming != current['token']):
                return {}
            if action == 'play':
                ids, label = selection['ids'], selection['label']
                original = list(ids)
                shuffled = data.get('shuffle') is True and not selection.get('channel')
                if shuffled:
                    random.SystemRandom().shuffle(ids)
                state = {'ids': ids, 'original': original, 'index': 0, 'offset': 0, 'label': label,
                         'shuffle': shuffled, 'loop': False, 'playing': False, 'queued': None, 'requests': cache,
                         'current': self.new_item(ids[0]), 'selection_kind': data.get('kind'),
                         'control_count': state.get('control_count', 0)}
                if selection.get('channel'):
                    state['channel'] = selection['channel']
                reply = {'play': self.item(user, device, state['current']), 'behavior': 'REPLACE_ALL', 'label': label}
            elif action in ('next', 'previous', 'resume', 'start_over', 'repeat'):
                if not current:
                    raise ValueError('Ask Arrify to play a song, playlist or channel first.')
                position = state.get('offset', 0)
                if incoming == current['token']:
                    position = offset
                index = state['index']
                if action == 'next':
                    index += 1
                    position = 0
                    self.extend_channel(state, index)
                    if index >= len(state['ids']) and state.get('loop'):
                        index = 0
                elif action == 'previous':
                    index = index if position > 3000 else max(0, index - 1)
                    position = 0
                elif action in ('start_over', 'repeat'):
                    position = 0
                if index >= len(state['ids']):
                    state.update(playing=False, queued=None)
                    reply = {'stop': True, 'finished': True}
                else:
                    state.update(index=index, offset=position, queued=None, playing=False,
                                 current=self.new_item(state['ids'][index]))
                    reply = {'play': self.item(user, device, state['current'], position), 'behavior': 'REPLACE_ALL'}
            elif action in ('pause', 'stop'):
                if current and incoming == current['token']:
                    state['offset'] = offset
                state.update(playing=False, queued=None)
                reply = {'stop': True}
            elif action in ('shuffle_on', 'shuffle_off', 'loop_on', 'loop_off'):
                if not current:
                    raise ValueError('Ask Arrify to play a song, playlist or channel first.')
                if state.get('channel'):
                    reply['message'] = ('Channels already mix their next songs.' if action.startswith('shuffle')
                                        else 'Channels already keep playing continuously.')
                elif action.startswith('shuffle'):
                    index = state['index']
                    tail = state['ids'][index + 1:]
                    if action == 'shuffle_on':
                        random.SystemRandom().shuffle(tail)
                    else:
                        played = set(state['ids'][:index + 1])
                        tail = [tid for tid in state.get('original', state['ids']) if tid not in played]
                    state['ids'] = state['ids'][:index + 1] + tail
                    state['shuffle'] = action == 'shuffle_on'
                    state['queued'] = None
                    reply['clear_enqueued'] = True
                elif not state.get('channel'):
                    state['loop'] = action == 'loop_on'
                if not state.get('channel'):
                    reply['message'] = action.replace('_', ' ').capitalize() + '.'
                if not state.get('channel') and (action.startswith('shuffle') or (action == 'loop_on' and not state.get('queued'))):
                    index = state['index'] + 1
                    if index >= len(state['ids']) and state.get('loop'):
                        index = 0
                    if index < len(state['ids']):
                        state['queued'] = self.new_item(state['ids'][index])
                        state['queued']['index'] = index
                        reply.update(play=self.item(user, device, state['queued'], expected=current['token']), behavior='ENQUEUE')
                if not state.get('channel') and action == 'loop_off' and state.get('queued') and state['queued']['index'] == 0:
                    state['queued'] = None
                    reply['clear_enqueued'] = True
            elif action == 'nearly_finished':
                if current and incoming == current['token'] and not state.get('queued'):
                    index = state['index'] + 1
                    self.extend_channel(state, index)
                    if index >= len(state['ids']) and state.get('loop'):
                        index = 0
                    if index < len(state['ids']):
                        state['queued'] = self.new_item(state['ids'][index])
                        state['queued']['index'] = index
                        reply = {'play': self.item(user, device, state['queued'], expected=current['token']),
                                 'behavior': 'ENQUEUE'}
            elif action == 'started':
                queued = state.get('queued')
                if queued and incoming == queued['token']:
                    state.update(current=queued, queued=None, index=queued['index'], offset=0)
                    current = queued
                if current and incoming == current['token']:
                    state.update(playing=True, offset=offset)
                    if state.get('history_token') != incoming:
                        self.a.db.execute('INSERT INTO history(user_id,track_id,played_at) VALUES(?,?,?)', (uid, current['id'], int(self.now())))
                        state['history_token'] = incoming
            elif action in ('stopped', 'finished', 'failed'):
                if current and incoming == current['token']:
                    state.update(playing=False, offset=offset)
                    if action == 'finished' and state.get('queued'):
                        state['finished_at'] = self.now()
                        state['finished_item'] = incoming
            else:
                raise ValueError('Unsupported Alexa playback command.')
            # Preserve a useful Previous history without growing an all-night
            # channel queue forever. Grants are fenced by item token, not index.
            if state.get('channel') and state['index'] > 64:
                dropped = state['index'] - 64
                state['ids'] = state['ids'][dropped:]
                state['index'] -= dropped
                for value in (state.get('current'), state.get('queued')):
                    if value and 'index' in value:
                        value['index'] -= dropped
            cache[request_id] = reply
            state['requests'] = dict(list(cache.items())[-12:])
            if action not in PLAYBACK_EVENTS:
                state['control_count'] = state.get('control_count', 0) + 1
                state['last_control'] = {'action': action, 'at': int(self.now())}
            if action in PLAYBACK_EVENTS:
                if reported_device != device:
                    state['renderer_device'] = reported_device
                # Keep bounded, credential-free handoff evidence. Signed media
                # URLs, access tokens and the raw Alexa device ID stay out.
                state['events'] = (state.get('events', []) + [{
                    'type': action, 'at': int(self.now()), 'device': reported_device[:12],
                    'item': hashlib.sha256(incoming.encode()).hexdigest()[:12],
                    'matchedDifferentDevice': device != reported_device,
                    'index': state['index'], 'queued': bool(state.get('queued')),
                    'behavior': reply.get('behavior'),
                }])[-16:]
            self.a.db.execute('INSERT OR REPLACE INTO alexa_playback VALUES(?,?,?)',
                (family, device, json.dumps(state, separators=(',', ':'))))
            return reply
