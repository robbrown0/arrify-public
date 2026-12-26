"""One-use native handoff, unknown outcomes, and account-scoped resolution."""
from contextlib import contextmanager
import hashlib
import http.client
import json
from pathlib import Path
import sqlite3
import threading
import tempfile
import time
from types import SimpleNamespace
import unittest

import test_alexa_sonos_native_program as fixture
from app.alexa_sonos_native_handoff import NativeProgramController
from app.sonos_program_handoffs import SonosProgramHandoffs, PROGRAM_SECONDS
from app.sonos_program_handoffs import scoped_program_label
from app.sonos_media import SonosMedia
from app.alexa_sonos_native_program import target
from app.alexa_sonos_owned import OwnedSonosQueues


class ProgramHandoffTests(unittest.TestCase):
    reference = fixture.NativeProgramTests.reference
    bind = fixture.NativeProgramTests.bind

    def setUp(self):
        fixture.NativeProgramTests.setUp(self)
        self.legacy_valid, self.visible = True, True
        @contextmanager
        def transaction():
            with self.service.a.lock:
                outer = self.db.in_transaction
                if not outer:
                    self.db.execute('BEGIN IMMEDIATE')
                try:
                    yield
                    if not outer:
                        self.db.commit()
                except Exception:
                    if not outer:
                        self.db.rollback()
                    raise
        self.service.a.transaction = transaction
        self.db.execute('CREATE TABLE alexa_playback(family TEXT,device TEXT,state TEXT)')
        self.token, self.device, self.family = 'legacy-item-fixture', 'd' * 64, 'legacy-family'
        self.request = hashlib.sha256(b'original-alexa-play').hexdigest()
        self.slug = 'fixture-channel'
        channel_key = lambda value: hashlib.sha256(value.encode()).hexdigest()[:32]
        self.program['id'] = self.service.object_id('channel', channel_key(self.slug))
        self.media = self.reference()
        self.state = {'current': {'token': self.token, 'id': 21}, 'queued': {'token': 'next-fixture', 'id': 22},
            'playing': True, 'index': 0, 'ids': [21, 22], 'selection_kind': 'channel', 'channel': self.slug,
            'last_control': {'action': 'play', 'at': self.now}, 'control_count': 1,
            'events': [{'type': 'started', 'at': self.now, 'item': self.service.a.digest(self.token)[:12]}],
            'requests': {self.request: {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}}}}
        self.save_state()
        self.claims = {'u': 7, 'f': self.family, 'd': self.device, 't': 21, 'item': self.token}
        legacy = SimpleNamespace(a=self.service.a,
            auth=SimpleNamespace(family_valid=lambda uid, family: self.legacy_valid and uid == 7 and family == self.family),
            item_valid=lambda claims: claims == self.claims)
        self.legacy = legacy
        self.service.s = SimpleNamespace(alexa=SimpleNamespace(playback=legacy))
        legacy.s = SimpleNamespace(sonos=self.service)
        def definition(user, container):
            kind, ident = self.service.unpack(container)
            if kind != 'channel' or ident != channel_key(self.slug) or not self.visible:
                raise LookupError('Channel unavailable')
            return {'slug': self.slug, 'name': self.program['title']}
        self.service.radio = SimpleNamespace(channel_key=channel_key, definition=definition,
            program=lambda user, definition: dict(self.program))
        self.durations, self.warm_calls = {21: 300}, []
        self.service.playback = SimpleNamespace(cached_durations=lambda tids: {
            tid: self.durations[tid] for tid in tids if tid in self.durations},
            warm_durations=lambda tids, **kwargs: self.warm_calls.append((list(tids), kwargs)) or {})
        self.store = SonosProgramHandoffs(self.service, clock=lambda: self.now)
        self.service.program_handoffs = self.store
        self.binding = self.bind()
        self.store.remember_account(self.observer, self.binding, self.base)
        self.coordinator = 'RINCON_00112233445501400'
        self.player = {'coordinator': self.coordinator, 'address': '192.168.1.9', 'name': 'Fixture'}
        uri = 'https://arrify.example/api/v1/alexa/audio/21.mp3?grant=fixture'
        self.before = {'uri': uri, 'source': uri, 'position': 2, 'duration': 300, 'track': 1, 'state': 'PLAYING'}
        self.current_media = {'CurrentURI': uri, 'CurrentURIMetaData': ''}
        self.actions, self.phases_before_write = [], []
        self.uri_outcome, self.play_outcome = 'ack', 'ack'
        self.playing = False
        self.nonplaying_state = 'STOPPED'
        self.position = {'TrackURI': 'fixture-native-track-21', 'Track': '1', 'RelTime': '0:00:10'}
        self.control_phases = []
        self.before_read = lambda: dict(self.before)
        def rpc(route, action, values):
            if action == 'GetMediaInfo':
                return dict(self.current_media)
            if action == 'GetPositionInfo':
                return dict(self.position)
            if action == 'GetTransportInfo':
                return {'CurrentTransportState': 'PLAYING' if self.playing else self.nonplaying_state, 'CurrentTransportStatus': 'OK'}
            self.actions.append(action)
            row = self.db.execute('SELECT phase FROM sonos_program_handoffs').fetchone()
            self.phases_before_write.append(row['phase'])
            control = self.db.execute('SELECT phase FROM sonos_program_controls ORDER BY rowid DESC LIMIT 1').fetchone()
            if control:
                self.control_phases.append(control['phase'])
            if action == 'SetAVTransportURI':
                if self.uri_outcome != 'unknown-unchanged':
                    self.current_media = dict(values)
                if self.uri_outcome.startswith('unknown'):
                    raise OSError('fixture')
            elif action == 'Play':
                self.playing = self.play_outcome != 'unknown-unchanged'
                if self.play_outcome.startswith('unknown'):
                    raise OSError('fixture')
            elif action in ('Pause', 'Stop'):
                self.playing = False
                self.nonplaying_state = 'PAUSED_PLAYBACK' if action == 'Pause' else 'STOPPED'
            elif action in ('Next', 'Previous'):
                value = int(self.position['Track']) + (1 if action == 'Next' else -1)
                self.position.update(Track=str(value), TrackURI='fixture-native-track-' + str(value), RelTime='0:00:00')
            elif action == 'Seek':
                self.position['RelTime'] = '0:00:00'
            else:
                raise AssertionError('Unexpected queue or transport mutation')
            return {}
        self.owner = SimpleNamespace(p=legacy, a=self.service.a, clock=lambda: self.now,
            monotonic=lambda: 100, local=SimpleNamespace(deadline=200), rpc=rpc,
            read=lambda route: self.before_read(), players=lambda: {self.coordinator: dict(self.player)},
            route_lock=lambda coordinator: threading.RLock())
        self.controller = NativeProgramController(self.owner, get_household=lambda ip, deadline: self.base,
                                                  get_registration=lambda *args: True)
        self.controller.observer = lambda: self.observer
        self.controller.binding_for = lambda uid, base: (self.binding, self.base)
        self.observed = {'claims': self.claims, 'uri_digest': self.service.a.digest(uri), 'state': 'playing'}

    def command(self, action, request=None):
        return self.controller.control({'id': 7, 'family': self.family}, self.device,
            {'action': action, 'request_id': request or ('fixture-' + action)})

    def execute(self, data):
        self.owner.native_programs = self.controller
        self.owner.load_routes = lambda: []
        self.owner.transport_record = lambda *args: None
        return OwnedSonosQueues.execute_locked(self.owner, 'verified-fixture-bearer', data,
                                               {'id': 7, 'family': self.family}, self.device)

    def save_state(self):
        self.db.execute('DELETE FROM alexa_playback')
        self.db.execute('INSERT INTO alexa_playback VALUES(?,?,?)', (self.family, self.device, json.dumps(self.state)))

    def record(self):
        row = self.db.execute('SELECT id FROM sonos_program_handoffs').fetchone()
        return self.store.read(row['id']) if row else None

    def test_seturi_and_play_permissions_are_consumed_before_send_once(self):
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        self.assertEqual(self.phases_before_write, ['uri_sent', 'play_sent'])
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        resolved = self.store.resolve(self.user, self.store.container(self.record()))
        self.assertEqual(resolved['firstTrack'], 21)
        self.assertEqual(resolved['initialPositionMillis'], 2000)

    def defer_registration(self):
        def interrupted(*args):
            raise http.client.IncompleteRead(b'', 1)
        self.controller.get_registration = interrupted
        with self.assertRaises(http.client.IncompleteRead):
            self.controller.admit(self.player, self.observed)
        self.assertEqual(self.record()['phase'], 'armed')
        self.assertEqual(self.actions, [])
        self.controller.get_registration = lambda *args: True

    def test_interrupted_prewrite_read_recovers_only_on_fresh_admission(self):
        self.defer_registration()
        self.controller.settle()
        self.assertEqual(self.actions, [])
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.controller.admit(self.player, self.observed)
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        self.assertEqual(self.controller.pending_admissions, {})

    def test_interrupted_prewrite_read_does_not_resume_after_restart(self):
        self.defer_registration()
        restarted = NativeProgramController(self.owner, get_household=lambda *args: self.base,
                                            get_registration=lambda *args: True)
        restarted.observer = lambda: self.observer
        restarted.settle()
        restarted.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'armed')

    def test_interrupted_prewrite_read_preserves_original_intent_deadline(self):
        self.defer_registration()
        self.now += 31
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.controller.settle()
        self.assertEqual(self.actions, [])

    def test_interrupted_prewrite_read_rechecks_source_and_revocation(self):
        self.defer_registration()
        self.before['source'] = 'another-source'
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.record()['phase'], 'failed')
        self.assertEqual(self.actions, [])

    def test_interrupted_prewrite_read_does_not_bypass_revocation(self):
        self.defer_registration()
        self.legacy_valid = False
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.controller.settle()
        self.assertEqual(self.actions, [])

    def test_lost_uri_ack_exact_target_can_advance_without_retransmission(self):
        self.uri_outcome = 'unknown-applied'
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_lost_uri_ack_unchanged_source_never_replays_or_plays(self):
        self.uri_outcome = 'unknown-unchanged'
        self.controller.admit(self.player, self.observed)
        self.controller.settle()
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, ['SetAVTransportURI'])
        self.assertEqual(self.record()['phase'], 'uri_sent')

    def test_lost_play_ack_is_observed_without_another_play(self):
        self.play_outcome = 'unknown-unchanged'
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.record()['phase'], 'play_sent')
        self.controller.settle()
        self.playing = True
        self.controller.settle()
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_expired_original_intent_cannot_send_late_play(self):
        self.uri_outcome = 'unknown-unchanged'
        self.controller.admit(self.player, self.observed)
        evidence = json.loads(self.record()['evidence'])
        self.current_media = evidence['target']
        self.now += 31
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI'])

    def test_source_change_between_admission_and_write_is_fenced(self):
        calls = []
        def read():
            calls.append(True)
            return dict(self.before, source='x-rincon-queue:' + self.coordinator + '#900') if len(calls) > 1 else dict(self.before)
        self.before_read = read
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'failed')

    def test_unknown_cloud_wrapper_is_not_normalized_into_authority(self):
        self.before['source'] = 'x-rincon-queue:' + self.coordinator + '#900'
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.assertIsNone(self.record())
        self.assertEqual(self.actions, [])

    def test_no_started_old_play_resume_or_finished_play_is_admitted(self):
        changes = ({'events': []}, {'last_control': {'action': 'play', 'at': 0}},
                   {'last_control': {'action': 'resume', 'at': 100}}, {'playing': False})
        for change in changes:
            old = dict(self.state)
            self.state.update(change)
            self.save_state()
            self.assertFalse(self.controller.admit(self.player, self.observed))
            self.state = old
        self.assertEqual(self.actions, [])

    def test_current_family_household_visibility_and_fixed_expiry_apply_after_confirmation(self):
        self.controller.admit(self.player, self.observed)
        container = self.store.container(self.record())
        for user in ({'id': 8, 'family': self.user['family']}, {'id': 7, 'family': 'another-family'}):
            with self.assertRaises(PermissionError):
                self.store.resolve(user, container)
        self.valid = False
        with self.assertRaises(PermissionError):
            self.store.resolve(self.user, container)
        self.valid = True
        self.legacy_valid = False
        with self.assertRaises(PermissionError):
            self.store.resolve(self.user, container)
        self.legacy_valid = True
        self.visible = False
        with self.assertRaises(LookupError):
            self.store.resolve(self.user, container)
        self.visible = True
        self.now += PROGRAM_SECONDS
        with self.assertRaises(PermissionError):
            self.store.resolve(self.user, container)

    def test_seeded_household_mutation_blocks_existing_program(self):
        self.controller.admit(self.player, self.observed)
        self.db.execute('UPDATE sonos_families SET household=?', ('foreign-digest',))
        with self.assertRaises(PermissionError):
            self.store.resolve(self.user, self.store.container(self.record()))

    def test_owned_adopt_prefers_qualified_native_handoff_before_private_slot_path(self):
        self.owner.legacy_state = lambda claims: dict(self.state)
        self.owner.native_programs = self.controller
        self.owner.load_routes = lambda: self.fail('A qualified native program reached private slots')
        OwnedSonosQueues.adopt(self.owner, self.player, self.observed)
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_scoped_pause_resume_next_previous_and_startover_are_consumed_once(self):
        self.controller.admit(self.player, self.observed)
        for action, rpc in (('pause', 'Pause'), ('resume', 'Play'), ('next', 'Next'),
                            ('previous', 'Previous'), ('start_over', 'Seek'), ('stop', 'Stop')):
            with self.subTest(action=action):
                if action == 'start_over':
                    self.position['RelTime'] = '0:00:10'
                before = len(self.actions)
                self.assertEqual(self.command(action), {'message': 'Okay.'})
                self.assertEqual(self.actions[-1], rpc)
                self.assertEqual(len(self.actions), before + 1)
                self.assertEqual(self.control_phases[-1], 'sent')
                self.assertEqual(self.command(action), {'message': 'Okay.'})
                self.assertEqual(len(self.actions), before + 1)

    def test_foreign_source_native_control_is_rejected_without_legacy_fallback(self):
        self.controller.admit(self.player, self.observed)
        self.current_media['CurrentURI'] = 'x-rincon-queue:' + self.coordinator + '#999'
        before = list(self.actions)
        self.assertTrue(self.command('resume')['control_unconfirmed'])
        self.assertEqual(self.actions, before)

    def test_a_genuinely_new_nonhandoff_item_preserves_original_control_path(self):
        self.controller.admit(self.player, self.observed)
        self.state['current'] = {'token': 'a-new-nonhandoff-track', 'id': 25}
        self.state['selection_kind'] = 'song'
        self.save_state()
        self.assertIsNone(self.command('pause'))

    def test_lost_native_control_ack_never_resends(self):
        self.controller.admit(self.player, self.observed)
        self.playing, self.play_outcome = False, 'unknown-unchanged'
        self.assertTrue(self.command('resume')['control_pending'])
        before = list(self.actions)
        self.command('resume')
        self.controller.settle()
        self.assertEqual(self.actions, before)
        self.playing = True
        self.assertEqual(self.command('resume'), {'message': 'Okay.'})
        self.assertEqual(self.actions, before)

    def test_enabled_native_channel_never_falls_back_to_private_slots_without_binding(self):
        self.controller.binding_for = lambda uid, base: None
        self.owner.legacy_state = lambda claims: dict(self.state)
        self.owner.native_programs = self.controller
        self.owner.load_routes = lambda: self.fail('Missing native reference reached private slots')
        OwnedSonosQueues.adopt(self.owner, self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertIsNone(self.record())

    def test_observed_account_receipt_survives_restart_idle_and_media_row_pruning(self):
        self.db.execute('DELETE FROM sonos_media_links')
        self.now += 100
        self.state['last_control']['at'] = self.now
        self.state['events'][0]['at'] = self.now
        self.save_state()
        restarted = NativeProgramController(self.owner, get_household=lambda ip, deadline: self.base,
                                            get_registration=lambda *args: True)
        restarted.observer = lambda: self.observer
        restarted.remember = lambda *args, **kwargs: self.fail('Idle account reference required another room playing')
        self.assertTrue(restarted.admit(self.player, self.observed))
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])
        receipt = json.loads(self.db.execute('SELECT binding FROM sonos_program_accounts').fetchone()['binding'])
        self.assertEqual(receipt['seen'], 100)

    def test_cached_reference_does_not_relax_revocation_household_or_registration(self):
        self.valid = False
        self.assertIsNone(self.store.account_reference(self.observer, 7, self.base))
        self.valid = True
        self.assertIsNone(self.store.account_reference(self.observer, 7, 'Sonos_foreign'))
        self.controller.get_registration = lambda *args: False
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'failed')

    def test_target_source_is_rechecked_after_registered_service_lookup(self):
        def registration(*args):
            self.before['source'] = 'x-rincon-queue:' + self.coordinator + '#999'
            return True
        self.controller.get_registration = registration
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])
        self.assertEqual(self.record()['phase'], 'failed')

    def test_aggregate_admission_deadline_prevents_new_transport_write(self):
        clock = [100]
        self.controller.monotonic = lambda: clock[0]
        def physical_household(*args):
            clock[0] = 107
            return self.base
        self.controller.get_household = physical_household
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, [])

    def test_expired_selected_program_control_does_not_fall_back_to_audio_player(self):
        self.controller.admit(self.player, self.observed)
        self.now += PROGRAM_SECONDS
        self.assertTrue(self.command('resume')['control_unconfirmed'])

    def test_owned_execute_new_channel_returns_initial_audio_without_private_preparation(self):
        calls = []
        self.legacy.command = lambda token, data: calls.append(data['action']) or {'play': {'token': 'initial'}, 'behavior': 'REPLACE_ALL'}
        self.controller.binding_for = lambda uid, base: None
        result = self.execute({'action': 'play', 'kind': 'channel', 'request_id': 'new-channel-play'})
        self.assertEqual(result['behavior'], 'REPLACE_ALL')
        self.assertEqual(calls, ['play'])
        self.owner.legacy_state = lambda claims: dict(self.state)
        self.owner.load_routes = lambda: self.fail('Native channel admission fell into private preparation')
        OwnedSonosQueues.adopt(self.owner, self.player, self.observed)
        self.assertEqual(self.actions, [])

    def test_owned_execute_late_nearly_finished_and_finished_emit_no_play_or_enqueue(self):
        self.controller.admit(self.player, self.observed)
        calls = []
        self.legacy.command = lambda token, data: calls.append(data['action']) or {
            'play': {'token': 'would-enqueue'}, 'behavior': 'ENQUEUE'}
        for action in ('nearly_finished', 'finished'):
            result = self.execute({'action': action, 'token': self.token, 'request_id': 'late-' + action})
            self.assertEqual(result, {})
        self.assertEqual(calls, ['nearly_finished', 'finished'])
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_owned_execute_earlier_play_request_cannot_replay_initial_audio(self):
        self.controller.admit(self.player, self.observed)
        self.legacy.command = lambda *args: self.fail('An already handed-off Play was replayed')
        result = self.execute({'action': 'play', 'kind': 'channel', 'request_id': 'original-alexa-play'})
        self.assertTrue(result['control_unconfirmed'])
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_owned_execute_new_ordinary_play_and_its_controls_keep_original_path(self):
        self.controller.admit(self.player, self.observed)
        calls = []
        def ordinary(token, data):
            calls.append(data['action'])
            if data['action'] == 'play':
                self.state['current'] = {'token': 'genuinely-new-song', 'id': 25}
                self.state['selection_kind'] = 'song'
                self.save_state()
                return {'play': {'token': 'genuinely-new-song'}, 'behavior': 'REPLACE_ALL'}
            return {'stop': True}
        self.legacy.command = ordinary
        result = self.execute({'action': 'play', 'kind': 'song', 'request_id': 'new-song-play'})
        self.assertEqual(result['play']['token'], 'genuinely-new-song')
        self.assertEqual(self.execute({'action': 'pause', 'request_id': 'new-song-pause'}), {'stop': True})
        self.assertEqual(calls, ['play', 'pause'])
        self.assertEqual(self.actions, ['SetAVTransportURI', 'Play'])

    def test_cold_started_only_warms_without_reservation_or_transport(self):
        self.durations.clear()
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.warm_calls, [([21], {'wait_seconds': 0})])
        self.assertIsNone(self.record())
        self.assertEqual(self.actions, [])
        self.now += 2
        self.before['position'] = 5
        self.durations[21] = 300
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertEqual(self.record()['phase'], 'confirmed')
        self.assertEqual(self.record()['admit_until'], 130)
        resolved = self.store.resolve(self.user, self.store.container(self.record()))
        self.assertEqual((resolved['firstTrack'], resolved['initialPositionMillis']), (21, 5000))

    def test_duration_becoming_ready_after_original_intent_expiry_cannot_readmit(self):
        self.durations.clear()
        self.controller.admit(self.player, self.observed)
        self.now += 31
        self.durations[21] = 300
        self.assertFalse(self.controller.admit(self.player, self.observed))
        self.assertIsNone(self.record())
        self.assertEqual(self.actions, [])

    def test_early_warm_requires_verified_current_reply_and_original_request(self):
        user = {'id': 7, 'family': self.family}
        data = {'action': 'play', 'kind': 'channel', 'request_id': 'original-alexa-play'}
        reply = {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}}
        self.assertTrue(self.controller.warm_after_play(user, data, reply))
        self.assertEqual(self.warm_calls, [([21], {'wait_seconds': 0})])
        self.warm_calls.clear()
        for changed in (dict(data, request_id='unrelated-request'), dict(data, kind='song'), dict(data, action='resume')):
            self.assertFalse(self.controller.warm_after_play(user, changed, reply))
        self.assertFalse(self.controller.warm_after_play(user, data,
            {'behavior': 'REPLACE_ALL', 'play': {'token': 'unrelated-current-item'}}))
        self.assertEqual(self.warm_calls, [])

    def test_scoped_programme_title_is_factual_but_canonical_metadata_is_unchanged(self):
        original = dict(self.program)
        self.controller.admit(self.player, self.observed)
        scoped = self.store.program(self.user, self.store.container(self.record()))
        self.assertEqual(scoped['title'], original['title'] + ' · via Alexa')
        self.assertEqual(self.program, original)
        metadata = fixture.E.fromstring(self.current_media['CurrentURIMetaData'])[0]
        self.assertEqual(metadata.findtext('{' + fixture.DC + '}title'), scoped['title'])
        self.assertEqual(len(scoped_program_label('x' * 200)), 200)
        self.assertTrue(scoped_program_label('x' * 200).endswith(' · via Alexa'))

    def test_preparing_metadata_does_not_authorize_public_session_or_arbitrary_base(self):
        record = self.store.reserve(self.claims, self.binding, self.program['id'], self.coordinator,
                                    {'before': [], 'position': 2})
        container = self.store.container(record)
        with self.assertRaises(PermissionError):
            self.store.resolve(self.user, container)
        scoped = self.store.program(self.user, container, preparing=True)
        for base in (None, self.service.object_id('channel', 'f' * 32)):
            with self.subTest(base=base), self.assertRaises((ValueError, PermissionError)):
                target(self.observer, self.binding, scoped, self.base, user_id=7,
                    instance_id=container, canonical_base_id=base, account_reference=True, clock=lambda: self.now)
        self.now += 31
        with self.assertRaises(PermissionError):
            self.store.program(self.user, container, preparing=True)

    def test_slow_committed_duration_warm_runs_after_play_transaction_and_defers_seturi(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / 'duration.db'
        catalog = sqlite3.connect(path, isolation_level=None, check_same_thread=False)
        self.addCleanup(catalog.close)
        catalog.executescript('''PRAGMA journal_mode=WAL;
            CREATE TABLE tracks(id INTEGER PRIMARY KEY,modified_ns INTEGER,available INTEGER);
            CREATE TABLE arrify_audio_details(track_id INTEGER PRIMARY KEY,modified_ns INTEGER,payload TEXT);
            INSERT INTO tracks VALUES(21,1,1);''')
        library = SimpleNamespace(index_lock=threading.RLock(), tracks={21: {'title': 'Original song',
            'artist': 'Original artist', 'album': 'Original album'}},
            music=SimpleNamespace(database_path=str(path), lock=threading.RLock()))
        entered, release, finished = threading.Event(), threading.Event(), threading.Event()
        self.addCleanup(release.set)
        parser_locks = []
        def technical(tid):
            parser_locks.append((self.service.a.lock._is_owned(), library.index_lock._is_owned(),
                                 library.music.lock._is_owned()))
            entered.set()
            if not release.wait(5):
                raise OSError('fixture parser did not release')
            with library.music.lock:
                catalog.execute('INSERT INTO arrify_audio_details VALUES(?,?,?)', (tid, 1, '{"duration":182.2}'))
            finished.set()
            return {'duration': 182.2}
        library.technical = technical
        self.service.s.accounts, self.service.s.library = self.service.a, library
        media = SonosMedia(self.service.s, self.service.auth)
        self.addCleanup(media.close)
        self.service.playback = media
        original_warm, scheduling_context = media.warm_durations, []
        def warm(tids, **kwargs):
            scheduling_context.append((self.db.in_transaction, self.service.a.lock._is_owned(),
                                       library.index_lock._is_owned(), library.music.lock._is_owned()))
            return original_warm(tids, **kwargs)
        media.warm_durations = warm
        self.db.commit()
        self.state['events'] = []
        def play(token, data):
            with self.service.a.transaction():
                self.save_state()
                return {'behavior': 'REPLACE_ALL', 'play': {'token': self.token}}
        self.legacy.command = play
        start = time.monotonic()
        self.execute({'action': 'play', 'kind': 'channel', 'request_id': 'original-alexa-play'})
        self.assertLess(time.monotonic() - start, .5)
        self.assertTrue(entered.wait(1))
        self.state['events'] = [{'type': 'started', 'at': self.now, 'item': self.service.a.digest(self.token)[:12]}]
        self.save_state()
        self.db.commit()
        time.sleep(.8)
        self.assertGreater(time.monotonic() - start, .75)
        self.assertTrue(self.controller.admit(self.player, self.observed))
        self.assertIsNone(self.record())
        self.assertEqual(self.actions, [])
        self.assertTrue(all(not any(row) for row in scheduling_context))
        self.assertEqual(parser_locks, [(False, False, False)])
        release.set()
        self.assertTrue(finished.wait(1))
        self.now += 2
        self.before['position'] = 5
        self.assertTrue(self.controller.admit(self.player, self.observed))
        resolved = self.store.resolve(self.user, self.store.container(self.record()))
        self.assertEqual((resolved['firstTrack'], resolved['initialPositionMillis']), (21, 5000))
        self.assertEqual(self.record()['admit_until'], 130)


if __name__ == '__main__':
    unittest.main()
