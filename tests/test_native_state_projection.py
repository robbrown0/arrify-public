"""Native DTO projection must not render the web queue under the writer lock."""
import http.client
import json
import threading
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import test_native_http
from app.library import Library, Player
from app.listening import Listening
from app.native_auth import NativeSessions
from app.native_playback import snapshot, cached_playback


class NativeStateProjectionTests(unittest.TestCase):
    tearDown = test_native_http.NativeHTTPTests.tearDown

    def setUp(self):
        test_native_http.NativeHTTPTests.setUp(self)
        self.lib = Library.__new__(Library)
        self.lib.index_lock = threading.RLock()
        self.lib.tracks = {i: {'id': i, 'title': f'Fixture {i}', 'artist': 'Fixture', 'album': 'Fixture'}
                           for i in range(1, 302)}
        self.p = Player(self.a, self.lib)
        self.l = Listening(self.p, now=lambda: 1000)
        self.server.library = self.lib
        self.server.player = self.p
        self.server.listening = self.l
        pair = NativeSessions(self.a).login({'username': 'listener', 'password': 'long-test-password', 'device_name': 'Fixture'})
        self.token = pair['access_token']
        self.uid = self.a.identity(self.token, 'native')['id']
        self.l.command(self.uid, dict(action='play', ids=list(range(1, 302)), device_id='a'*32, expected_revision=0))

    def native(self, data=None, status=200):
        connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
        try:
            connection.request('GET' if data is None else 'POST', '/api/v1/native/playback',
                               None if data is None else json.dumps(data),
                               {'Content-Type': 'application/json', 'Authorization': 'Bearer '+self.token})
            response = connection.getresponse()
            body = json.loads(response.read())
            self.assertEqual(response.status, status, body)
            return body
        finally:
            connection.close()

    def test_native_get_matches_full_dto_without_slow_metadata_lookup(self):
        original = self.lib.track
        calls = []
        def slow_lookup(tid):
            calls.append((tid, self.a.lock._is_owned()))
            time.sleep(.001)
            return original(tid)
        with patch.object(self.lib, 'track', side_effect=slow_lookup):
            full = self.l.state(self.uid)
            self.assertEqual(len(calls), 252, 'Web projection resolves current, next and 250 queued DTOs')
            self.assertTrue(all(locked for _, locked in calls))
            self.assertEqual(len(full['queue']), 250)
            self.assertEqual(full['track']['title'], 'Fixture 1')
            calls.clear()
            native = self.native()
            self.assertEqual(calls, [], 'Native GET must not materialize unused track metadata')
        self.assertEqual(native, snapshot(full))
        self.assertEqual(native['upcoming_track_ids'], [2, 3, 4])

    def test_native_resume_and_takeover_keep_full_dto_and_presence_fences_without_metadata(self):
        for action, device in [('resume', 'a'*32), ('takeover', 'b'*32)]:
            with self.a.lock:
                state = self.l.load(self.uid)
                before = snapshot(self.l.public(state))
                saved = json.dumps(self.p.load(self.uid))
                command = dict(action=action, device_id=device, expected_revision=before['queue_revision'])
                expected = snapshot(self.l.command(self.uid, command))
                self.a.db.execute('UPDATE player SET state=? WHERE user_id=?', (saved, self.uid))
            acquired = []
            self.server.live_activities = SimpleNamespace(local_presence=SimpleNamespace(acquired=lambda *args: acquired.append(args)))
            with patch.object(self.lib, 'track', side_effect=AssertionError('Unexpected native metadata lookup')):
                actual = self.native(command)
            self.assertEqual(actual, expected)
            self.assertEqual(len(acquired), 1)
            self.assertEqual(acquired[0][2:4], (before, actual))
            self.assertEqual(actual['owner_device_id'], device)

    def test_missing_catalog_entries_keep_existing_250_position_filtering(self):
        for tid in [1, 2, 3, 5]:
            self.lib.tracks.pop(tid)
        expected = snapshot(self.l.state(self.uid))
        with patch.object(self.lib, 'track', side_effect=AssertionError('Unexpected metadata')):
            self.assertEqual(self.native(), expected)
        self.assertEqual(expected['upcoming_track_ids'], [4, 6, 7])
        # Do not expose an ID beyond the web projection's existing prefix.
        self.lib.tracks = {301: self.lib.tracks[301]}
        self.assertEqual(self.native()['upcoming_track_ids'], [])

    def test_stale_takeover_rolls_back_owner_epoch_queue_and_seen_in_real_sqlite(self):
        with self.a.lock:
            saved = self.a.db.execute('SELECT state FROM player WHERE user_id=?', (self.uid,)).fetchone()[0]
            before = self.l.load(self.uid)
            revision = before['listening']['revision']
        command = dict(action='takeover', device_id='b'*32, expected_revision=revision-1)
        with patch.object(self.lib, 'track', side_effect=AssertionError('Stale command must not render metadata')):
            denied = self.native(command, status=409)
        self.assertEqual(denied['error']['code'], 'playback_changed')
        with self.a.lock:
            after = self.l.load(self.uid)
            stored = self.a.db.execute('SELECT state FROM player WHERE user_id=?', (self.uid,)).fetchone()[0]
        self.assertEqual(stored, saved, 'Rejected takeover must leave the complete persisted state unchanged')
        for key in ['owner', 'epoch', 'revision', 'intent', 'seen', 'seek_intent', 'seek_target']:
            self.assertEqual(after['listening'][key], before['listening'][key], key)
        self.assertEqual(after['current'], before['current'])
        self.assertEqual(after['upcoming'], before['upcoming'])

    def test_cached_receipt_duplicate_is_metadata_free_and_does_not_advance_again(self):
        import uuid
        state = self.l.load(self.uid); owner = self.l.session(state)
        request = dict(action='play', device_id='a'*32, cached_transition_id=str(uuid.uuid4()),
                       ids=[3, 2, 1], cached_prefix_ids=[3, 2, 1], owner_epoch=owner['epoch'],
                       expected_revision=owner['revision'], expected_current=state['current'],
                       expected_intent=owner['intent'], expected_play_id=owner['play_id'])
        first = cached_playback(self.l, self.lib, self.uid, request)
        with patch.object(self.lib, 'track', side_effect=AssertionError('Receipt retry must not resolve metadata')):
            again = cached_playback(self.l, self.lib, self.uid, request)
        self.assertEqual(again, first)
        self.assertEqual(again['cached_playback_receipt']['prefix_ids'], [3, 2, 1])
        self.assertEqual(again['queue_revision'], owner['revision']+1)
