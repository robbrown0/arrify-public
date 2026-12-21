"""Finite native Alexa handoffs: real stores/queues and fake receivers only."""
from dataclasses import asdict
import json
from types import SimpleNamespace
from unittest.mock import patch
import unittest

from app.alexa_sonos_native_program import NativeProgramBinding
from app.sonos_program_handoffs import SonosProgramHandoffs
from test_sonos_radio import SonosRadioFixture
import test_sonos_program_handoffs as handoff_fixture


class FiniteReceiverTests(unittest.TestCase):
    # Reuse setup helpers, not inherited test cases/counts.
    setUp = handoff_fixture.ProgramHandoffTests.setUp
    reference = handoff_fixture.ProgramHandoffTests.reference
    bind = handoff_fixture.ProgramHandoffTests.bind
    save_state = handoff_fixture.ProgramHandoffTests.save_state
    record = handoff_fixture.ProgramHandoffTests.record
    command = handoff_fixture.ProgramHandoffTests.command
    execute = handoff_fixture.ProgramHandoffTests.execute

    def finite(self, kind='playlist'):
        self.state.pop('channel')
        self.state.update(selection_kind=kind, label='Finite selection', ids=[21, 22, 21])
        self.save_state()
        self.mode = 'NORMAL'
        self.mode_lost = False
        self.mode_applied = True
        original = self.owner.rpc
        def rpc(route, action, values):
            if action == 'GetTransportSettings':
                return {'PlayMode': self.mode}
            if action == 'SetPlayMode':
                self.actions.append(action)
                control = self.db.execute('SELECT phase FROM sonos_program_controls ORDER BY rowid DESC LIMIT 1').fetchone()
                if control:
                    self.assertEqual(control[0], 'sent')
                else:
                    self.assertTrue(json.loads(self.record()['evidence'])['initial_mode_consumed'])
                if self.mode_applied:
                    self.mode = values['NewPlayMode']
                if self.mode_lost:
                    raise OSError('Lost acknowledgement')
                return {}
            return original(route, action, values)
        self.owner.rpc = rpc

    def test_each_music_kind_preserves_exact_selection_and_admits_only_once(self):
        for kind in ('song', 'album', 'artist', 'playlist'):
            with self.subTest(kind=kind):
                # Independent fresh fixture keeps each test family isolated.
                case = FiniteReceiverTests()
                case.setUp()
                try:
                    case.finite(kind)
                    self.assertTrue(case.controller.admit(case.player, case.observed))
                    resolved = case.store.resolve(case.user, case.store.container(case.record()))
                    self.assertEqual(resolved['selection'], {'kind': kind, 'ids': [21, 22, 21], 'label': 'Finite selection'})
                    self.assertEqual(resolved['initialPositionMillis'], 2000)
                    case.controller.admit(case.player, case.observed)
                    case.controller.settle()
                    self.assertEqual(case.actions, ['SetAVTransportURI', 'Play'])
                finally:
                    case.doCleanups()

    def test_finite_controls_and_modes_are_fenced_and_consumed_once(self):
        self.finite()
        self.controller.admit(self.player, self.observed)
        for action, mode in [('shuffle_on', 'SHUFFLE_NOREPEAT'), ('loop_on', 'SHUFFLE'),
                             ('shuffle_off', 'REPEAT_ALL'), ('loop_off', 'NORMAL')]:
            self.assertEqual(self.command(action), {'message': 'Okay.'})
            self.assertEqual(self.mode, mode)
            before = list(self.actions)
            self.assertEqual(self.command(action), {'message': 'Okay.'})
            self.assertEqual(self.actions, before)
        for action in ('next', 'previous', 'pause', 'resume', 'stop'):
            self.assertEqual(self.command(action), {'message': 'Okay.'})
        self.current_media['CurrentURI'] = 'foreign-source'
        before = list(self.actions)
        self.assertTrue(self.command('shuffle_on', 'foreign-mode')['control_unconfirmed'])
        self.assertEqual(self.actions, before)

    def test_lost_mode_reply_and_restart_observe_without_resending(self):
        self.finite()
        self.controller.admit(self.player, self.observed)
        self.mode_lost, self.mode_applied = True, False
        self.assertTrue(self.command('shuffle_on')['control_pending'])
        before = list(self.actions)
        self.controller.settle()
        self.assertTrue(self.command('shuffle_on')['control_pending'])
        self.mode = 'SHUFFLE_NOREPEAT'
        self.assertEqual(self.command('shuffle_on'), {'message': 'Okay.'})
        self.assertEqual(self.actions, before)

    def test_initial_shuffle_mode_lost_reply_never_replays_and_keeps_original_order(self):
        self.finite()
        self.state.update(shuffle=True, original=[22, 21, 21])
        self.save_state()
        self.mode_lost, self.mode_applied = True, False
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, ['SetAVTransportURI', 'SetPlayMode'])
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'SetPlayMode'])
        self.mode = 'SHUFFLE_NOREPEAT'
        self.controller.settle()
        self.assertEqual(self.actions, ['SetAVTransportURI', 'SetPlayMode', 'Play'])
        resolved = self.store.resolve(self.user, self.store.container(self.record()))
        self.assertEqual(resolved['selection']['original'], [22, 21, 21])
        self.assertEqual(resolved['firstOrdinal'], 1)
        self.mode_lost, self.mode_applied = False, True
        self.assertEqual(self.command('shuffle_off'), {'message': 'Okay.'})
        self.assertEqual(self.mode, 'NORMAL')

    def test_ordered_start_clears_prior_repeat_mode_without_changing_track(self):
        self.finite()
        self.mode = 'REPEAT_ALL'
        self.controller.admit(self.player, self.observed)
        self.assertEqual(self.actions, ['SetAVTransportURI', 'SetPlayMode', 'Play'])
        self.assertEqual(self.mode, 'NORMAL')
        self.assertEqual(self.store.resolve(self.user, self.store.container(self.record()))['firstTrack'], 21)

    def test_invalid_or_late_finite_selection_cannot_take_over(self):
        self.finite()
        for change in ({'events': []}, {'index': 1}, {'ids': [22, 21]}, {'loop': True},
                       {'ids': [21] * 10001}, {'last_control': {'action': 'play', 'at': 0}}):
            with self.subTest(change=next(iter(change))):
                original = dict(self.state)
                self.state.update(change)
                self.save_state()
                self.assertFalse(self.controller.admit(self.player, self.observed))
                self.assertEqual(self.actions, [])
                self.state = original

    def test_restart_retains_snapshot_and_both_accounts_remain_required(self):
        self.finite()
        self.controller.admit(self.player, self.observed)
        container = self.store.container(self.record())
        expected = self.store.resolve(self.user, container)
        restarted = SonosProgramHandoffs(self.service, clock=lambda: self.now)
        self.assertEqual(restarted.resolve(self.user, container), expected)
        self.state['ids'].reverse()
        self.save_state()
        self.assertEqual(restarted.resolve(self.user, container), expected)
        for user in ({'id': 8, 'family': self.user['family']}, {'id': 7, 'family': 'foreign'}):
            with self.assertRaises(PermissionError):
                restarted.resolve(user, container)
        self.legacy_valid = False
        with self.assertRaises(PermissionError):
            restarted.resolve(self.user, container)


class FiniteQueueTests(SonosRadioFixture):
    def reserve(self, ids, kind='playlist', *, shuffled=False, prefetch=False):
        self.linked()
        # The resolver may return repeated entries, e.g. a curated collection.
        with patch.object(self.playback, 'select', return_value=(ids, 'Finite selection')):
            with patch('app.alexa_playback.random.SystemRandom.shuffle', side_effect=lambda rows: rows.reverse()):
                played = self.play('play', kind=kind, query='Finite selection', shuffle=shuffled)['play']
        self.play('started', token=played['token'])
        if prefetch:
            self.play('nearly_finished', token=played['token'])
        if not hasattr(self.s, 'alexa'):
            self.s.alexa = SimpleNamespace(playback=self.playback)
        legacy_user = self.auth.identity(self.tokens['access_token'])
        row = self.a.db.execute('SELECT device,state FROM alexa_playback WHERE family=?', (legacy_user['family'],)).fetchone()
        state = json.loads(row['state'])
        claims = {'u': self.uid, 'f': legacy_user['family'], 'd': row['device'], 't': state['current']['id'], 'item': played['token']}
        household = self.a.db.execute('SELECT household FROM sonos_families WHERE family=?', (self.user['family'],)).fetchone()[0]
        binding = NativeProgramBinding(self.uid, self.user['family'], 'physical-household', household,
            'observed-proof', ids[0], 'artwork', 111, 2, (('sid', '111'), ('sn', '2'), ('flags', '0')),
            'observed-descriptor', '100c206c', '0', 'true', self.clock)
        with self.a.transaction():
            self.a.db.execute('INSERT OR REPLACE INTO sonos_program_accounts VALUES(?,?,?,?,?)',
                (binding.family, self.uid, binding.household_digest, self.clock, json.dumps(asdict(binding))))
        store = self.service.program_handoffs
        record = store.reserve(claims, binding, store.base_id(state), 'test-coordinator', {'position': 7})
        self.assertTrue(store.spend(record['id'], 'armed', 'uri_sent'))
        self.container = store.container(record)
        return self.radio.session(self.user, self.container, 'finite-playback')

    def initial(self, queue):
        context = self.radio.context(self.user, queue, {}, wait_for_start=True)
        self.assertEqual(context['container']['type'], 'playlist')
        self.assertTrue(context['playbackPolicies']['canShuffle'])
        params = {'reason': 'load', 'isExplicit': 'true', 'contextVersion': context['contextVersion']}
        return self.radio.window(self.user, queue, params), params

    def test_each_finite_kind_keeps_origin_in_programme_and_distinct_occurrences(self):
        for kind in ('song', 'album', 'artist', 'playlist'):
            with self.subTest(kind=kind):
                case = FiniteQueueTests()
                case.setUp()
                try:
                    title = 'Long recording title ' * 8
                    case.library.tracks[1]['title'] = title
                    queue = case.reserve([1] if kind == 'song' else [1, 2, 1], kind=kind)
                    window, params = case.initial(queue)
                    self.assertTrue(case.radio.context(case.user, queue)['container']['name'].endswith(' · via Alexa'))
                    self.assertTrue(window['includesEndOfQueue'])
                    self.assertEqual(len({x['id'] for x in window['items']}), len(window['items']))
                    for item in window['items']:
                        self.assertLessEqual(len(item['track']['name']), 76)
                        tid = int(case.service.unpack(item['track']['id']['objectId'])[1])
                        self.assertEqual(item['track']['name'], case.library.tracks[tid]['title'][:76])
                    self.assertEqual(case.library.tracks[1]['title'], title)
                    self.assertEqual(case.radio.window(case.user, queue, params), window)
                finally:
                    case.doCleanups()

    def test_order_duplicates_end_and_lost_initial_reply_preserve_occurrences(self):
        queue = self.reserve([2, 1, 2, 3])
        window, params = self.initial(queue)
        self.assertEqual([self.service.unpack(row['track']['id']['objectId'])[1] for row in window['items']], ['2', '1', '2', '3'])
        ids = [row['id'] for row in window['items']]
        self.assertEqual(len(set(ids)), 4)
        self.assertTrue(window['includesBeginningOfQueue'])
        self.assertTrue(window['includesEndOfQueue'])
        self.assertEqual(window['windowPlayhead'], {'itemId': ids[0], 'positionMillis': 7000})
        self.assertEqual(self.radio.window(self.user, queue, params), window)
        self.assertIsNone(self.radio.queues.adjacent(self.user, queue, ids[-1], 1))
        self.assertEqual(self.radio.queues.adjacent(self.user, queue, ids[2], -1)['occurrence'], ids[1])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 4)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_usage_reports').fetchone()[0], 0)

    def test_ten_thousand_items_keep_duration_work_bounded_and_do_not_truncate(self):
        ids = ([1, 2, 3] * 3334)[:10000]
        queue = self.reserve(ids)
        first, _ = self.initial(queue)
        self.assertFalse(first['includesEndOfQueue'])
        last = self.a.db.execute('SELECT occurrence FROM speaker_queue_items WHERE queue=? AND ordinal=9999', (queue,)).fetchone()[0]
        with patch.object(self.service.playback, 'cached_durations', wraps=self.service.playback.cached_durations) as cache:
            window = self.radio.window(self.user, queue, {'itemId': last, 'previousWindowSize': '2'})
            self.radio.versions(self.user, queue)
        self.assertTrue(window['includesEndOfQueue'])
        self.assertLessEqual(max(len(call.args[0]) for call in cache.call_args_list), 161)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 10000)
        self.assertNotEqual(window['items'][-1]['id'], first['items'][0]['id'])

    def test_late_evicted_audioplayer_callback_cannot_lose_native_control_binding(self):
        queue = self.reserve([1, 2, 3], prefetch=True)
        row = self.a.db.execute("SELECT family,device,state FROM alexa_playback WHERE json_extract(state,'$.sonos_program') IS NOT NULL").fetchone()
        state = json.loads(row['state'])
        self.assertTrue(state['queued'])
        self.play('started', token=state['queued']['token'])
        store = self.service.program_handoffs
        records = store.current_for(row['family'], row['device'])
        self.assertEqual([r['id'] for r in records], [state['sonos_program']])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 3)
        self.play('play', kind='song', query='Other song')
        self.assertEqual(store.current_for(row['family'], row['device']), [])

    def test_initial_shuffle_preserves_original_order_and_selected_occurrence(self):
        queue = self.reserve([1, 2, 3], shuffled=True)
        window, params = self.initial(queue)
        self.assertEqual(self.service.unpack(window['items'][0]['track']['id']['objectId'])[1], '3')
        rows = self.a.db.execute('SELECT track,occurrence FROM speaker_queue_items WHERE queue=? ORDER BY ordinal', (queue,)).fetchall()
        self.assertEqual([r['track'] for r in rows], [1, 2, 3])
        self.assertEqual(window['windowPlayhead'], {'itemId': rows[2]['occurrence'], 'positionMillis': 7000})
        self.assertEqual(self.radio.window(self.user, queue, params), window)
        self.assertEqual(self.radio.queues.adjacent(self.user, queue, rows[2]['occurrence'], -1)['track'], 2)

    def test_real_database_reopen_preserves_selection_and_occurrences(self):
        from app.accounts import Accounts
        from app.sonos_service import SonosService
        queue = self.reserve([1, 2, 1, 3])
        expected, params = self.initial(queue)
        reopened = Accounts(self.directory.name)
        self.addCleanup(reopened.db.close)
        server = SimpleNamespace(accounts=reopened, library=self.library, player=self.s.player,
            stream_grants=self.s.stream_grants, active_streams=self.s.active_streams, alexa=self.s.alexa)
        restarted = SonosService(server, self.service.auth.origin, now=lambda: self.clock)
        self.addCleanup(restarted.close)
        self.assertEqual(restarted.radio.session(self.user, self.container, 'finite-playback'), queue)
        self.assertEqual(restarted.radio.window(self.user, queue, params), expected)
        self.assertEqual(reopened.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 4)

    def test_concurrent_context_and_load_retries_keep_one_queue_and_occurrences(self):
        from concurrent.futures import ThreadPoolExecutor
        queue = self.reserve([1, 2, 1, 3])
        expected, params = self.initial(queue)
        def retry(_):
            actual = self.radio.session(self.user, self.container, 'finite-playback')
            return actual, self.radio.window(self.user, actual, params)
        with ThreadPoolExecutor(max_workers=4) as pool:
            replies = list(pool.map(retry, range(12)))
        self.assertTrue(all(reply == (queue, expected) for reply in replies))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queue_items WHERE queue=?', (queue,)).fetchone()[0], 4)

    def test_missing_recording_is_tombstone_and_does_not_reorder_other_items(self):
        queue = self.reserve([1, 2, 1, 3])
        before, _ = self.initial(queue)
        del self.library.tracks[2]
        after = self.radio.window(self.user, queue, {'itemId': before['items'][0]['id']})
        self.assertEqual([row['id'] for row in after['items']], [row['id'] for row in before['items']])
        self.assertEqual(after['items'][1], {'id': before['items'][1]['id'], 'deleted': True})
        self.assertTrue(after['includesEndOfQueue'])
