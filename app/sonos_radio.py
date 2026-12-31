"""Native Sonos programmed radio: durable windows with stable occurrences.

Sonos supplies a playback ID constant for the session, including coordinator
changes. Window prefetch and asynchronous usage reports do not move its cursor
or assert that a speaker is currently playing.
"""
import base64
import hashlib
import json
import re
import secrets
from .alexa_playback import AlexaPlayback
from .channels import PersonalStations
from .speaker_queues import SpeakerQueues
from .sonos_media import MAX_DURATION_TRACKS

CONTEXT_METADATA_REVISION = 4
ALEXA_PRESENTATION_REVISION = 2


class DurationPending(Exception):
    """Selected metadata is not ready; HTTP may request a bounded retry."""
    retry_after = 2

    def __init__(self, *, future=False, context=False):
        self.retry_after = 5 if future or context else 2
        super().__init__('Sonos track duration is preparing. Try again.')


class SonosRadio:
    def __init__(self, service):
        self.service, self.s, self.a, self.auth = service, service.s, service.a, service.auth
        self.selector = AlexaPlayback(self.s, self.auth, now=self.auth.now)
        self.queues = SpeakerQueues(self.s, self.auth, 'sonos', now=self.auth.now,
                                    channel_track=self.selector.channel_track)
        with self.a.lock:
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS sonos_radio_sessions(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                playback TEXT NOT NULL,container TEXT NOT NULL,
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                PRIMARY KEY(family,playback,container));
              CREATE TABLE IF NOT EXISTS sonos_usage_reports(
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                report TEXT NOT NULL,occurrence TEXT NOT NULL,kind TEXT NOT NULL,
                played_ms INTEGER NOT NULL,received INTEGER NOT NULL,
                PRIMARY KEY(queue,report,occurrence));
              CREATE TABLE IF NOT EXISTS sonos_radio_active(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                playback TEXT NOT NULL,
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                PRIMARY KEY(family,playback));
              CREATE TABLE IF NOT EXISTS sonos_radio_loads(
                queue TEXT NOT NULL REFERENCES speaker_queues(id) ON DELETE CASCADE,
                ticket TEXT NOT NULL,sequence INTEGER NOT NULL,
                fresh INTEGER NOT NULL,start TEXT,
                PRIMARY KEY(queue,ticket),UNIQUE(queue,sequence));
              CREATE UNIQUE INDEX IF NOT EXISTS sonos_radio_pending_load
                ON sonos_radio_loads(queue) WHERE start IS NULL;
              CREATE TABLE IF NOT EXISTS sonos_radio_prepared(
                queue TEXT NOT NULL,ticket TEXT NOT NULL,occurrence TEXT NOT NULL,
                PRIMARY KEY(queue,ticket),
                FOREIGN KEY(queue,ticket) REFERENCES sonos_radio_loads(queue,ticket) ON DELETE CASCADE);
            ''')

    def channels(self, user):
        music = getattr(self.s.library, 'music', None)
        if music is None:
            return []
        definitions = {row['slug']: row for row in getattr(music, 'playlist_definitions', ())
                       if music.collection_section(row['slug']) == 'channels'}
        preferences = PersonalStations(self.a).get(user['id'], [dict(row, section='channels') for row in definitions.values()])
        return [dict(definitions[row['slug']]) for row in preferences['items']
                if row['slug'] in definitions and not row.get('hidden')]

    @staticmethod
    def channel_key(slug):
        return hashlib.sha256(slug.encode()).hexdigest()[:32]

    def program(self, user, definition):
        artwork = (self.service.artwork.url(definition['slug'])
                   or self.auth.origin + '/sonos-assets/service-logo-400.png?v=mark-v2')
        return {'id': self.service.object_id('channel', self.channel_key(definition['slug'])),
                'itemType': 'program', 'title': definition['name'][:200], 'mimeType': 'audio/mpeg',
                'streamMetadata': {'logo': artwork}}

    def definition(self, user, container):
        kind, key = self.service.unpack(container)
        if kind == 'alexa-program':
            return self.service.program_handoffs.resolve(user, container)['definition']
        if kind != 'channel':
            raise LookupError('Unknown Sonos channel.')
        result = next((row for row in self.channels(user) if self.channel_key(row['slug']) == key), None)
        if result is None:
            raise LookupError('Unknown Sonos channel.')
        return result

    def load(self, user, queue):
        result = self.queues.load(user, queue)
        container = result[1]['content_id']
        if self.service.unpack(container)[0] == 'alexa-program':
            self.service.program_handoffs.resolve(user, container)
        return result

    def session(self, user, container, playback_id, *, create=True):
        if (not isinstance(playback_id, str) or not 1 <= len(playback_id) <= 1024
                or any(ord(c) < 32 for c in playback_id)):
            raise ValueError('A Sonos playback session is required.')
        playback = self.a.digest(playback_id)
        # A cached queue does not extend account-scoped handoff permission.
        scoped = (self.service.program_handoffs.resolve(user, container)
                  if self.service.unpack(container)[0] == 'alexa-program' else None)
        # A receiver can keep its playback ID longer than our idle queue TTL.
        # Reuse only a live queue; ordinary startup can then create a new one,
        # while late reports remain unable to resurrect an expired session.
        session_sql = '''SELECT r.queue FROM sonos_radio_sessions r
            JOIN speaker_queues q ON q.id=r.queue
            WHERE r.family=? AND r.playback=? AND r.container=? AND q.expires>?'''
        with self.a.lock:
            row = self.a.db.execute(session_sql,
                (user['family'], playback, container, int(self.auth.now()))).fetchone()
        if row:
            return row['queue']
        if not create:
            raise LookupError('Unknown Sonos playback session.')
        definition = scoped['definition'] if scoped else self.definition(user, container)
        if scoped:
            if self.auth.now() >= scoped['initialAdmissionUntil']:
                raise LookupError('The initial native handoff admission expired.')
            selected = (dict(scoped['selection'], ids=scoped['selection'].get('original', scoped['selection']['ids']), channel=None) if scoped.get('selection') else
                        {'ids': [scoped['firstTrack']], 'label': definition['name'], 'channel': definition['slug']})
        else:
            selected = self.selector.select_channel(user['id'], definition['name'])
        with self.a.transaction():
            row = self.a.db.execute(session_sql,
                (user['family'], playback, container, int(self.auth.now()))).fetchone()
            if row:
                return row['queue']
            queue = self.queues.create(user, selected['ids'], label=selected['label'], content_id=container,
                                       channel=selected['channel'], request='sonos-radio:' + playback + ':' + container)
            if scoped and scoped.get('selection'):
                _, state = self.queues.load(user, queue)
                state['initial_ordinal'] = scoped['firstOrdinal']
                self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?', (json.dumps(state), queue))
            self.a.db.execute('INSERT INTO sonos_radio_sessions VALUES(?,?,?,?)',
                              (user['family'], playback, container, queue))
        return queue

    def versions(self, user, queue):
        return self.version_snapshot(user, queue)[0]

    @staticmethod
    def context_version(queue, ticket=None):
        # Firmware echoes at most 64 characters. The request's queue and the
        # receipt lookup provide scope; retain the full random ticket here.
        return 'ctx:' + str(CONTEXT_METADATA_REVISION) + ':' + ('load:' + ticket if ticket else queue)

    def load_scope(self, user, queue):
        row = self.a.db.execute('SELECT family,playback FROM sonos_radio_sessions WHERE family=? AND queue=?',
                               (user['family'], queue)).fetchone()
        if row is None:
            raise ValueError('Unknown Sonos radio session.')
        return row['family'], row['playback']

    def prune_loads(self, queue):
        # A late retry may replay any retained start. Keep the latest receipt
        # even after that start rolls out, so /version cannot revert its token.
        self.a.db.execute('''DELETE FROM sonos_radio_loads WHERE queue=? AND start IS NOT NULL
            AND sequence<>(SELECT max(sequence) FROM sonos_radio_loads WHERE queue=?)
            AND NOT EXISTS(SELECT 1 FROM speaker_queue_items i
                           WHERE i.queue=sonos_radio_loads.queue AND i.occurrence=sonos_radio_loads.start)''',
                          (queue, queue))

    def prepare_load(self, user, queue, params):
        if params.get('contextVersion') or params.get('queueVersion'):
            return
        self.prune_loads(queue)
        family, playback = self.load_scope(user, queue)
        active = self.a.db.execute('SELECT queue FROM sonos_radio_active WHERE family=? AND playback=?',
                                  (family, playback)).fetchone()
        latest = self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=? ORDER BY sequence DESC LIMIT 1',
                                  (queue,)).fetchone()
        if latest and (latest['start'] is None or active is None or active['queue'] == queue):
            return latest
        count = self.a.db.execute('SELECT count(*) FROM sonos_radio_loads WHERE queue=?', (queue,)).fetchone()[0]
        if count >= MAX_DURATION_TRACKS + 2:
            raise ValueError('Too many retained Sonos station starts.')
        first, last = self.a.db.execute('SELECT min(ordinal),max(ordinal) FROM speaker_queue_items WHERE queue=?',
                                       (queue,)).fetchone()
        # The first ever start uses the song already chosen by select_channel.
        # On upgrade there is no active pointer: conservatively reuse that
        # queue rather than interpreting an ordinary context read as a switch.
        _, state = self.load(user, queue)
        fresh = bool(state.get('channel')) and active is not None and (latest is not None or first != last)
        ticket = secrets.token_hex(16)
        self.a.db.execute('INSERT INTO sonos_radio_loads VALUES(?,?,?,?,NULL)',
                          (queue, ticket, latest['sequence'] + 1 if latest else 1, int(fresh)))
        return self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=? AND ticket=?',
                                 (queue, ticket)).fetchone()

    def prepare_start(self, user, queue, receipt, state):
        """Reserve one exact candidate without consuming a load or pruning."""
        self.load_scope(user, queue)
        if state.get('closed'):
            raise ValueError('This speaker session ended.')
        old = self.a.db.execute('SELECT occurrence FROM sonos_radio_prepared WHERE queue=? AND ticket=?',
                                (queue, receipt['ticket'])).fetchone()
        if old:
            item = self.queues.current(queue, old['occurrence'])
        elif receipt['fresh']:
            tail = self.a.db.execute('SELECT ordinal FROM speaker_queue_items WHERE queue=? ORDER BY ordinal DESC LIMIT 1',
                                     (queue,)).fetchone()
            recent = [row[0] for row in self.a.db.execute(
                'SELECT track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal DESC LIMIT 64', (queue,))]
            tid = self.queues.channel_track(state['channel'], list(reversed(recent)))
            if type(tid) is not int or tid not in self.s.library.tracks:
                raise ValueError('The channel has no available next song.')
            item = {'ordinal': tail['ordinal'] + 1, 'occurrence': secrets.token_hex(16), 'track': tid}
            # SpeakerQueues.window also prunes history. Context preparation
            # must keep every existing occurrence until the actual load.
            self.a.db.execute('INSERT INTO speaker_queue_items VALUES(?,?,?,?)',
                              (queue, item['ordinal'], item['occurrence'], tid))
        else:
            if state.get('channel'):
                item = dict(self.a.db.execute('SELECT * FROM speaker_queue_items WHERE queue=? ORDER BY ordinal LIMIT 1', (queue,)).fetchone())
            else:
                item = dict(self.a.db.execute('SELECT * FROM speaker_queue_items WHERE queue=? AND ordinal=?',
                    (queue, state.get('initial_ordinal', 0))).fetchone())
        if not old:
            self.a.db.execute('INSERT INTO sonos_radio_prepared VALUES(?,?,?)',
                              (queue, receipt['ticket'], item['occurrence']))
        return dict(item, ticket=receipt['ticket'])

    def validate_prepared(self, user, queue, prepared):
        """Fail closed after warming if the exact receipt or item changed."""
        self.load_scope(user, queue)
        row = self.a.db.execute('''SELECT l.start,p.occurrence FROM sonos_radio_loads l
            JOIN sonos_radio_prepared p ON p.queue=l.queue AND p.ticket=l.ticket
            WHERE l.queue=? AND l.ticket=?''', (queue, prepared['ticket'])).fetchone()
        if (row is None or row['occurrence'] != prepared['occurrence']
                or row['start'] not in (None, prepared['occurrence'])):
            raise ValueError('The prepared Sonos start is unavailable.')
        item = self.queues.current(queue, prepared['occurrence'])
        if any(item[key] != prepared[key] for key in ('ordinal', 'track')):
            raise ValueError('The prepared Sonos start changed.')
        latest = self.a.db.execute('SELECT ticket FROM sonos_radio_loads WHERE queue=? ORDER BY sequence DESC LIMIT 1',
                                   (queue,)).fetchone()
        if latest is None or latest['ticket'] != prepared['ticket']:
            raise DurationPending(context=True)

    def load_start(self, user, queue, params):
        if (params.get('reason') != 'load' or params.get('isExplicit') not in ('true', '1')
                or params.get('itemId')):
            return None, None
        version = params.get('contextVersion')
        match = re.fullmatch(r'ctx:[0-9]{1,6}:load:([a-f0-9]{32})',
                             version) if isinstance(version, str) and len(version) <= 64 else None
        receipt = self.a.db.execute('SELECT * FROM sonos_radio_loads WHERE queue=? AND ticket=?',
                                   (queue, match[1])).fetchone() if match else None
        if receipt is None:
            raise ValueError('Unknown Sonos station start.')
        if receipt['start'] is not None:
            self.queues.current(queue, receipt['start'])
            return receipt['start'], receipt['ticket']
        prepared = self.a.db.execute('SELECT occurrence FROM sonos_radio_prepared WHERE queue=? AND ticket=?',
                                     (queue, receipt['ticket'])).fetchone()
        if prepared:
            start = self.queues.current(queue, prepared['occurrence'])['occurrence']
        elif receipt['fresh']:
            tail = self.a.db.execute('SELECT ordinal,occurrence FROM speaker_queue_items WHERE queue=? ORDER BY ordinal DESC LIMIT 1',
                                     (queue,)).fetchone()
            extended = self.queues.window(user, queue, tail['occurrence'], upcoming=1)
            start = next(row['occurrence'] for row in extended['items'] if row['ordinal'] == tail['ordinal'] + 1)
        else:
            start = self.a.db.execute('SELECT occurrence FROM speaker_queue_items WHERE queue=? ORDER BY ordinal LIMIT 1',
                                      (queue,)).fetchone()[0]
        self.a.db.execute('UPDATE sonos_radio_loads SET start=? WHERE queue=? AND ticket=? AND start IS NULL',
                          (start, queue, receipt['ticket']))
        family, playback = self.load_scope(user, queue)
        self.a.db.execute('''INSERT INTO sonos_radio_active VALUES(?,?,?)
            ON CONFLICT(family,playback) DO UPDATE SET queue=excluded.queue''', (family, playback, queue))
        return start, receipt['ticket']

    def version_snapshot(self, user, queue, items=None):
        """One bounded cached-duration view for a version and its item window."""
        with self.a.transaction():
            _, state = self.load(user, queue)
            last = self.a.db.execute('SELECT max(ordinal) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0]
            retained = self.a.db.execute('''SELECT occurrence,track FROM speaker_queue_items
                WHERE queue=? ORDER BY ordinal LIMIT ?''', (queue, MAX_DURATION_TRACKS + 2)).fetchall()
            if not state.get('channel'):
                # Finite playlists can contain 10,000 occurrences. Track only
                # the last requested window; metadata work stays bounded and
                # the persisted selection/order is never truncated or pruned.
                tracks = (list(dict.fromkeys(row['track'] for row in items)) if items is not None
                          else state.get('sonos_duration_tracks'))
                if tracks is None:
                    tracks = list(dict.fromkeys(row['track'] for row in retained[:MAX_DURATION_TRACKS]))
                if len(tracks) > MAX_DURATION_TRACKS:
                    raise ValueError('The Sonos metadata window is too large.')
                if items is not None and state.get('sonos_duration_tracks') != tracks:
                    state['sonos_duration_tracks'] = tracks
                    self.a.db.execute('UPDATE speaker_queues SET state=? WHERE id=?',
                                      (json.dumps(state), queue))
                retained = [{'occurrence': str(tid), 'track': tid} for tid in tracks]
            pending = self.a.db.execute('''SELECT p.occurrence FROM sonos_radio_prepared p
                JOIN sonos_radio_loads l ON l.queue=p.queue AND l.ticket=p.ticket
                WHERE p.queue=? AND l.start IS NULL AND l.fresh=1''', (queue,)).fetchall()
            latest = self.a.db.execute('SELECT ticket FROM sonos_radio_loads WHERE queue=? ORDER BY sequence DESC LIMIT 1',
                                      (queue,)).fetchone()
        extra = (len(retained) == MAX_DURATION_TRACKS + 1 and len(pending) == 1
                 and pending[0]['occurrence'] == retained[-1]['occurrence'])
        if len(retained) > MAX_DURATION_TRACKS and not extra:
            raise ValueError('The Sonos radio metadata window is too large.')
        tids = list(dict.fromkeys(row['track'] for row in retained))
        durations = {}
        for offset in range(0, len(tids), MAX_DURATION_TRACKS):
            durations.update(self.service.playback.cached_durations(tids[offset:offset + MAX_DURATION_TRACKS]))
        # Include presentation-only year changes in the already bounded window
        # fingerprint. Refresh cached metadata without replacing occurrences,
        # changing queue order, or performing a new catalog/provider lookup.
        with self.s.library.index_lock:
            years = {tid: self.s.library.tracks.get(tid, {}).get('release_year') for tid in tids}
        duration_version = self.a.digest(json.dumps([(row['occurrence'], durations.get(row['track']), years.get(row['track']))
            for row in retained], separators=(',', ':')))[:12]
        catalog = self.a.digest(str(getattr(self.s.library, 'last_refresh_success', '')))[:12]
        queue_version = 'q:' + queue + ':' + str(last) + ':' + catalog + ':d:' + duration_version
        if self.service.unpack(state['content_id'])[0] == 'alexa-program':
            # A presentation change must refresh already cached windows while
            # retaining their queue and occurrence identities.
            queue_version += ':presentation:' + str(ALEXA_PRESENTATION_REVISION)
        # Hash the complete existing change state, retaining all invalidation
        # inputs while staying within the same firmware string-length limit.
        queue_version = base64.urlsafe_b64encode(hashlib.sha256(queue_version.encode()).digest()).decode().rstrip('=')
        return ({'contextVersion': self.context_version(queue, latest['ticket'] if latest else None),
                'queueVersion': 'q:' + queue_version}, durations)

    @staticmethod
    def policies(*, finite=False):
        return {'canShuffle': finite, 'canRepeat': finite, 'canRepeatOne': finite,
                'canSkip': True, 'limitedSkips': False, 'canSkipBack': True,
                'canSkipToItem': True, 'canSeek': True, 'canCrossfade': True}

    def context(self, user, queue, params=None, *, wait_for_start=False):
        prepared = None
        with self.a.transaction():
            _, state = self.load(user, queue)
            # Only the real GET's empty cached versions can prepare a load.
            # Direct metadata reads and /version never establish active state.
            if params is not None:
                receipt = self.prepare_load(user, queue, params)
                if (receipt is not None and receipt['start'] is None
                        and (self.service.unpack(state['content_id'])[0] == 'channel' or not state.get('channel'))):
                    prepared = self.prepare_start(user, queue, receipt, state)
            first = self.a.db.execute('SELECT track FROM speaker_queue_items WHERE queue=? ORDER BY ordinal LIMIT 1',
                                      (queue,)).fetchone()
        if prepared:
            if wait_for_start:
                self.service.playback.prepare_start_duration(prepared['track'])
            else:
                self.service.playback.warm_durations([prepared['track']], wait_seconds=.75)
            with self.a.transaction():
                _, state = self.load(user, queue)
                if state.get('closed'):
                    raise ValueError('This speaker session ended.')
                self.validate_prepared(user, queue, prepared)
                versions, durations = self.version_snapshot(user, queue, [prepared])
                try:
                    metadata = self.service.playback.metadata(prepared['track'], durations=durations)
                except LookupError:
                    pass  # Preserve the removed occurrence's tombstone.
                else:
                    if not self.service.playback.duration(metadata.get('duration')):
                        raise DurationPending(context=True)
        else:
            if first:
                self.service.playback.warm_durations([first['track']], wait_seconds=0)
            versions = self.versions(user, queue)
        # Both URLs are public: station artwork identifies the container,
        # while the Arrify mark identifies the service that supplies it.
        artwork = self.auth.origin + '/sonos-assets/service-logo-200.png?v=mark-v2'
        station_artwork = self.service.artwork.url(state['channel']) if state.get('channel') else None
        station_artwork = station_artwork or artwork
        name = state['label']
        if self.service.unpack(state['content_id'])[0] == 'alexa-program':
            name = self.service.program_handoffs.program(user, state['content_id'])['title']
        container_type = 'trackList.program' if state.get('channel') else 'playlist'
        return {**versions, 'container': {'type': container_type,
                'name': name, 'id': {'objectId': state['content_id']},
                'imageUrl': station_artwork, 'service': {'name': 'Arrify', 'imageUrl': artwork}},
                'playbackPolicies': self.policies(finite=not state.get('channel')),
                'reports': {'sendUpdateAfterMillis': 500, 'periodicIntervalMillis': 20000}}

    def ready_window(self, snapshot, durations, center, upcoming, *, initial_load=False, unavailable=()):
        """Publish a contiguous ready window without discarding reservations.

        A player may keep this metadata for ten minutes. A background read
        completing after publication cannot repair an already cached item.
        Require the current recording. An explicit load may begin with it
        alone; background requests at an empty ready edge must retry while
        that recording plays, rather than silently exhausting playback.
        """
        rows = snapshot['items']
        offset = next((index for index, row in enumerate(rows) if row['occurrence'] == center), 0)
        def ready(row):
            # Removed recordings must remain tombstones so the player can
            # skip their exact occurrences, rather than await impossible tags.
            return row['track'] in unavailable or self.service.playback.duration(durations.get(row['track']))
        if not ready(rows[offset]):
            raise DurationPending()
        first, last = offset, offset + 1
        while first > 0 and ready(rows[first - 1]):
            first -= 1
        while last < len(rows) and ready(rows[last]):
            last += 1
        if last < len(rows):
            # Promote the next unpublished recording over unrelated lookahead.
            # No account transaction or file read is held by this request.
            self.service.playback.warm_durations([rows[last]['track']], wait_seconds=0)
        if (upcoming and last == offset + 1 and not initial_load
                and (last < len(rows) or not snapshot['end'])):
            raise DurationPending(future=True)
        return (rows[first:last], snapshot['beginning'] and first == 0,
                snapshot['end'] and last == len(rows))

    def window(self, user, queue, params):
        previous = int(params.get('previousWindowSize', '0'))
        upcoming = int(params.get('upcomingWindowSize', '9'))
        if previous < 0 or upcoming < 0:
            raise ValueError('Choose a non-negative Sonos window.')
        with self.a.transaction():
            _, state = self.load(user, queue)
            start, ticket = self.load_start(user, queue, params)
            # An empty-item load begins at the reserved occurrence. Returning
            # older look-behind here would cause Sonos to start an old song.
            snapshot = self.queues.window(user, queue, start or params.get('itemId') or None,
                                         previous=0 if start else min(previous, 32), upcoming=min(upcoming, 32))
            self.prune_loads(queue)
        center = start or params.get('itemId')
        offset = next((index for index, row in enumerate(snapshot['items']) if row['occurrence'] == center), 0)
        priority = snapshot['items'][offset:] + list(reversed(snapshot['items'][:offset]))
        self.service.playback.warm_durations([row['track'] for row in priority], wait_seconds=.75)
        with self.a.transaction():
            _, state = self.load(user, queue)
            # Re-read the exact reserved occurrence after warming, rather than
            # serializing a window that another request may have retired.
            snapshot = self.queues.window(user, queue, start or params.get('itemId') or None,
                                         previous=0 if start else min(previous, 32), upcoming=min(upcoming, 32))
            self.prune_loads(queue)
            versions, durations = self.version_snapshot(user, queue, snapshot['items'])
        if ticket:
            versions['contextVersion'] = self.context_version(queue, ticket)
        metadata_by_track, unavailable = {}, set()
        for row in snapshot['items']:
            tid = row['track']
            if tid in metadata_by_track:
                continue
            try:
                metadata_by_track[tid] = self.service.playback.metadata(tid, durations=durations, title_limit=76)
            except LookupError:
                metadata_by_track[tid] = None
                unavailable.add(tid)
        visible, beginning, end = self.ready_window(snapshot, durations, center, upcoming,
                                                    initial_load=bool(start and ticket), unavailable=unavailable)
        items = []
        for row in visible:
            metadata = metadata_by_track[row['track']]
            if metadata is None:
                items.append({'id': row['occurrence'], 'deleted': True})
                continue
            track = {'id': {'objectId': self.service.object_id('track', row['track'])},
                     'name': metadata['title'], 'artist': {'name': metadata['artist'][:76]},
                     'album': {'name': metadata['album'][:76]}, 'contentType': 'audio/mpeg',
                     'imageUrl': self.service.playback.media_url(user, row['track'], 'artwork')}
            if 'duration' in metadata:
                track['durationMillis'] = metadata['duration'] * 1000
            items.append({'id': row['occurrence'], 'track': track,
                          'policies': {key: value for key, value in self.policies().items()
                                       if key not in ('limitedSkips', 'canShuffle', 'canRepeat', 'canRepeatOne')}})
        result = {**versions, 'includesBeginningOfQueue': beginning,
                  'includesEndOfQueue': end, 'items': items}
        if start and ticket and self.service.unpack(state['content_id'])[0] == 'alexa-program':
            scoped = self.service.program_handoffs.resolve(user, state['content_id'])
            with self.a.lock:
                receipt = self.a.db.execute('SELECT sequence FROM sonos_radio_loads WHERE queue=? AND ticket=?',
                                            (queue, ticket)).fetchone()
            first = snapshot['items'][0] if snapshot['items'] else None
            if (receipt and receipt['sequence'] == 1 and first and first['ordinal'] == scoped.get('firstOrdinal', 0)
                    and first['track'] not in unavailable
                    and first['track'] == scoped['firstTrack'] and self.auth.now() < scoped['initialAdmissionUntil']):
                position = scoped['initialPositionMillis']
                if type(position) is int and 0 <= position < durations.get(first['track'], 86400) * 1000:
                    result['windowPlayhead'] = {'itemId': start, 'positionMillis': position}
        return result

    def report(self, user, queue, data):
        if not isinstance(data, dict) or not isinstance(data.get('items'), list) or len(data['items']) > 100:
            raise ValueError('Invalid Sonos usage report.')
        report_id = data.get('reportId')
        if report_id is not None and (not isinstance(report_id, str) or not 1 <= len(report_id) <= 512):
            raise ValueError('Invalid Sonos usage report.')
        if report_id is None:
            report_id = self.a.digest(json.dumps(data, sort_keys=True, separators=(',', ':')))
        else:
            report_id = self.a.digest(report_id)
        with self.a.transaction():
            self.load(user, queue)
            for report in data['items']:
                if (not isinstance(report, dict) or report.get('type') not in ('update', 'final')
                        or type(report.get('durationPlayedMillis')) is not int
                        or not 0 <= report['durationPlayedMillis'] <= 86400000):
                    raise ValueError('Invalid Sonos usage item.')
                item = self.queues.current(queue, report.get('id'))
                self.a.db.execute('''INSERT INTO sonos_usage_reports VALUES(?,?,?,?,?,?)
                    ON CONFLICT(queue,report,occurrence) DO UPDATE SET
                      kind=CASE WHEN sonos_usage_reports.kind='final' THEN 'final' ELSE excluded.kind END,
                      played_ms=max(sonos_usage_reports.played_ms,excluded.played_ms),received=excluded.received''',
                    (queue, report_id, item['occurrence'], report['type'], report['durationPlayedMillis'], int(self.auth.now())))
        # These are asynchronous usage reports, not a current-playback signal.
        # Do not advance the queue, enforce skips or mark a speaker playing.
        return {}
