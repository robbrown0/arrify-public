"""Native queue artwork may be a local proxy without carrying an access grant."""
import json
from types import SimpleNamespace
from urllib.parse import urlencode
from unittest.mock import Mock, patch
from xml.etree import ElementTree as E

from app.edgewatch import snapshot
from app.sonos_observer import NativeSonosObserver, UPNP, account_household
from app.alexa_sonos_native_program import NativeProgramBinding
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture
import test_sonos_edgewatch as native


class WrappedSonosArtworkTests(SonosFixture):
    position_for = native.SonosEdgewatchTests.position_for
    read = native.SonosEdgewatchTests.read
    refresh = native.SonosEdgewatchTests.refresh

    def setUp(self):
        super().setUp()
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        credentials = self.connect()
        self.user = self.service.auth.identity(credentials['authToken'], self.household)
        self.rooms = [{'address': '192.168.1.20', 'name': 'Living Room', 'coordinator': native.ONE}]
        self.discovery = SimpleNamespace(snapshot=lambda: tuple(self.rooms))
        self.calls = []
        self.transport = {'CurrentTransportState': 'PLAYING', 'CurrentTransportStatus': 'OK'}
        self.base = 'Sonos_verified-household'
        self.properties = Mock(return_value=self.base)
        self.observer = self.make_observer()
        self.service._edgewatch_observer = self.observer
        self.s.sonos = self.service
        self.s.alexa = SimpleNamespace(sonos=SimpleNamespace(discovery=self.discovery, snapshot=lambda: []))
        self.s.listening = SimpleNamespace(load=lambda uid: {})
        self.seeded = self.a.digest(self.base + '_deadbeef')
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?', (self.seeded, self.user['family']))
        self.receipt(self.user)
        self.position = self.wrapped(1)

    def make_observer(self):
        observer = NativeSonosObserver(self.service, self.discovery, get=self.read,
            get_account_household=self.properties, clock=lambda: self.clock, start=False)
        self.addCleanup(observer.close)
        return observer

    def receipt(self, user):
        grant = self.service.playback.media_url(user, 1, 'artwork')
        proof = self.observer.link(grant, 1, 'artwork')[1]
        binding = NativeProgramBinding(user['id'], user['family'], self.a.digest(self.base), self.seeded,
            proof, 1, 'artwork', 1872, 1, (('sid', '1872'), ('flags', '8224'), ('sn', '1')),
            'SA_RINCON479239_X_#Svc479239-deadbeef-Token', '100c206c', '0', 'true', self.clock)
        self.service.program_handoffs.remember_account(self.observer, binding, self.base)
        return binding

    def wrapped(self, track):
        position = self.position_for(track)
        return self.art(position, '/getaa?' + urlencode({'s': '1', 'u': position['TrackURI']}))

    def art(self, position, value):
        position = dict(position)
        root = E.fromstring(position['TrackMetaData'])
        root[0].find(UPNP + 'albumArtURI').text = value
        position['TrackMetaData'] = E.tostring(root, encoding='unicode')
        return position

    def test_live_queue_proxy_is_attributed_without_media_fetch_or_database_write(self):
        before = self.a.db.total_changes
        self.assertEqual(len(self.refresh()), 1)
        feed = snapshot(self.s, self.clock)
        self.assertEqual(self.a.db.total_changes, before)
        row = feed['sessions'][0]
        self.assertEqual((row['device'], row['title'], row['state'], row['client_type']),
                         ('Living Room', 'First song', 'playing', 'sonos'))
        self.assertEqual((row['position_seconds'], row['duration_seconds']), (42, 210))
        self.assertEqual([action for _, action, _ in self.calls],
                         ['GetPositionInfo', 'GetTransportInfo', 'GetPositionInfo'])
        self.assertEqual(self.properties.call_args.args[:3],
                         ('192.168.1.20', 1872, 'https://music.example.com'))
        for secret in ('grant=', '/getaa', self.user['family'], 'account_proof'):
            self.assertNotIn(secret, json.dumps(feed))
        # The display-only proof must never seed a new account/handoff binding.
        with self.assertRaises(ValueError):
            self.observer.current(self.position)

    def test_progression_pause_and_independent_rooms_remain_live(self):
        self.assertTrue(self.refresh())
        self.position = self.wrapped(2)
        self.position['RelTime'] = '0:00:07'
        self.rooms.append({'address': '192.168.1.21', 'name': 'Kitchen', 'coordinator': native.TWO})
        self.assertEqual(len(self.refresh()), 2)
        rows = snapshot(self.s, self.clock)['sessions']
        self.assertEqual({r['title'] for r in rows}, {'Second song'})
        self.assertEqual(len({r['session_id'] for r in rows}), 2)
        self.transport['CurrentTransportState'] = 'PAUSED_PLAYBACK'
        self.refresh()
        self.assertEqual({r['state'] for r in snapshot(self.s, self.clock)['sessions']}, {'paused'})
        self.clock += 20
        self.assertEqual(self.observer.snapshot(), [])

    def test_external_nested_duplicate_and_mismatched_wrappers_are_rejected(self):
        original = self.position
        exact = '/getaa?' + urlencode({'s': '1', 'u': original['TrackURI']})
        cases = ['http://192.168.1.20:1400' + exact, 'https://foreign.example' + exact,
                 exact + '&s=1', exact + '&u=other', exact + '&x=1', exact + '#fragment',
                 '/getaa?' + urlencode({'s': '2', 'u': original['TrackURI']}),
                 '/getaa?' + urlencode({'s': '1', 'u': exact}),
                 '/getaa?' + urlencode({'s': '1', 'u': self.position_for(2)['TrackURI']})]
        for value in cases:
            with self.subTest(value=cases.index(value)):
                self.position = self.art(original, value)
                self.assertEqual(self.refresh(), [])
        self.properties.assert_not_called()

    def test_no_receipt_wrong_household_serial_service_or_track_grant_are_excluded(self):
        self.properties.return_value = 'Sonos_other-household'
        self.assertEqual(self.refresh(), [])
        self.properties.return_value = self.base
        original = self.position
        for before, after in [('sn=1', 'sn=2'), ('sid=1872', 'sid=1873')]:
            self.position = self.wrapped(1)
            raw = self.position['TrackURI'].replace(before, after)
            self.position['TrackMetaData'] = self.position['TrackMetaData'].replace(before, after)
            self.position['TrackURI'] = raw
            self.position = self.art(self.position, '/getaa?' + urlencode({'s': '1', 'u': raw}))
            self.assertEqual(self.refresh(), [])
        self.position = original
        self.a.db.execute('DELETE FROM sonos_media_links WHERE track=1')
        self.assertEqual(self.refresh(), [])
        self.position = self.wrapped(1)
        self.a.db.execute('DELETE FROM sonos_program_accounts')
        self.assertEqual(self.refresh(), [])

    def test_revocation_freeze_receipt_change_and_grant_removal_clear_cached_proof(self):
        self.assertTrue(self.refresh())
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        self.assertEqual(self.observer.snapshot(), [])
        self.assertEqual(self.refresh(), [])
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        self.assertTrue(self.refresh())
        self.a.db.execute('DELETE FROM sonos_program_accounts')
        self.assertEqual(self.observer.snapshot(), [])
        self.receipt(self.user)
        self.assertTrue(self.refresh())
        self.a.db.execute('DELETE FROM sonos_media_links')
        self.assertEqual(self.observer.snapshot(), [])
        self.position = self.wrapped(1)
        self.assertTrue(self.refresh())
        self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?', (self.clock, self.user['family']))
        self.assertEqual(self.observer.snapshot(), [])
        self.assertEqual(self.refresh(), [])

    def test_ambiguous_valid_account_receipts_are_not_guessed(self):
        self.link = self.sonos.begin(self.household)
        credentials = self.connect()
        other = self.service.auth.identity(credentials['authToken'], self.household)
        self.assertNotEqual(other['family'], self.user['family'])
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?', (self.seeded, other['family']))
        self.receipt(other)
        self.assertEqual(self.refresh(), [])

    def test_restart_reads_existing_receipt_without_starting_playback(self):
        observer = self.make_observer()
        self.assertEqual(observer.snapshot(), [])
        observer.refresh()
        self.assertEqual(len(observer.snapshot()), 1)
        self.assertTrue(all(action.startswith('Get') for _, action, _ in self.calls))

    def test_source_change_between_reads_and_deadline_expiry_are_excluded(self):
        replacement = self.wrapped(2)
        answers = [self.position, self.transport, replacement]
        self.observer.get = lambda *args: answers.pop(0)
        self.assertEqual(self.refresh(), [])
        self.observer.get = self.read
        now = [10.0]
        self.observer.monotonic = lambda: now[0]
        def delayed(*args):
            now[0] += 2
            return self.base
        self.properties.side_effect = delayed
        self.assertEqual(self.refresh(), [])

    def test_receiver_service_reconfiguration_cannot_inherit_saved_account(self):
        with patch('app.alexa_sonos_native_handoff.household', return_value=self.base), \
             patch('app.alexa_sonos_native_handoff.registered_service', return_value=False):
            with self.assertRaises(ValueError):
                account_household('192.168.1.20', 1872, 'https://music.example.com', 100)

    def test_changed_household_or_account_receipt_removes_cached_attribution(self):
        self.assertTrue(self.refresh())
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?', ('foreign', self.user['family']))
        self.assertEqual(self.observer.snapshot(), [])
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?', (self.seeded, self.user['family']))
        self.assertTrue(self.refresh())
        self.a.db.execute('UPDATE sonos_program_accounts SET household=?', ('foreign',))
        self.assertEqual(self.observer.snapshot(), [])

    def test_foreign_namespace_and_stale_discovery_cannot_inherit_receipt(self):
        self.assertTrue(self.refresh())
        self.rooms[0]['address'] = '192.168.1.99'
        self.assertEqual(self.observer.snapshot(), [])
        from urllib.parse import quote
        foreign = dict(self.position)
        foreign['TrackURI'] = foreign['TrackURI'].replace(quote(self.service.prefix, safe=''), 'foreign%3A')
        self.position = foreign
        self.assertEqual(self.refresh(), [])
