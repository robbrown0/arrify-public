"""Alexa origin requires the fresh scoped native programme, not its journal alone."""
from dataclasses import asdict
import json
from types import SimpleNamespace
from unittest.mock import patch

from app.edgewatch import snapshot
from app.sonos_observer import NativeSonosObserver
from app.alexa_sonos_native_program import NativeProgramBinding, target
from test_sonos_radio import SonosRadioFixture
import test_sonos_edgewatch as native


class SonosOriginTests(SonosRadioFixture):
    position_for = native.SonosEdgewatchTests.position_for
    read = native.SonosEdgewatchTests.read

    def setUp(self):
        super().setUp()
        self.linked()
        legacy = self.auth.identity(self.tokens['access_token'])
        self.rooms = [{'address': '192.168.1.20', 'name': 'Office', 'coordinator': native.ONE}]
        self.discovery = SimpleNamespace(snapshot=lambda: tuple(self.rooms))
        self.s.alexa = SimpleNamespace(playback=self.playback,
            sonos=SimpleNamespace(discovery=self.discovery, snapshot=lambda: []))
        self.s.sonos = self.service
        self.s.listening = SimpleNamespace(load=lambda uid: {})
        self.calls = []
        self.transport = {'CurrentTransportState': 'PLAYING', 'CurrentTransportStatus': 'OK'}
        self.observer = NativeSonosObserver(self.service, self.discovery, get=self.read,
            get_media=self.read_media, clock=lambda: self.clock, start=False)
        self.addCleanup(self.observer.close)
        self.service._edgewatch_observer = self.observer
        self.base, self.seed = 'Sonos_origin-household', 'deadbeef'
        seeded = self.a.digest(self.base + '_' + self.seed)
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?', (seeded, self.user['family']))
        proof = self.observer.current(self.position_for(1))[2]
        binding = NativeProgramBinding(self.uid, self.user['family'], self.a.digest(self.base), seeded,
            proof, 1, 'artwork', 1872, 14, (('sid', '1872'), ('flags', '0'), ('sn', '14')),
            'SA_RINCON479239_X_#Svc479239-deadbeef-Token', '100c206c', '0', 'true', self.clock)
        self.ident = 'a' * 32
        self.scoped = self.service.object_id('alexa-program', self.ident)
        program = self.service.radio.program(self.user, self.service.radio.channels(self.user)[0])
        self.evidence = {'binding': asdict(binding), 'track': 1}
        self.a.db.execute('INSERT INTO sonos_program_handoffs VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
            (self.ident, legacy['family'], 'original-alexa-device', 'original-request', self.uid,
             self.user['family'], seeded, self.container, native.ONE, self.clock,
             self.clock + 86400, self.clock + 30, 'confirmed', json.dumps(self.evidence)))
        scoped = self.service.program_handoffs.program(self.user, self.scoped)
        self.media = target(self.observer, binding, scoped, self.base, user_id=self.uid,
                            instance_id=self.scoped, canonical_base_id=self.container, clock=lambda: self.clock)
        self.ordinary = target(self.observer, binding, program, self.base, user_id=self.uid, clock=lambda: self.clock)
        self.evidence['target'] = self.media
        self.a.db.execute('UPDATE sonos_program_handoffs SET evidence=? WHERE id=?',
                          (json.dumps(self.evidence), self.ident))
        self.legacy_family = legacy['family']
        self.position = self.position_for(2)  # Origin survives progression beyond the handoff's first track.

    def read_media(self, address, deadline):
        self.calls.append((address, 'GetMediaInfo', deadline))
        return dict(self.media)

    def feed(self):
        self.observer.refresh()
        return snapshot(self.s, self.clock)

    def test_scoped_office_keeps_alexa_origin_while_native_bedroom_stays_sonos(self):
        self.rooms.append({'address': '192.168.1.21', 'name': 'Bedroom', 'coordinator': native.TWO})
        before = self.a.db.total_changes
        feed = self.feed()
        self.assertEqual(self.a.db.total_changes, before)
        rows = {row['device']: row for row in feed['sessions']}
        self.assertEqual(set(rows), {'Office', 'Bedroom'})
        self.assertEqual((rows['Office']['source'], rows['Office']['client_type'], rows['Office']['output']),
                         ('sonos', 'alexa', 'Sonos'))
        self.assertEqual(rows['Bedroom']['client_type'], 'sonos')
        self.assertTrue(rows['Office']['playing'])
        self.assertEqual(rows['Office']['title'], 'Second song')
        self.assertEqual([action for ip, action, _ in self.calls if ip == '192.168.1.21'],
                         ['GetPositionInfo', 'GetTransportInfo', 'GetPositionInfo'])
        outward = json.dumps(feed)
        for value in (self.ident, self.scoped, self.legacy_family, 'original-alexa-device', 'original-request',
                      'SA_RINCON', 'grant='):
            self.assertNotIn(value, outward)

    def test_no_candidate_user_family_coordinator_phase_or_expiry_adds_no_probes(self):
        changes = {'uid': self.other, 'native_family': self.legacy_family,
                   'coordinator': native.TWO, 'phase': 'armed', 'expires': self.clock}
        for column, value in changes.items():
            original = self.a.db.execute('SELECT ' + column + ' FROM sonos_program_handoffs').fetchone()[0]
            self.a.db.execute('UPDATE sonos_program_handoffs SET ' + column + '=?', (value,))
            self.calls.clear()
            row = self.feed()['sessions'][0]
            self.assertEqual(row['client_type'], 'sonos')
            self.assertNotIn('GetMediaInfo', [action for _, action, _ in self.calls])
            self.a.db.execute('UPDATE sonos_program_handoffs SET ' + column + '=?', (original,))

    def test_normal_selection_of_same_channel_and_track_cannot_inherit_alexa(self):
        self.media = dict(self.ordinary)
        row = self.feed()['sessions'][0]
        self.assertEqual(row['client_type'], 'sonos')
        self.assertTrue(row['playing'])

    def test_source_switch_between_media_reads_cannot_inherit_origin_for_same_track(self):
        responses = [dict(self.media), dict(self.ordinary)]
        self.observer.get_media = lambda *args: responses.pop(0)
        row = self.feed()['sessions'][0]
        self.assertEqual(row['client_type'], 'sonos')
        self.assertTrue(row['playing'])
        self.assertEqual(responses, [])

    def test_descriptor_account_serial_seed_or_uid_mismatch_falls_back_to_sonos(self):
        original = dict(self.media)
        variants = [dict(original, CurrentURI=original['CurrentURI'].replace('sn=14', 'sn=15')),
                    dict(original, CurrentURIMetaData=original['CurrentURIMetaData'].replace('deadbeef', 'cafebabe'))]
        for media in variants:
            self.media = media
            self.assertEqual(self.feed()['sessions'][0]['client_type'], 'sonos')
        self.media = original
        self.a.db.execute('UPDATE sonos_families SET household=? WHERE family=?',
                          (self.a.digest('another-seeded-household'), self.user['family']))
        self.assertEqual(self.feed()['sessions'][0]['client_type'], 'sonos')

    def test_cached_snapshot_rechecks_origin_auth_without_probes_or_writes(self):
        first = self.feed()['sessions'][0]
        self.assertEqual(first['client_type'], 'alexa')
        self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?', (self.clock, self.legacy_family))
        before = self.a.db.total_changes
        with patch.object(self.observer, 'get', side_effect=AssertionError('No receiver reads in HTTP snapshot')), \
                patch.object(self.observer, 'get_media', side_effect=AssertionError('No media reads in HTTP snapshot')):
            second = snapshot(self.s, self.clock)['sessions'][0]
        self.assertEqual(self.a.db.total_changes, before)
        self.assertEqual(second['client_type'], 'sonos')
        self.assertEqual(second['session_id'], first['session_id'])
        self.assertEqual(second['last_seen_at'], first['last_seen_at'])
        self.clock += 20
        self.assertEqual(self.observer.snapshot(), [])

    def test_origin_timeout_preserves_actual_native_playback(self):
        self.observer.get_media = lambda *args: (_ for _ in ()).throw(TimeoutError())
        row = self.feed()['sessions'][0]
        self.assertEqual(row['client_type'], 'sonos')
        self.assertTrue(row['playing'])

    def test_disabling_alexa_keeps_native_session_and_clears_cached_origin(self):
        self.assertEqual(self.feed()['sessions'][0]['client_type'], 'alexa')
        self.s.alexa = None
        self.assertEqual(snapshot(self.s, self.clock)['sessions'][0]['client_type'], 'sonos')
        self.calls.clear()
        self.observer.refresh()
        self.assertEqual(snapshot(self.s, self.clock)['sessions'][0]['client_type'], 'sonos')
        self.assertNotIn('GetMediaInfo', [action for _, action, _ in self.calls])

    def test_optional_probes_cannot_extend_the_original_receiver_deadline(self):
        elapsed = [0.0]
        self.observer.monotonic = lambda: elapsed[0]
        def read(ip, action, deadline):
            elapsed[0] += .4
            return self.read(ip, action, deadline)
        def media(ip, deadline):
            elapsed[0] += .4
            return self.read_media(ip, deadline)
        self.observer.get, self.observer.get_media = read, media
        row = self.observer.observe(self.rooms[0], 3)
        self.assertNotIn('origin', row)
        self.assertEqual(len(self.calls), 4)
        self.assertTrue(all(deadline == 1.5 for _, _, deadline in self.calls))
