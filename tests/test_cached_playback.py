"""Lost-response, ownership and queue semantics for local-first selections."""
import copy
import json
import threading
import unittest
import uuid
from unittest.mock import patch
import test_player
from app.listening import Listening
from app.library import PlaybackConflict
from app.native_auth import NativeError
from app.native_playback import cached_playback


class CachedPlaybackTests(unittest.TestCase):
    setUp = test_player.PlayerTests.setUp
    tearDown = test_player.PlayerTests.tearDown

    def start(self):
        self.l = Listening(self.p, now=lambda: 1000)
        return self.l.command(1, dict(action='play', ids=[1, 2, 3], device_id='a'*32,
                                     device_name='iPhone', expected_revision=0))

    def request(self, **overrides):
        state = self.l.load(1); owner = self.l.session(state)
        return dict(action='play', device_id='a'*32, device_name='iPhone',
                    cached_transition_id=str(uuid.uuid4()), cached_prefix_ids=[3, 2, 1],
                    ids=[3, 2, 1], expected_current=state['current'],
                    owner_epoch=owner['epoch'], expected_revision=owner['revision'],
                    expected_intent=owner['intent'], expected_play_id=owner['play_id'], **overrides)

    def call(self, data, **kwargs):
        return cached_playback(self.l, self.p.lib, 1, data, **kwargs)

    def test_lost_response_duplicate_is_read_only_and_returns_latest_state(self):
        before = self.start(); data = self.request()
        accepted = self.call(data)
        counters = accepted['queue_revision'], accepted['intent'], accepted['play_id']
        self.assertEqual(counters, tuple(before['listening'][k]+1 for k in ('revision','intent','play_id')))
        d = self.l.session(self.l.load(1))
        self.l.command(1, dict(action='heartbeat', device_id='a'*32, owner_epoch=d['epoch'],
            expected_current=3, intent=d['intent'], position=27, duration=180,
            observed='playing', report_seq=3))
        with patch('app.native_playback._prepare_cached_selection', side_effect=AssertionError('expanded duplicate')):
            again = self.call(data)
        self.assertEqual(again['position_seconds'], 27)
        self.assertEqual(again['cached_playback_receipt'], accepted['cached_playback_receipt'])
        self.assertEqual((again['queue_revision'], again['intent'], again['play_id']), counters)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 1)
        self.assertNotIn('_cached_playback_receipt', self.p.public(self.l.load(1)))
        self.assertNotIn('fingerprint', json.dumps(again))

    def test_same_id_altered_payload_and_old_owner_are_rejected_without_changes(self):
        self.start(); data = self.request(); self.call(data)
        changed = copy.deepcopy(data); changed['cached_prefix_ids'] = [3, 1, 2]
        with self.assertRaises(PlaybackConflict): self.call(changed)
        state = self.l.load(1); d = self.l.session(state)
        self.l.command(1, dict(action='takeover', device_id='b'*32, expected_revision=d['revision']))
        before = self.l.load(1)
        with self.assertRaises(PlaybackConflict): self.call(data)
        self.assertEqual(self.l.load(1), before)

    def test_removed_receipt_never_blindly_rebases_ambiguous_play(self):
        self.start(); old = self.request(); self.call(old)
        self.call(self.request())
        before = self.l.load(1)
        with self.assertRaises(PlaybackConflict): self.call(old)
        self.assertEqual(self.l.load(1), before)

    def test_source_expansion_does_not_hold_account_writer_and_rechecks_remote_pause(self):
        self.start(); data = self.request()
        from app.native_playback import _prepare_cached_selection
        entered, release = threading.Event(), threading.Event()
        failure = []
        def held(*args):
            entered.set(); self.assertTrue(release.wait(4))
            return _prepare_cached_selection(*args)
        def run():
            try: self.call(data)
            except Exception as exc: failure.append(exc)
        with patch('app.native_playback._prepare_cached_selection', side_effect=held):
            t = threading.Thread(target=run); t.start()
            try:
                self.assertTrue(entered.wait(2))
                acquired = self.a.lock.acquire(timeout=1)
                self.assertTrue(acquired, 'Slow source work must not hold account writer lock')
                if acquired:
                    try:
                        state = self.l.load(1); d = self.l.session(state)
                        self.l.command(1, dict(action='pause', device_id='b'*32, expected_revision=d['revision']))
                    finally: self.a.lock.release()
            finally: release.set(); t.join(4)
        self.assertFalse(t.is_alive())
        self.assertEqual(len(failure), 1); self.assertIsInstance(failure[0], PlaybackConflict)
        final = self.l.load(1)
        self.assertEqual(final['current'], 1); self.assertFalse(self.l.session(final)['playing'])
        self.assertNotIn('_cached_playback_receipt', final)

    def test_two_cold_duplicates_commit_once(self):
        self.start(); data = self.request()
        from app.native_playback import _prepare_cached_selection
        barrier = threading.Barrier(2); values = []; failures = []
        def held(*args):
            result = _prepare_cached_selection(*args); barrier.wait(3); return result
        def run():
            try: values.append(self.call(data))
            except Exception as exc: failures.append(exc)
        with patch('app.native_playback._prepare_cached_selection', side_effect=held):
            threads = [threading.Thread(target=run) for _ in range(2)]
            for t in threads: t.start()
            for t in threads: t.join(5)
        self.assertFalse(failures); self.assertEqual(len(values), 2)
        self.assertEqual(values[0]['cached_playback_receipt'], values[1]['cached_playback_receipt'])
        self.assertEqual(values[0]['queue_revision'], 2)

    def test_repeated_occurrences_and_shuffle_keep_cached_prefix_order(self):
        self.start(); data = self.request()
        data.update(ids=[1, 2, 1, 3, 2], cached_prefix_ids=[2, 1, 2], shuffle=True)
        result = self.call(data)
        self.assertEqual(result['current_track_id'], 2)
        self.assertEqual(self.l.load(1)['upcoming'][:2], [1, 2])
        self.assertEqual(sorted([2] + self.l.load(1)['upcoming']), [1, 1, 2, 2, 3])
        self.assertTrue(result['shuffle'])
        self.assertEqual(result['cached_playback_receipt']['prefix_ids'], [2, 1, 2])
        self.assertEqual(self.call(data)['queue_revision'], result['queue_revision'])

    def test_changed_membership_and_unreadable_source_do_not_partially_commit(self):
        self.start(); data = self.request(); data['cached_prefix_ids'] = [3, 3]
        before = self.l.load(1)
        with self.assertRaises(NativeError): self.call(data)
        self.assertEqual(self.l.load(1), before)
        data['cached_prefix_ids'] = [3]; data['ids'] = [3, 999]
        with self.assertRaises(ValueError): self.call(data)
        self.assertEqual(self.l.load(1), before)

    def test_receipt_and_mutation_roll_back_together_and_publish_after_commit(self):
        self.start(); data = self.request(); before = self.l.load(1)
        real = self.l._command
        def wrong(*args, **kwargs):
            real(*args, **kwargs)
            state = self.p.load(1); state['upcoming'] = []
            self.a.db.execute('UPDATE player SET state=? WHERE user_id=1', (json.dumps(state),))
        with patch.object(self.l, '_command', side_effect=wrong):
            with self.assertRaises(PlaybackConflict): self.call(data)
        self.assertEqual(self.l.load(1), before)
        published = []
        class Events:
            def publish(inner, uid):
                self.assertFalse(self.a.db.in_transaction)
                published.append(self.l.load(uid).get('_cached_playback_receipt'))
        self.l.events = Events()
        self.call(data); self.call(data)
        self.assertEqual(len(published), 1)
        self.assertEqual(published[0]['id'], data['cached_transition_id'])

    def test_authorization_is_rechecked_after_source_work_and_before_receipt_replay(self):
        self.start(); data = self.request(); calls = []
        def authorize():
            calls.append(1)
            if len(calls) > 1: raise NativeError(403, 'account_unavailable', 'Playback access denied.')
        before = self.l.load(1)
        with self.assertRaises(NativeError): self.call(data, authorize=authorize)
        self.assertEqual(self.l.load(1), before)
        self.call(data)
        with self.assertRaises(NativeError): self.call(data, authorize=authorize)

    def test_channel_source_preserves_seeded_prefix_and_duplicates_skip_source_work(self):
        self.start(); data = self.request()
        data.pop('ids'); data['source'] = dict(kind='channels', id='test')
        data['cached_prefix_ids'] = [3,2,3,1]
        with patch('app.native_library.selection', return_value=({'name':'Test channel'}, [1,2,3])) as expansion:
            result = self.call(data)
            count = self.p.lib.turn
            again = self.call(data)
            self.assertEqual(expansion.call_count, 1)
        state = self.l.load(1)
        self.assertEqual([state['current']] + state['upcoming'][:3], [3,2,3,1])
        self.assertEqual(state['channel'], 'test')
        self.assertEqual(result['cached_playback_receipt'], again['cached_playback_receipt'])
        self.assertEqual(self.p.lib.turn, count, 'Duplicate Play must not consume rotation RNG')
        self.assertEqual(state['playback_context'], dict(kind='channels', id='test', name='Test channel'))

    def test_source_deleted_after_commit_still_replays_receipt_without_expansion(self):
        self.start(); data = self.request()
        data.pop('ids'); data['source'] = dict(kind='playlists', id='saved')
        with patch('app.native_library.selection', return_value=({'name':'Saved playlist'}, [1,2,3])):
            result = self.call(data)
        with patch('app.native_library.selection', side_effect=ValueError('Source removed')):
            self.assertEqual(self.call(data)['cached_playback_receipt'], result['cached_playback_receipt'])

    def test_unavailable_intermediate_history_does_not_reject_the_requested_song(self):
        self.start(); data = self.request(); data['cached_history_ids'] = [2,999,3]
        accepted = self.call(data)
        self.assertEqual(accepted['current_track_id'], 3)
        self.assertEqual(self.l.load(1)['history'], [1,2,3])
        self.call(data)
        self.assertEqual(self.l.load(1)['history'], [1,2,3])

    def test_coalesced_unsent_history_is_atomic_bounded_and_never_replayed(self):
        self.start(); data = self.request(); data['cached_history_ids'] = [2,3,2,1]
        accepted = self.call(data); first = self.l.load(1)
        self.assertEqual(first['history'], [1,2,3,2,1])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0,
                         'Queue history must never fabricate timed listening statistics')
        self.call(data)
        self.assertEqual(self.l.load(1)['history'], first['history'])
        changed = dict(data, cached_history_ids=[2,3,1])
        with self.assertRaises(PlaybackConflict): self.call(changed)
        self.assertEqual(self.l.load(1)['history'], first['history'])
        newer = self.request(); newer['cached_history_ids'] = [1]*250
        self.call(newer)
        self.assertEqual(len(self.l.load(1)['history']), 250)
        self.assertEqual(self.l.load(1)['history'], [1]*250)

    def test_malformed_request_is_rejected_without_state_or_rng_changes(self):
        self.start(); data = self.request(); before = self.l.load(1)
        for field, value in [('expected_revision', True), ('expected_play_id', -1),
                             ('expected_intent', 1.5), ('cached_prefix_ids', [True]),
                             ('takeover_if_inactive', True), ('cached_transition_id', 'x'*36),
                             ('unexpected', 'private')]:
            with self.subTest(field=field):
                bad = dict(data); bad[field] = value
                with self.assertRaises(NativeError): self.call(bad)
                self.assertEqual(self.l.load(1), before)
