"""Native Sonos playback requires fresh receiver and account proof, not intent."""
import json
from concurrent.futures import Future
from types import SimpleNamespace
from urllib.parse import quote
from xml.etree import ElementTree as E
from unittest.mock import Mock, patch

from app.edgewatch import snapshot, PREFIX
from app.sonos_observer import NativeSonosObserver, DIDL, UPNP
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture

ONE = 'RINCON_11111111111101400'
TWO = 'RINCON_22222222222201400'


class SonosEdgewatchTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        credentials = self.connect()
        self.user = self.service.auth.identity(credentials['authToken'], self.household)
        self.rooms = [{'address': '192.168.1.20', 'name': 'Bedroom + 1', 'coordinator': ONE}]
        self.discovery = SimpleNamespace(snapshot=lambda: tuple(self.rooms))
        self.calls = []
        self.position = self.position_for(1)
        self.transport = {'CurrentTransportState': 'PLAYING', 'CurrentTransportStatus': 'OK'}
        self.observer = NativeSonosObserver(self.service, self.discovery, get=self.read,
            clock=lambda: self.clock, start=False)
        self.addCleanup(self.observer.close)
        self.service._edgewatch_observer = self.observer
        self.s.sonos = self.service
        self.s.alexa = SimpleNamespace(sonos=SimpleNamespace(discovery=self.discovery, snapshot=lambda: []))
        self.s.listening = SimpleNamespace(load=lambda uid: {})

    def position_for(self, tid, *, artwork_tid=None):
        uri = ('x-sonos-http:' + quote(self.service.object_id('track', tid), safe='')
               + '.mp3?sid=1872&flags=8224&sn=1')
        root = E.Element(DIDL + 'DIDL-Lite')
        item = E.SubElement(root, DIDL + 'item', {'id': 'current', 'parentID': 'queue'})
        E.SubElement(item, DIDL + 'res').text = uri
        E.SubElement(item, UPNP + 'albumArtURI').text = self.service.playback.media_url(
            self.user, artwork_tid or tid, 'artwork')
        E.SubElement(item, UPNP + 'class').text = 'object.item.audioItem.musicTrack'
        return {'TrackURI': uri, 'TrackMetaData': E.tostring(root, encoding='unicode'),
                'TrackDuration': '0:03:30', 'RelTime': '0:00:42'}

    def read(self, address, action, deadline):
        self.calls.append((address, action, deadline))
        return dict(self.position if action == 'GetPositionInfo' else self.transport)

    def refresh(self):
        self.observer.refresh()
        return self.observer.snapshot()

    def test_group_coordinator_is_visible_with_no_phone_heartbeat_or_audio_transfer(self):
        observed = self.refresh()
        self.assertEqual(len(observed), 1)
        before = self.a.db.total_changes
        with patch.object(self.observer, 'get', side_effect=AssertionError('HTTP snapshots cannot query receivers')):
            feed = snapshot(self.s, self.clock)
            self.assertEqual(feed['summary'], {'sessions': 1, 'playing': 1})
        self.assertEqual(self.a.db.total_changes, before)
        row = feed['sessions'][0]
        self.assertEqual((row['source'], row['client_type'], row['output']), ('sonos', 'sonos', 'Sonos'))
        self.assertEqual(row['device'], 'Bedroom + 1')
        self.assertEqual((row['title'], row['creator'], row['album']), ('First song', 'Artist One', 'First album'))
        self.assertEqual((row['position_seconds'], row['duration_seconds']), (42, 210))
        self.assertEqual(row['cover_url'], PREFIX + '/artwork/' + str(self.uid) + '/music/1')
        self.assertEqual(self.s.active_streams.snapshot()['items'], [])
        outward = json.dumps(feed)
        for private in ('grant=', self.user['family'], observed[0]['proof'], '/private', 'queue', 'upcoming'):
            self.assertNotIn(private, outward)
        internal = json.dumps(observed)
        self.assertNotIn('grant=', internal)
        self.assertNotIn('https://', internal)
        self.assertEqual([action for _, action, _ in self.calls],
                         ['GetPositionInfo', 'GetTransportInfo', 'GetPositionInfo'])

    def test_all_discovered_coordinators_and_rename_use_stable_identity(self):
        self.rooms.append({'address': '192.168.1.21', 'name': 'Kitchen', 'coordinator': TWO})
        self.refresh()
        rows = snapshot(self.s, self.clock)['sessions']
        self.assertEqual({r['device'] for r in rows}, {'Bedroom + 1', 'Kitchen'})
        self.assertEqual(len({r['session_id'] for r in rows}), 2)
        old = next(r for r in rows if r['device'] == 'Bedroom + 1')['session_id']
        self.rooms[0]['name'] = 'Office + 1'
        renamed = next(r for r in snapshot(self.s, self.clock)['sessions'] if r['device'] == 'Office + 1')
        self.assertEqual(renamed['session_id'], old)
        self.rooms[0]['address'] = '192.168.1.22'
        self.assertEqual([r['device'] for r in self.observer.snapshot()], ['Kitchen'])

    def test_resume_pause_and_expiry_do_not_infer_playing_from_a_queue(self):
        self.transport['CurrentTransportState'] = 'PAUSED_PLAYBACK'
        self.refresh()
        row = snapshot(self.s, self.clock)['sessions'][0]
        self.assertEqual(row['state'], 'paused')
        self.assertFalse(row['playing'])
        seen = row['last_seen_at']
        self.clock += 19
        self.assertEqual(self.observer.snapshot()[0]['seen'], seen)
        self.clock += 1
        self.assertEqual(self.observer.snapshot(), [])
        for state, status in [('STOPPED', 'OK'), ('TRANSITIONING', 'OK'), ('PLAYING', 'ERROR_OCCURRED')]:
            with self.subTest(state=state, status=status):
                self.transport.update(CurrentTransportState=state, CurrentTransportStatus=status)
                self.assertEqual(self.refresh(), [])

    def test_foreign_namespace_mismatched_art_and_replaced_source_are_excluded(self):
        cases = []
        foreign = self.position_for(1)
        foreign['TrackURI'] = foreign['TrackURI'].replace(quote(self.service.prefix, safe=''), 'foreign%3A', 1)
        cases.append(foreign)
        cases.append(self.position_for(1, artwork_tid=2))
        invalid = self.position_for(1)
        invalid['TrackURI'] += '&grant=not-a-grant'
        cases.append(invalid)
        invalid = self.position_for(1)
        invalid['TrackMetaData'] = invalid['TrackMetaData'].replace('https://music.example.com', 'https://foreign.example')
        cases.append(invalid)
        for position in cases:
            with self.subTest(position=cases.index(position)):
                self.position = position
                self.assertEqual(self.refresh(), [])
        self.position = self.position_for(1)
        calls = [self.position_for(1), self.transport, self.position_for(2)]
        self.observer.get = lambda *args: calls.pop(0)
        self.assertEqual(self.refresh(), [])

    def test_cached_proof_is_removed_immediately_on_revocation_or_account_freeze(self):
        self.refresh()
        self.assertTrue(self.observer.snapshot())
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        self.assertEqual(self.observer.snapshot(), [])
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        self.assertTrue(self.observer.snapshot())
        self.a.db.execute('DELETE FROM sonos_media_links')
        self.assertEqual(self.observer.snapshot(), [])

    def test_expired_buffered_link_still_requires_a_live_family(self):
        self.a.db.execute('UPDATE sonos_media_links SET expires=?', (self.clock - 1,))
        self.assertTrue(self.refresh())
        self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?', (self.clock, self.user['family']))
        self.assertEqual(self.observer.snapshot(), [])
        self.assertEqual(self.refresh(), [])

    def test_direct_native_audio_requires_its_own_grant_and_origin(self):
        self.position['TrackURI'] = self.service.playback.media_url(self.user, 1, 'audio')
        self.assertTrue(self.refresh())
        self.position['TrackURI'] = self.position['TrackURI'].replace('/audio/1.mp3', '/audio/2.mp3')
        self.assertEqual(self.refresh(), [])

    def test_discovery_expiry_and_network_failure_clear_native_playback(self):
        self.assertTrue(self.refresh())
        self.rooms.clear()
        self.assertEqual(self.observer.snapshot(), [])
        self.rooms.append({'address': '192.168.1.20', 'name': 'Bedroom', 'coordinator': ONE})
        self.observer.get = lambda *args: (_ for _ in ()).throw(TimeoutError())
        self.assertEqual(self.refresh(), [])

    def test_disabled_native_service_does_not_start_network_observers(self):
        self.s.sonos = None
        with patch('app.sonos_observer.SonosDiscovery') as discovery:
            self.assertEqual(snapshot(self.s, self.clock)['sessions'], [])
        discovery.assert_not_called()

    def test_native_sonos_without_alexa_lazily_reuses_bounded_background_discovery(self):
        self.s.sonos = self.service
        self.s.alexa = None
        del self.service._edgewatch_observer
        current = SimpleNamespace(snapshot=Mock(return_value=[]))
        with patch('app.sonos_observer.SonosDiscovery', return_value=self.discovery) as discovery, \
                patch('app.sonos_observer.NativeSonosObserver', return_value=current) as factory:
            self.assertEqual(snapshot(self.s, self.clock)['sessions'], [])
            self.assertEqual(snapshot(self.s, self.clock)['sessions'], [])
        discovery.assert_called_once_with()
        factory.assert_called_once_with(self.service, self.discovery, owns_discovery=True)

    def test_a_blocked_previous_batch_cannot_accumulate_polling_jobs(self):
        self.refresh()
        pending = Future()
        self.observer.inflight = [pending]
        calls = len(self.calls)
        for _ in range(4):
            self.observer.refresh()
        self.assertEqual(len(self.calls), calls)
        self.assertEqual(self.observer.inflight, [pending])
        pending.set_result(None)
        self.observer.refresh()
        self.assertEqual(len(self.calls), calls + 3)
