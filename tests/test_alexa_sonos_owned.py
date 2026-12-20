"""Real state/store + fake LAN: ownership, metadata, lifecycle and write recovery."""
import json
import secrets
import threading
from types import SimpleNamespace
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as E

from app.alexa import configuration
from app.alexa_sonos import SonosObserver
from app.alexa_sonos_owned import OwnedSonosQueues, OWNER_PREFIX
from app.alexa_sonos_queue_client import QueueWriteUncertain
from app.speaker_queues import SpeakerQueues
from app.edgewatch import alexa_sessions
from test_alexa import Fixture, CONFIG

COORDINATOR = 'RINCON_00112233445501400'


class Renderer:
    def __init__(self):
        self.uri, self.source, self.state, self.position = '', '', 'PLAYING', 12
        self.current, self.native = 1, None
        self.queues = {0: {'owner': 'user', 'context': 'untouched', 'items': [], 'update': 7}}
        self.calls, self.before, self.lose = [], None, None

    def observed(self, address, action, deadline):
        return self.call(address, action, {}, deadline)

    def call(self, address, action, values, deadline, *, queue=False):
        if self.before:
            self.before(action, values)
        if action not in ('GetPositionInfo', 'GetMediaInfo', 'GetTransportInfo', 'Browse', 'AttachQueue'):
            self.calls.append((action, dict(values)))
        result = {}
        if action == 'GetPositionInfo':
            uri, duration = self.uri, 60
            if self.native is not None:
                items = self.queues[self.native]['items']
                uri = items[self.current - 1][0] if items else ''
                if items:
                    duration = E.fromstring(items[self.current - 1][1]).find('{*}item/{*}res').get('duration', '0:00:00')
            return {'TrackURI': uri, 'Track': str(self.current), 'RelTime': '0:%02d:%02d' % (self.position // 60, self.position % 60),
                    'TrackDuration': duration if isinstance(duration, str) else '0:01:00'}
        if action == 'GetMediaInfo':
            return {'CurrentURI': self.source or self.uri}
        if action == 'GetTransportInfo':
            return {'CurrentTransportState': self.state}
        if action == 'CreateQueue':
            if values['QueuePolicy'] != '':
                # The advertised field is a string. The receiver accepts the
                # empty default and rejects "0" with UPnP ArgumentValueInvalid.
                raise ValueError('Unsupported receiver queue policy.')
            qid = max(self.queues) + 1
            self.queues[qid] = {'owner': values['QueueOwnerID'], 'context': values['QueueOwnerContext'], 'items': [], 'update': 0}
            result = {'QueueID': str(qid)}
        elif action == 'AttachQueue':
            qid, row = next((qid, row) for qid, row in self.queues.items() if row['owner'] == values['QueueOwnerID'])
            result = {'QueueID': str(qid), 'QueueOwnerContext': row['context']}
        elif action == 'Browse':
            row = self.queues[values['QueueID']]
            tree = E.Element('DIDL-Lite')
            for uri, _ in row['items']:
                item = E.SubElement(tree, 'item'); E.SubElement(item, 'res').text = uri
            result = {'Result': E.tostring(tree, encoding='unicode'), 'TotalMatches': str(len(row['items'])),
                      'NumberReturned': str(len(row['items'])), 'UpdateID': str(row['update'])}
        elif action == 'AddURI':
            row = self.queues[values['QueueID']]
            if values['UpdateID'] != row['update']:
                raise QueueWriteUncertain(action)
            row['items'].append((values['EnqueuedURI'], values['EnqueuedURIMetaData']))
            row['update'] += 1
            result = {'FirstTrackNumberEnqueued': str(len(row['items'])), 'NumTracksAdded': '1',
                      'NewQueueLength': str(len(row['items'])), 'NewUpdateID': str(row['update'])}
        elif action == 'RemoveTrackRange':
            row = self.queues[values['QueueID']]
            start, count = values['StartingIndex'], values['NumberOfTracks']
            del row['items'][start:start + count]
            if self.native == values['QueueID'] and start < self.current - 1:
                self.current -= count
            row['update'] += 1
            result = {'NewUpdateID': str(row['update'])}
        elif action == 'SetAVTransportURI':
            self.source = values['CurrentURI']
            self.native = int(self.source.split('#')[1])
            self.current, self.position, self.state = 1, 0, 'STOPPED'
        elif action == 'Seek':
            if values['Unit'] == 'TRACK_NR':
                self.current, self.position = int(values['Target']), 0
            else:
                h, m, s = map(int, values['Target'].split(':')); self.position = h * 3600 + m * 60 + s
        elif action in ('Play', 'Pause', 'Stop'):
            self.state = {'Play': 'PLAYING', 'Pause': 'PAUSED_PLAYBACK', 'Stop': 'STOPPED'}[action]
        if self.lose == action:
            self.lose = None
            raise QueueWriteUncertain(action)
        return result

    def advance(self):
        if self.current < len(self.queues[self.native]['items']):
            self.current += 1; self.position = 0
        else:
            self.position = 60; self.state = 'STOPPED'


class OwnedQueueTests(Fixture):
    def setUp(self):
        super().setUp()
        self.linked()
        self.library.technical = lambda tid: {'duration': 60}
        for tid in range(4, 40):
            self.library.tracks[tid] = {'id': tid, 'title': 'Track ' + str(tid), 'artist': 'Artist One', 'album': 'Test album'}
        self.renderer = Renderer()
        self.rooms = ({'address': '192.168.1.50', 'name': 'Any renamed room', 'coordinator': COORDINATOR},)
        self.discovery = SimpleNamespace(snapshot=lambda: self.rooms, close=lambda: None)
        self.observer = SonosObserver(self.playback, CONFIG['origin'], None,
            get=self.renderer.observed, clock=lambda: self.clock, discovery=self.discovery)
        self.addCleanup(self.observer.close)
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call,
                                       clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)
        self.first = self.play('play', kind='artist', query='Artist One')['play']
        self.renderer.uri = self.first['url']

    def activate(self, *, paused=False):
        self.play('started', token=self.first['token'], device_id='renderer-one')
        if paused:
            self.renderer.state = 'PAUSED_PLAYBACK'
        self.bridge.tick()
        routes = self.bridge.load_routes()
        self.assertEqual(len(routes), 1)
        self.assertNotEqual(routes[0]['mode'], 'uncertain')
        return routes[0]

    def command(self, action, **values):
        return self.bridge.execute(self.tokens['access_token'], {'action': action, 'device_id': 'echo-one',
            'request_id': secrets.token_hex(12), **values})

    def uri_claims(self, uri):
        parsed = urlsplit(uri)
        return self.bridge.playback.claims(parse_qs(parsed.query)['grant'][0], int(parsed.path.rsplit('/', 1)[1][:-4]), 'audio')

    def test_flag_is_explicit_and_implies_uuid_discovery(self):
        self.assertNotIn('sonos_owned_queues', configuration(dict(CONFIG, enabled=True), CONFIG['origin']))
        config = configuration(dict(CONFIG, enabled=True, sonos_owned_queues=True), CONFIG['origin'])
        self.assertTrue(config['sonos_owned_queues']); self.assertTrue(config['sonos_discovery'])

    def test_first_track_moves_to_nondefault_queue_with_rich_metadata_and_offset(self):
        route = self.activate()
        self.assertGreater(route['native'], 0)
        self.assertEqual(self.renderer.position, 12)
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(self.renderer.queues[0]['update'], 7)
        self.assertEqual(len(route['entries']), 2)
        for uri, raw in self.renderer.queues[route['native']]['items']:
            node = E.fromstring(raw).find('{*}item')
            self.assertTrue(node.findtext('{*}title')); self.assertTrue(node.findtext('{*}artist'))
            self.assertTrue(node.findtext('{*}albumArtURI'))
            self.assertEqual(node.find('{*}res').get('duration'), '0:01:00')
            self.uri_claims(uri)

    def test_paused_migration_and_restart_renew_without_play(self):
        route = self.activate(paused=True)
        self.assertFalse(any(action == 'Play' for action, _ in self.renderer.calls))
        uri = self.renderer.queues[route['native']]['items'][0][0]
        self.clock += 90000
        with self.assertRaises(PermissionError):
            self.uri_claims(uri)
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call, clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)
        self.bridge.tick()
        self.uri_claims(uri)
        self.assertFalse(any(action == 'Play' for action, _ in self.renderer.calls))
        self.tokens = self.auth.token({'client_id': CONFIG['client_id'], 'grant_type': 'refresh_token',
                                      'refresh_token': self.tokens['refresh_token']})
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_startup_does_not_adopt_historical_paused_sources_without_a_fresh_action(self):
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.clock += 31
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])
        self.assertEqual(self.bridge.load_routes(), [])
        result = self.command('resume')
        self.assertNotIn('control_unconfirmed', result)
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'paused')  # next physical poll promotes actual state
        self.assertEqual(self.renderer.state, 'PLAYING')
        self.assertEqual(sum(action == 'Play' for action, _ in self.renderer.calls), 1)

    def test_recent_pause_intent_cannot_restart_a_renderer_that_has_not_paused_yet(self):
        self.play('started', token=self.first['token'], device_id='renderer-one')
        self.command('pause', token=self.first['token'])
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, [])
        self.assertEqual(self.bridge.load_routes(), [])
        self.renderer.state = 'PAUSED_PLAYBACK'
        self.bridge.tick()
        self.assertTrue(self.bridge.load_routes())
        self.assertFalse(any(action == 'Play' for action, _ in self.renderer.calls))

    def test_refill_grant_remains_valid_and_history_counts_only_observed_play(self):
        route = self.activate()
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 1)
        self.renderer.advance(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(len(route['entries']), 3)
        self.uri_claims(self.renderer.queues[route['native']]['items'][-1][0])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 2)
        self.bridge.tick()
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 2)

    def test_late_events_are_fenced_before_legacy_cache_and_state_mutation(self):
        self.activate()
        before = self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0]
        for action in ('started', 'stopped', 'finished', 'failed', 'nearly_finished'):
            result = self.command(action, token=self.first['token'])
            self.assertEqual(result, {})
        self.assertEqual(self.a.db.execute('SELECT state FROM alexa_playback').fetchone()[0], before)
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_source_change_prevents_control_and_invalidates_owned_grant(self):
        route = self.activate()
        uri = self.renderer.queues[route['native']]['items'][0][0]
        count = len(self.renderer.calls)
        self.renderer.source = 'https://other.example.com/new-selection'
        self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertEqual(len(self.renderer.calls), count)
        self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertEqual(len(self.renderer.calls), count)
        # A historical legacy URI coming back does not release a detached
        # device fence. Only a fresh explicit selection can do that.
        self.renderer.native = None
        self.renderer.uri = self.first['url']; self.renderer.source = self.first['url']
        self.bridge.tick()
        self.assertEqual(len(self.renderer.calls), count)
        with self.assertRaises(PermissionError):
            self.uri_claims(uri)

    def test_detached_room_allows_only_an_explicit_new_legacy_selection(self):
        self.activate()
        self.renderer.source = 'https://other.example.com/new-source'
        result = self.command('play', kind='song', query='Other song')
        self.assertIn('play', result)
        self.assertEqual(self.bridge.load_routes(), [])
        self.assertEqual(result['play']['title'], 'Other song')

    def test_unknown_queue_edit_cancels_control_without_rewrite(self):
        route = self.activate()
        self.renderer.queues[route['native']]['update'] += 1
        count = len(self.renderer.calls)
        self.assertTrue(self.command('next')['control_unconfirmed'])
        self.assertEqual(len(self.renderer.calls), count)

    def test_lost_play_reply_is_read_back_once_without_duplicate_play(self):
        self.activate(paused=True)
        self.renderer.lose = 'Play'
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.assertEqual(sum(action == 'Play' for action, _ in self.renderer.calls), 1)

    def test_request_retry_uses_current_generation_and_does_not_replay(self):
        self.activate()
        data = {'action': 'play', 'device_id': 'echo-one', 'request_id': 'new-selection', 'kind': 'song', 'query': 'Other song'}
        first = self.bridge.execute(self.tokens['access_token'], data)
        count = len(self.renderer.calls)
        second = self.bridge.execute(self.tokens['access_token'], data)
        self.assertEqual(first, second); self.assertEqual(len(self.renderer.calls), count)
        self.assertEqual(self.bridge.load_routes()[0]['entries'][0]['track'], 3)

    def test_ambiguous_copied_legacy_source_never_selects_a_room(self):
        self.rooms += ({'address': '192.168.1.51', 'name': 'Another room',
                        'coordinator': 'RINCON_AABBCCDDEEFF01400'},)
        self.bridge.tick()
        self.assertEqual(self.renderer.calls, []); self.assertEqual(self.bridge.load_routes(), [])

    def test_family_revocation_stops_controls_and_media(self):
        route = self.activate()
        uri = self.renderer.queues[route['native']]['items'][0][0]
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        count = len(self.renderer.calls)
        self.bridge.tick()
        with self.assertRaises(PermissionError):
            self.uri_claims(uri)
        self.assertEqual(len(self.renderer.calls), count)

    def test_native_window_stays_bounded_and_previous_history_is_retained(self):
        self.activate()
        for _ in range(18):
            self.renderer.advance(); self.bridge.tick()
            route = self.bridge.load_routes()[0]
            self.assertLessEqual(len(route['entries']), 10)
            self.assertEqual(len(route['entries']), len(self.renderer.queues[route['native']]['items']))
        self.assertNotIn('control_unconfirmed', self.command('previous'))
        self.assertEqual(self.renderer.current, 8)

    def test_missing_add_reply_and_unavailable_readback_reconcile_after_restart(self):
        self.activate()
        self.renderer.advance()
        self.renderer.lose = 'AddURI'
        failed = False
        def disrupt(action, values):
            nonlocal failed
            if (action == 'Browse' and not failed and self.renderer.lose is None
                    and self.renderer.calls[-1][0] == 'AddURI'):
                failed = True
                raise OSError('unavailable')
        self.renderer.before = disrupt
        self.bridge.tick()
        pending = self.bridge.load_routes()[0]
        self.assertEqual(pending['pending']['action'], 'AddURI')
        additions = sum(action == 'AddURI' for action, _ in self.renderer.calls)
        self.renderer.before = None
        self.bridge.close()
        self.bridge = OwnedSonosQueues(self.playback, self.observer, send=self.renderer.call, clock=lambda: self.clock, start=False)
        self.addCleanup(self.bridge.close)
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'active'); self.assertIsNone(route['pending'])
        self.assertEqual(additions, sum(action == 'AddURI' for action, _ in self.renderer.calls))
        self.uri_claims(self.renderer.queues[route['native']]['items'][-1][0])

    def test_missing_prune_reply_reconciles_expected_after_list(self):
        self.activate()
        for _ in range(8):
            self.renderer.advance(); self.bridge.tick()
        self.renderer.advance(); self.renderer.lose = 'RemoveTrackRange'
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['pending']['action'], 'RemoveTrackRange')
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'active'); self.assertIsNone(route['pending'])
        self.assertEqual(len(route['entries']), 10)
        self.assertEqual(sum(action == 'RemoveTrackRange' for action, _ in self.renderer.calls), 1)

    def test_interrupted_paused_install_keeps_intended_position_until_explicit_resume(self):
        self.renderer.state = 'PAUSED_PLAYBACK'
        failed = False
        def interrupt(action, values):
            nonlocal failed
            if action == 'Seek' and values.get('Unit') == 'REL_TIME' and not failed:
                failed = True
                raise OSError('unavailable before transmission')
        self.renderer.before = interrupt
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'uncertain')
        self.assertEqual(route['intent']['offset'], 12)
        self.assertEqual(self.renderer.position, 0)
        self.renderer.before = None
        self.bridge.tick()
        self.assertFalse(any(action == 'Play' for action, _ in self.renderer.calls))
        self.assertNotIn('control_unconfirmed', self.command('resume'))
        self.assertEqual(self.renderer.position, 12)
        self.assertEqual(self.renderer.state, 'PLAYING')

    def test_retry_after_missing_seek_reply_never_skips_twice(self):
        self.activate()
        self.renderer.lose = 'Seek'
        data = {'action': 'next', 'device_id': 'echo-one', 'request_id': 'same-request'}
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_unconfirmed'])
        count = len(self.renderer.calls)
        self.assertTrue(self.bridge.execute(self.tokens['access_token'], data)['control_pending'])
        self.assertEqual(count, len(self.renderer.calls))
        self.assertEqual(self.renderer.current, 2)

    def test_loop_off_removes_unstarted_repeat_at_final_item(self):
        self.activate()
        self.command('play', kind='album', query='First album')
        self.command('loop_on')
        self.renderer.advance(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(len(route['entries']), 3)
        self.assertNotIn('control_unconfirmed', self.command('loop_off'))
        route = self.bridge.load_routes()[0]
        self.assertEqual(len(route['entries']), 2)
        self.renderer.advance(); self.bridge.tick()
        count = sum(action == 'Play' for action, _ in self.renderer.calls)
        self.bridge.tick()
        self.assertEqual(self.renderer.state, 'STOPPED')
        self.assertEqual(sum(action == 'Play' for action, _ in self.renderer.calls), count)

    def test_interrupted_loop_off_does_not_readd_the_removed_repeat_after_recovery(self):
        self.activate()
        self.command('play', kind='album', query='First album')
        self.command('loop_on')
        self.renderer.advance(); self.bridge.tick()
        self.renderer.lose = 'RemoveTrackRange'
        self.assertTrue(self.command('loop_off')['control_unconfirmed'])
        self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(len(route['entries']), 2)
        self.assertEqual(len(self.renderer.queues[route['native']]['items']), 2)
        self.renderer.advance(); self.bridge.tick()
        self.assertEqual(self.renderer.state, 'STOPPED')

    def test_shuffle_preserves_full_loop_selection_and_unshuffle_unheard_order(self):
        self.activate()
        self.command('play', kind='album', query='First album')
        self.command('loop_on')
        self.renderer.advance(); self.bridge.tick()
        with patch('app.alexa_sonos_owned.random.SystemRandom.shuffle', lambda owner, values: values.reverse()):
            self.assertNotIn('control_unconfirmed', self.command('shuffle_on'))
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['initial_ids'], [2])
        self.assertEqual(route['loop_ids'], [2, 1])
        self.bridge.tick(); self.renderer.advance(); self.bridge.tick()
        self.renderer.advance(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['entries'][self.renderer.current - 1]['track'], 1)
        self.assertNotIn('control_unconfirmed', self.command('shuffle_off'))
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['loop_ids'], [1, 2])
        self.assertEqual(route['initial_ids'], [1])  # both songs were heard this cycle

    def test_unrelated_queue_creation_does_not_delete_expired_paused_owned_state(self):
        route = self.activate(paused=True)
        self.clock += 90000
        music = SpeakerQueues(self.s, self.auth, 'alexa-music', now=lambda: self.clock)
        music.create(self.bridge.user(route), [1], label='Unrelated Echo', request='new', content_id='new')
        self.assertTrue(self.a.db.execute('SELECT 1 FROM speaker_queues WHERE id=?', (route['queue'],)).fetchone())
        self.bridge.tick()
        self.uri_claims(self.renderer.queues[route['native']]['items'][0][0])

    def test_source_change_while_duration_is_pending_prevents_selection(self):
        def details(tid):
            self.renderer.source = 'https://other.example.com/selected-during-details'
            return {'duration': 60}
        self.library.technical = details
        self.bridge.tick()
        self.assertFalse(any(action == 'SetAVTransportURI' for action, _ in self.renderer.calls))
        self.assertFalse(any(action == 'Play' for action, _ in self.renderer.calls))

    def test_prepared_queue_edit_after_final_add_prevents_initial_source_selection(self):
        changed = False
        def edit(action, values):
            nonlocal changed
            if (action == 'GetPositionInfo' and not changed and self.renderer.native is None
                    and sum(name == 'AddURI' for name, _ in self.renderer.calls) == 2):
                changed = True
                queue = self.renderer.queues[max(self.renderer.queues)]
                queue['context'] = 'unexpected-owner'
                queue['update'] += 1
        self.renderer.before = edit
        self.bridge.tick()
        self.assertTrue(changed)
        self.assertFalse(any(action in ('SetAVTransportURI', 'Play') for action, _ in self.renderer.calls))
        self.assertEqual(self.renderer.uri, self.first['url'])

    def test_coordinator_id_tracks_address_and_name_changes_but_not_a_different_device(self):
        route = self.activate()
        self.rooms = ({'address': '192.168.1.99', 'name': 'New name', 'coordinator': COORDINATOR},)
        self.bridge.tick()
        self.assertEqual(self.bridge.snapshot()[0]['device'], 'New name')
        self.rooms = ({'address': '192.168.1.99', 'name': 'New name',
                       'coordinator': 'RINCON_AABBCCDDEEFF01400'},)
        count = len(self.renderer.calls)
        self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertEqual(len(self.renderer.calls), count)
        self.assertEqual(self.bridge.snapshot(), [])

    def test_durable_route_contains_no_media_urls_or_grants(self):
        self.activate()
        state = self.a.db.execute('SELECT state FROM alexa_sonos_owned_routes').fetchone()[0]
        self.assertNotIn('https://', state); self.assertNotIn('grant=', state)

    def test_observation_feed_uses_actual_owned_state_and_rechecks_account_validity(self):
        self.activate()
        self.s.alexa = SimpleNamespace(playback=self.playback, sonos=self.observer, sonos_continuity=self.bridge)
        rows = alexa_sessions(self.s)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]['title'], 'First song')
        self.assertEqual(rows[0]['source'], 'alexa')
        self.assertEqual(rows[0]['output'], 'Sonos')
        self.assertEqual(rows[0]['duration_seconds'], 60)
        self.assertNotIn('grant=', json.dumps(rows))
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        self.assertEqual(alexa_sessions(self.s), [])

    def test_channel_history_grants_and_duration_work_remain_bounded(self):
        self.activate()
        route = self.bridge.load_routes()[0]
        proof, _ = self.bridge.verify(route)
        reads = []
        self.library.technical = lambda tid: reads.append(tid) or {'duration': 60}
        self.bridge.playback.channel_track = lambda slug, recent: (recent[-1] % 3 + 1) if recent else 1
        self.bridge.install(self.bridge.user(route), route['device'], COORDINATOR,
            {'ids': [1], 'label': 'Channel fixture', 'channel': 'fixture'}, proof,
            request='explicit-channel-test', aliases=route['aliases'], play=True, offset=0)
        for _ in range(140):
            self.renderer.advance(); self.bridge.tick()
        route = self.bridge.load_routes()[0]
        self.assertEqual(route['mode'], 'active')
        self.assertLessEqual(len(route['entries']), 10)
        self.assertLessEqual(len(self.bridge.details.duration_reads), 64)
        self.assertGreater(len(reads), 100)
        self.assertLessEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_owned_history WHERE queue=?',
                                             (route['queue'],)).fetchone()[0], 130)
        self.assertLessEqual(self.a.db.execute('SELECT count(*) FROM alexa_sonos_media_links WHERE queue=?',
                                             (route['queue'],)).fetchone()[0], 24)

    def test_an_unavailable_coordinator_does_not_block_another_rooms_control(self):
        self.activate()
        second = Renderer()
        second_coord = 'RINCON_AABBCCDDEEFF01400'
        self.rooms += ({'address': '192.168.1.51', 'name': 'Separate group', 'coordinator': second_coord},)
        self.observer.get = lambda address, action, deadline: (second if address.endswith('.51') else self.renderer).observed(address, action, deadline)
        dispatch = lambda address, action, values, deadline, **kw: (second if address.endswith('.51') else self.renderer).call(address, action, values, deadline, **kw)
        self.bridge.send = dispatch
        item = self.playback.command(self.tokens['access_token'], {'device_id': 'echo-two',
            'action': 'play', 'request_id': 'second-device', 'kind': 'song', 'query': 'Other song'})['play']
        second.uri = item['url']
        self.bridge.tick()
        route = next(row for row in self.bridge.load_routes() if row['coordinator'] == second_coord)
        entered, release = threading.Event(), threading.Event()
        def slow(address, action, values, deadline, **kw):
            if address.endswith('.51') and action == 'GetPositionInfo':
                entered.set(); release.wait(10)
                raise TimeoutError('unreachable')
            return dispatch(address, action, values, deadline, **kw)
        self.bridge.send = slow
        thread = threading.Thread(target=self.bridge.poll, args=(route,))
        thread.start()
        self.addCleanup(release.set)
        self.assertTrue(entered.wait(1))
        self.assertNotIn('control_unconfirmed', self.command('pause'))
        self.assertTrue(thread.is_alive(), 'Control waited for the unavailable coordinator to finish.')
        release.set(); thread.join(1)
