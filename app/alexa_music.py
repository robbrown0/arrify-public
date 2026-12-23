"""Native Alexa Music search and queues, separate from the custom skill.

Entity mappings are explicit operator-approved catalog mappings. This module
does not upload personal libraries or playlist names to Amazon. The existing
custom skill remains available while a native provider is qualified.
"""
import json
import math
import secrets
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from . import alexa_transport as transport
from .alexa_auth import OAuthError
from .alexa_music_adapter import event_bytes, error_response
from .speaker_queues import MEDIA_SECONDS, SpeakerQueues, SpeakerQueueError
from .release_year import display_title

KINDS = {'TRACK': 'song', 'ALBUM': 'album', 'ARTIST': 'artist', 'PLAYLIST': 'playlist', 'STATION': 'channel'}
DURATION_WAIT_SECONDS = 0.15
MAX_DURATION_READS = 64


class MetadataUnavailable(ValueError):
    """Found content cannot currently satisfy the native metadata contract."""


def response(namespace, name, payload):
    return {'header': {'namespace': namespace, 'name': name + '.Response',
                      'messageId': secrets.token_hex(16), 'payloadVersion': '1.0'}, 'payload': payload}


def media_error(kind):
    return {'header': {'namespace': 'Alexa.Media', 'name': 'ErrorResponse',
                      'messageId': secrets.token_hex(16), 'payloadVersion': '1.0'},
            'payload': {'type': kind, 'message': 'The requested Arrify content is unavailable.'}}


def name(value, *, display=None):
    return {'display': value if display is None else display,
            'speech': {'type': 'PLAIN_TEXT', 'text': value}}


def entities(value):
    if not isinstance(value, dict) or len(value) > 10000:
        raise ValueError('Configure approved native music catalog mappings.')
    for key, row in value.items():
        if (not isinstance(key, str) or not 1 <= len(key) <= 256 or any(ord(c) < 32 for c in key)
                or not isinstance(row, dict) or set(row) - {'kind', 'query', 'artist'}
                or row.get('kind') not in KINDS.values()
                or not isinstance(row.get('query'), str) or not 1 <= len(row['query']) <= 200
                or not isinstance(row.get('artist', ''), str) or len(row.get('artist', '')) > 200):
            raise ValueError('Invalid native music catalog mapping.')
    return value


class NativeMusic:
    def __init__(self, integration, catalog=None, *, allowed_servers=None):
        self.integration, self.s, self.auth = integration, integration.s, integration.auth
        self.a, self.selector = self.s.accounts, integration.playback
        self.catalog = entities(catalog or {})
        if allowed_servers is None:
            allowed_servers = []
        if not isinstance(allowed_servers, list) or len(allowed_servers) > 8:
            raise ValueError('Configure a bounded list of operator-owned native servers.')
        self.allowed_servers = frozenset([self.auth.origin] + [transport.origin(value) for value in allowed_servers])
        self.playback = SpeakerQueues(self.s, self.auth, 'alexa-music', channel_track=self.selector.channel_track)
        self.duration_lock = threading.RLock()
        self.duration_worker, self.duration_reads = None, {}
        self.duration_closed = False
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_music_content(
                id TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                selection TEXT NOT NULL, expires INTEGER NOT NULL)''')

    def close(self):
        with self.duration_lock:
            self.duration_closed = True
            if self.duration_worker:
                self.duration_worker.shutdown(wait=False, cancel_futures=True)

    @staticmethod
    def duration_milliseconds(value):
        if type(value) in (int, float) and math.isfinite(value) and 0 < value <= 86400:
            milliseconds = round(value * 1000)
            if milliseconds > 0:
                return milliseconds
        return None

    def duration(self, tid, track, *, deadline=None):
        """Read confirmed technical metadata without blocking on slow storage.

        In-flight work is shared by track, with one worker and a bounded backlog.
        Completed futures are removed: Library.technical owns its revision-aware
        cache, rather than keeping a second unversioned duration cache here.
        """
        duration = self.duration_milliseconds(track.get('duration'))
        if duration is not None:
            return duration
        reader = getattr(self.s.library, 'technical', None)
        deadline = time.monotonic() + DURATION_WAIT_SECONDS if deadline is None else deadline
        if not callable(reader) or time.monotonic() >= deadline:
            return None
        with self.duration_lock:
            if self.duration_closed:
                return None
            future = self.duration_reads.get(tid)
            if future is None:
                if len(self.duration_reads) >= MAX_DURATION_READS:
                    return None
                try:
                    if self.duration_worker is None:
                        self.duration_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix='native-music-details')
                    future = self.duration_worker.submit(reader, tid)
                except (RuntimeError, OSError):
                    # A failed thread start must not leave untracked queued work.
                    self.duration_closed = True
                    if self.duration_worker:
                        self.duration_worker.shutdown(wait=False, cancel_futures=True)
                    return None
                self.duration_reads[tid] = future
                def finished(job):
                    with self.duration_lock:
                        if self.duration_reads.get(tid) is job:
                            self.duration_reads.pop(tid)
                future.add_done_callback(finished)
        try:
            details = future.result(timeout=max(0, deadline - time.monotonic()))
        except Exception:
            # Metadata failures can contain private filenames. Keep them private
            # and omit unavailable duration rather than guessing a value.
            return None
        return self.duration_milliseconds(details.get('duration')) if isinstance(details, dict) else None

    def gateway(self, event):
        try:
            event_bytes(event)
            supplied = event['payload'].get('requestContext', {}).get('user', {}).get('accessToken')
            if not supplied:
                return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
            server, bearer = transport.unpack(supplied)
            # The operator can approve its main/demo origins. Independent
            # installations still need their own skill/relay and AWS account.
            if server not in self.allowed_servers:
                return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
            if server == self.auth.origin:
                return self.local(event, self.auth.identity(bearer))
            forwarded = json.loads(json.dumps(event))
            forwarded['payload']['requestContext']['user'].pop('accessToken', None)
            status, result = transport.request(server, '/api/v1/alexa/music/playback', data=forwarded, bearer=bearer)
            if status in (401, 403):
                return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
            return result if status == 200 else error_response()
        except OAuthError:
            return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
        except (KeyError, TypeError, ValueError, OSError):
            return error_response('INVALID_DIRECTIVE')

    def selection(self, user, payload):
        attributes = payload.get('selectionCriteria', {}).get('attributes')
        if not isinstance(attributes, list) or len(attributes) > 8:
            raise ValueError('Invalid native music selection.')
        if not attributes:
            with self.a.lock:
                recent = self.a.db.execute('SELECT track_id FROM history WHERE user_id=? ORDER BY played_at DESC LIMIT 1',
                                           (user['id'],)).fetchone()
            if not recent or recent[0] not in self.s.library.tracks:
                raise SpeakerQueueError('No recently played song is available.')
            track = self.playback.metadata(recent[0])
            return {'ids': [recent[0]], 'label': track['title'], 'kind': 'song'}
        selected, artist = [], ''
        for attribute in attributes:
            if not isinstance(attribute, dict) or attribute.get('type') not in KINDS:
                raise SpeakerQueueError('That native catalog selection is unavailable.')
            kind = KINDS[attribute['type']]
            mapping = self.catalog.get(attribute.get('entityId'))
            if mapping is None or mapping['kind'] != kind:
                raise SpeakerQueueError('That native catalog entity is unavailable.')
            if kind == 'artist':
                artist = mapping['query']
            selected.append(mapping)
        targets = [item for item in selected if item['kind'] != 'artist'] or selected
        if len(targets) != 1 or len(selected) > 2 or (len(selected) == 2 and not artist):
            raise SpeakerQueueError('That native catalog selection is ambiguous.')
        item = targets[0]
        if item['kind'] == 'channel':
            selection = self.selector.select_channel(user['id'], item['query'])
            selection['kind'] = 'channel'
        else:
            ids, label = self.selector.select(user['id'], item['kind'], item['query'], item.get('artist') or artist)
            selection = {'ids': ids, 'label': label, 'kind': item['kind']}
        if payload.get('filters', {}).get('explicitLanguageAllowed') is False:
            # Unknown labeling cannot establish that a track is non-explicit.
            with self.s.library.index_lock:
                selection['ids'] = [tid for tid in selection['ids']
                    if self.s.library.tracks[tid].get('explicit') is False]
            if not selection['ids'] or selection.get('channel'):
                raise SpeakerQueueError('This selection cannot satisfy the explicit-language filter.')
        return selection

    def search(self, user, payload):
        selection = self.selection(user, payload)
        metadata = self.content_metadata(selection)
        content = secrets.token_hex(16)
        with self.a.transaction():
            self.playback.valid_user(user)
            now = int(self.playback.now())
            self.a.db.execute('DELETE FROM alexa_music_content WHERE expires<=?', (now,))
            count = self.a.db.execute('SELECT count(*) FROM alexa_music_content WHERE family=?', (user['family'],)).fetchone()[0]
            if count >= 64:
                raise SpeakerQueueError('Too many pending native music selections.')
            self.a.db.execute('INSERT INTO alexa_music_content VALUES(?,?,?,?)',
                              (content, user['family'], json.dumps(selection), now + 600))
        return {'content': {'id': content, 'metadata': metadata}}

    def content_metadata(self, selection):
        # BaseMetadata requires art; ALBUM also requires authors. Use the
        # public brand placeholder until Initiate supplies scoped album art.
        # https://developer.amazon.com/en-US/docs/alexa/music-skills/api-components-reference.html
        kind = {value: key for key, value in KINDS.items()}[selection['kind']]
        metadata = {'type': kind, 'name': name(selection['label']),
                    'art': {'sources': [{'url': self.auth.origin + '/assets/icon-512.png', 'size': 'LARGE'}]}}
        if kind not in ('ALBUM', 'TRACK'):
            return metadata
        with self.s.library.index_lock:
            source = dict(self.s.library.tracks.get(selection['ids'][0], {}))
        if kind == 'TRACK':
            metadata['name'] = name(selection['label'], display=display_title(source, max_length=200) or selection['label'])
        def confirmed(value, field):
            if not isinstance(value, str) or not value.strip() or value.strip().casefold() == 'unknown ' + field:
                return None
            return value.strip()[:200]
        author = confirmed(source.get('album_artist'), 'artist') if kind == 'ALBUM' else None
        author = author or confirmed(source.get('artist'), 'artist')
        if author:
            metadata['authors'] = [{'name': name(author)}]
        elif kind == 'ALBUM':
            # Do not invent a credit or assume an empty required list is valid.
            raise MetadataUnavailable('Album author is unavailable.')
        album = confirmed(source.get('album'), 'album')
        if kind == 'TRACK' and album:
            metadata['album'] = {'name': name(album)}
        return metadata

    def item(self, user, queue, occurrence, *, offset=0):
        snapshot = self.playback.window(user, queue, occurrence, previous=0, upcoming=0)
        row = snapshot['items'][0]
        return self.render_item(user, queue, row,
                                has_next=bool(snapshot.get('channel') or not snapshot['end']), offset=offset)

    def render_item(self, user, queue, row, *, has_next, offset=0, duration_deadline=None):
        occurrence = row['occurrence']
        track = self.playback.metadata(row['track'])
        duration = self.duration(row['track'], track, deadline=duration_deadline)
        # Scoped media URLs recheck account, queue and occurrence authorization
        # after the bounded technical read, before publishing any item response.
        metadata = {'type': 'TRACK', 'name': name(track['title'], display=track.get('display_title')),
                    'authors': [{'name': name(track['artist'])}],
                    'art': {'sources': [{'url': self.playback.media_url(user, queue, occurrence, 'artwork'), 'size': 'LARGE'}]}}
        if track['album']:
            metadata['album'] = {'name': name(track['album'])}
        item = {'id': occurrence, 'playbackInfo': {'type': 'DEFAULT'}, 'metadata': metadata,
                'controls': [{'type': 'COMMAND', 'name': 'NEXT', 'enabled': has_next},
                             {'type': 'COMMAND', 'name': 'PREVIOUS', 'enabled': row['ordinal'] > 0},
                             {'type': 'ADJUST', 'name': 'SEEK_POSITION', 'enabled': True}],
                'rules': {'feedbackEnabled': False},
                'stream': {'id': occurrence, 'uri': self.playback.media_url(user, queue, occurrence, 'audio'),
                           'offsetInMilliseconds': offset,
                           'validUntil': datetime.fromtimestamp(self.playback.now() + MEDIA_SECONDS, timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z')}}
        if duration is not None:
            item['durationInMilliseconds'] = duration
        return item

    def initiate(self, user, event):
        payload = event['payload']
        with self.a.lock:
            row = self.a.db.execute('SELECT selection FROM alexa_music_content WHERE id=? AND family=? AND expires>?',
                (payload.get('contentId'), user['family'], int(self.playback.now()))).fetchone()
        if not row:
            raise SpeakerQueueError('Native content selection expired.')
        modes = payload.get('playbackModes', {})
        if (not isinstance(modes, dict) or modes.get('shuffle') is True or modes.get('loop') is True
                or modes.get('repeat', {}).get('status', 'OFF') != 'OFF'):
            raise SpeakerQueueError('That playback mode is not qualified yet.')
        selection = json.loads(row['selection'])
        queue = self.playback.create(user, selection['ids'], label=selection['label'],
            request=event['header']['messageId'], content_id=payload['contentId'], channel=selection.get('channel'))
        first = self.playback.window(user, queue, upcoming=0)['items'][0]
        return {'playbackMethod': {'type': 'ALEXA_AUDIO_PLAYER_QUEUE', 'id': queue, 'controls': [], 'rules': {},
                                  'firstItem': self.item(user, queue, first['occurrence'])}}

    def queue_request(self, user, action, payload):
        reference = payload.get('currentItemReference')
        if action in ('GetItem', 'GetView'):
            target = payload.get('targetItemReference' if action == 'GetItem' else 'currentItemReference')
            if (not isinstance(target, dict) or target.get('namespace') != 'Alexa.Audio.PlayQueue'
                    or target.get('name') != 'item'):
                raise ValueError('An audio queue item reference is required.')
            reference = target.get('value')
        if not isinstance(reference, dict) or not {'id', 'queueId', 'contentId'} <= reference.keys():
            raise ValueError('A native queue item reference is required.')
        queue, occurrence = reference['queueId'], reference['id']
        snapshot = self.playback.window(user, queue, occurrence, upcoming=0)
        if reference['contentId'] != snapshot['content_id']:
            raise SpeakerQueueError('Queue content does not match.')
        if action == 'GetItem':
            return {'item': self.item(user, queue, occurrence)}
        if action == 'GetView':
            # Validate family, occurrence and content before reserving a channel
            # window. The view is look-ahead, never a playback observation.
            snapshot = self.playback.window(user, queue, occurrence, previous=0, upcoming=9)
            rows = snapshot['items']
            duration_deadline = time.monotonic() + DURATION_WAIT_SECONDS
            return {'queueControls': [], 'items': [self.render_item(user, queue, row,
                has_next=index + 1 < len(rows) or not snapshot['end'], duration_deadline=duration_deadline)
                for index, row in enumerate(rows)]}
        row = self.playback.adjacent(user, queue, occurrence, 1 if action == 'GetNextItem' else -1)
        if row is None:
            if action == 'GetNextItem':
                return {'isQueueFinished': True}
            raise SpeakerQueueError('There is no previous item.')
        result = {'item': self.item(user, queue, row['occurrence'])}
        if action == 'GetNextItem':
            result['isQueueFinished'] = False
        return result

    def local(self, event, user):
        try:
            event_bytes(event)
            self.playback.valid_user(user)
            namespace, action = event['header']['namespace'], event['header']['name']
            if (namespace, action) == ('Alexa.Media.Search', 'GetPlayableContent'):
                result = self.search(user, event['payload'])
            elif (namespace, action) == ('Alexa.Media.Playback', 'Initiate'):
                result = self.initiate(user, event)
            elif ((namespace == 'Alexa.Audio.PlayQueue' and action in ('GetNextItem', 'GetPreviousItem'))
                    or (namespace == 'Alexa.Media.PlayQueue' and action in ('GetItem', 'GetView'))):
                result = self.queue_request(user, action, event['payload'])
            else:
                return error_response('INVALID_DIRECTIVE')
            return response('Alexa.Audio.PlayQueue' if action in ('GetItem', 'GetView') else namespace, action, result)
        except (OAuthError, PermissionError):
            return error_response('INVALID_AUTHORIZATION_CREDENTIAL')
        except MetadataUnavailable:
            return media_error('INVALID_ITEM')
        except SpeakerQueueError:
            return media_error('CONTENT_NOT_FOUND' if event['header']['name'] in ('GetPlayableContent', 'Initiate') else 'ITEM_NOT_FOUND')
        except (ValueError, TypeError, KeyError, AttributeError):
            return error_response('INVALID_DIRECTIVE')
