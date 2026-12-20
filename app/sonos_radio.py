"""Native Sonos programmed radio: durable windows with stable occurrences.

Sonos supplies a playback ID constant for the session, including coordinator
changes. Window prefetch and asynchronous usage reports do not move its cursor
or assert that a speaker is currently playing.
"""
import hashlib
import json
from .alexa_playback import AlexaPlayback
from .channels import PersonalStations
from .speaker_queues import SpeakerQueues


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
        return {'id': self.service.object_id('channel', self.channel_key(definition['slug'])),
                'itemType': 'program', 'title': definition['name'][:200], 'mimeType': 'audio/mpeg',
                'streamMetadata': {'logo': self.auth.origin + '/sonos-assets/logo.png'}}

    def definition(self, user, container):
        kind, key = self.service.unpack(container)
        if kind != 'channel':
            raise LookupError('Unknown Sonos channel.')
        result = next((row for row in self.channels(user) if self.channel_key(row['slug']) == key), None)
        if result is None:
            raise LookupError('Unknown Sonos channel.')
        return result

    def session(self, user, container, playback_id, *, create=True):
        if (not isinstance(playback_id, str) or not 1 <= len(playback_id) <= 1024
                or any(ord(c) < 32 for c in playback_id)):
            raise ValueError('A Sonos playback session is required.')
        playback = self.a.digest(playback_id)
        with self.a.lock:
            row = self.a.db.execute('SELECT queue FROM sonos_radio_sessions WHERE family=? AND playback=? AND container=?',
                                   (user['family'], playback, container)).fetchone()
        if row:
            return row['queue']
        if not create:
            raise LookupError('Unknown Sonos playback session.')
        definition = self.definition(user, container)
        selected = self.selector.select_channel(user['id'], definition['name'])
        with self.a.transaction():
            row = self.a.db.execute('SELECT queue FROM sonos_radio_sessions WHERE family=? AND playback=? AND container=?',
                                   (user['family'], playback, container)).fetchone()
            if row:
                return row['queue']
            queue = self.queues.create(user, selected['ids'], label=selected['label'], content_id=container,
                                       channel=selected['channel'], request='sonos-radio:' + playback + ':' + container)
            self.a.db.execute('INSERT INTO sonos_radio_sessions VALUES(?,?,?,?)',
                              (user['family'], playback, container, queue))
        return queue

    def versions(self, user, queue):
        with self.a.transaction():
            _, state = self.queues.load(user, queue)
            last = self.a.db.execute('SELECT max(ordinal) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0]
        catalog = self.a.digest(str(getattr(self.s.library, 'last_refresh_success', '')))[:12]
        return {'contextVersion': 'ctx:' + queue, 'queueVersion': 'q:' + queue + ':' + str(last) + ':' + catalog}

    @staticmethod
    def policies():
        return {'canSkip': True, 'limitedSkips': False, 'canSkipBack': True,
                'canSkipToItem': True, 'canSeek': True, 'canCrossfade': True}

    def context(self, user, queue):
        with self.a.transaction():
            _, state = self.queues.load(user, queue)
        return {**self.versions(user, queue), 'container': {'type': 'trackList.program',
                'name': state['label'], 'id': {'objectId': state['content_id']}},
                'playbackPolicies': self.policies(),
                'reports': {'sendUpdateAfterMillis': 500, 'periodicIntervalMillis': 20000}}

    def window(self, user, queue, params):
        previous = int(params.get('previousWindowSize', '0'))
        upcoming = int(params.get('upcomingWindowSize', '9'))
        if previous < 0 or upcoming < 0:
            raise ValueError('Choose a non-negative Sonos window.')
        snapshot = self.queues.window(user, queue, params.get('itemId') or None,
                                     previous=min(previous, 32), upcoming=min(upcoming, 32))
        items = []
        for row in snapshot['items']:
            try:
                metadata = self.service.playback.metadata(row['track'])
            except LookupError:
                items.append({'id': row['occurrence'], 'deleted': True})
                continue
            track = {'id': {'objectId': self.service.object_id('track', row['track'])},
                     'name': metadata['title'][:76], 'artist': {'name': metadata['artist'][:76]},
                     'album': {'name': metadata['album'][:76]}, 'contentType': 'audio/mpeg',
                     'imageUrl': self.service.playback.media_url(user, row['track'], 'artwork')}
            if 'duration' in metadata:
                track['durationMillis'] = metadata['duration'] * 1000
            items.append({'id': row['occurrence'], 'track': track,
                          'policies': {key: value for key, value in self.policies().items() if key != 'limitedSkips'}})
        return {**self.versions(user, queue), 'includesBeginningOfQueue': snapshot['beginning'],
                'includesEndOfQueue': snapshot['end'], 'items': items}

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
            self.queues.load(user, queue)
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
