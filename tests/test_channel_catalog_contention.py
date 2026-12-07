"""A future channel reservation cannot retain account authorization behind a scan."""
from contextlib import contextmanager
import http.client
import json
import threading
import unittest
from types import SimpleNamespace

from app.library import Library
from app.listening_events import ListeningEvents
from app.playback_work import PlaybackWorkBusy
import test_native_channel_cache as fixtures


class ChannelCatalogContentionTests(unittest.TestCase):
    setUp = fixtures.NativeChannelCacheTests.setUp
    tearDown = fixtures.NativeChannelCacheTests.tearDown
    cmd = fixtures.NativeChannelCacheTests.cmd
    call = fixtures.NativeChannelCacheTests.call
    saved = fixtures.NativeChannelCacheTests.saved

    def tail(self, ids):
        with self.a.lock:
            state = self.p.load(1)
            state['upcoming'] = list(ids)
            self.a.db.execute('UPDATE player SET state=? WHERE user_id=1', (json.dumps(state),))

    @contextmanager
    def held_catalog(self):
        entered, release = threading.Event(), threading.Event()
        self.release_catalog = release

        def hold():
            with self.music.lock:
                entered.set()
                release.wait(10)

        writer = threading.Thread(target=hold)
        writer.start()
        try:
            self.assertTrue(entered.wait(2))
            yield
        finally:
            release.set()
            writer.join(2)
            self.assertFalse(writer.is_alive())

    def before_release(self, call):
        done, result, errors = threading.Event(), [], []

        def run():
            try:
                result.append(call())
            except BaseException as error:
                errors.append(error)
            finally:
                done.set()

        worker = threading.Thread(target=run)
        worker.start()
        try:
            self.assertTrue(done.wait(1.5), 'Request must finish BEFORE catalog publication is released')
        finally:
            if not done.is_set():
                self.release_catalog.set()
            worker.join(6)
        if errors:
            raise errors[0]
        return result[0]

    def request(self, path, data=None, token=None):
        connection = http.client.HTTPConnection('127.0.0.1', self.s.server_port, timeout=5)
        try:
            connection.request('POST' if data is not None else 'GET', path,
                               json.dumps(data) if data is not None else None,
                               {'Content-Type': 'application/json',
                                'Authorization': 'Bearer ' + (token or self.pair['access_token'])})
            response = connection.getresponse()
            return response.status, json.loads(response.read()), dict(response.getheaders())
        finally:
            connection.close()

    def native(self, action, **extra):
        # Refresh the authoritative revision, including a legitimate optional
        # refill after contention clears. Reuse transition identity, not stale fencing.
        state = self.s.listening.state(1)
        listening = state['listening']
        return self.request('/api/v1/native/playback',
                            {'action': action, 'device_id': 'a' * 32, 'device_name': 'iPhone',
                             'owner_epoch': listening['epoch'],
                             'expected_revision': listening['revision'], **extra})

    def persisted(self):
        with self.a.lock:
            return {table: [tuple(row) for row in self.a.db.execute(
                'SELECT * FROM ' + table + ' WHERE user_id=1')]
                    for table in ('player', 'listening_status', 'history')}

    def test_last_reserved_next_and_other_account_manifest_finish_during_contention(self):
        self.tail([2])
        self.a.register('otherlistener', 'a-strong-password', email='other@example.invalid')
        self.a.approve('otherlistener')
        uid = self.a.db.execute("SELECT id FROM users WHERE username='otherlistener'").fetchone()[0]
        other = self.s.listening.command(uid, {'action': 'play', 'ids': [3, 4],
            'device_id': 'b' * 32, 'device_name': 'iPad', 'owner_epoch': 0, 'expected_revision': 0})
        pair = self.auth.login({'username': 'otherlistener', 'password': 'a-strong-password',
                                'device_name': 'iPad'})
        with self.held_catalog():
            status, _, _ = self.before_release(lambda: self.native('next', transition_id='reserved-once'))
            self.assertEqual(status, 200)
            saved = self.saved()
            self.assertEqual((saved['current'], saved['upcoming']), (2, []))
            status, body, _ = self.before_release(lambda: self.request('/api/v1/native/playback/manifest',
                {'device_id': 'b' * 32, 'owner_epoch': other['listening']['epoch'],
                 'profile': 'original', 'current_only': True}, pair['access_token']))
            self.assertEqual(status, 200)
            self.assertEqual(body['queue_track_ids'], [3])
            self.assertEqual(self.before_release(lambda: self.native('next', transition_id='reserved-once'))[0], 200)
            self.assertEqual(self.saved()['current'], 2)

    def test_empty_tail_busy_response_rolls_back_then_same_transition_advances_once(self):
        self.tail([])
        events = ListeningEvents()
        self.s.listening.events = events
        before = self.persisted()
        with self.held_catalog():
            status, body, headers = self.before_release(lambda: self.native('next', transition_id='deferred-once'))
            self.assertEqual(status, 503)
            self.assertEqual(body['error']['code'], 'playback_priority')
            self.assertEqual(headers['X-Arrify-Deferred'], 'playback-priority')
            self.assertEqual(headers['Retry-After'], '1')
            self.assertEqual(self.persisted(), before)
            self.assertEqual(events.version(1), 0)
        self.assertEqual(self.native('next', transition_id='deferred-once')[0], 200)
        after = self.saved()
        self.assertNotEqual(after['current'], 1)
        self.assertEqual(self.native('next', transition_id='deferred-once')[0], 200)
        self.assertEqual(self.saved(), after)

    def test_initial_channel_selections_defer_without_changing_player_or_listening(self):
        for extra in ({'channel': 'fixture-channel'}, {'channel': 'fixture-channel', 'track_id': 2}):
            with self.subTest(extra=extra):
                before = self.persisted()
                with self.held_catalog():
                    status, _, _ = self.before_release(lambda: self.native('play', **extra))
                    self.assertEqual(status, 503)
                    self.assertEqual(self.persisted(), before)
                self.assertEqual(self.native('play', **extra)[0], 200)

    def test_optional_lookahead_defers_without_rng_or_prefix_mutation_then_refills(self):
        for tail in ([], [2, 3]):
            with self.subTest(tail=tail):
                self.tail(tail)
                before = self.saved()
                draws = self.pick.call_count
                with self.held_catalog():
                    status, body, _ = self.before_release(lambda: self.request(
                        '/api/v1/native/playback/manifest',
                        {'device_id': 'a' * 32, 'owner_epoch': before['listening']['epoch'],
                         'profile': 'original', 'window_count': 64}))
                    self.assertEqual(status, 200)
                    self.assertEqual(body['queue_track_ids'], [before['current']] + tail)
                    self.assertEqual(self.saved(), before)
                    self.assertEqual(self.pick.call_count, draws)
                state = self.s.listening.state(1)
                self.assertEqual(state['upcoming'][:len(tail)], tail)
                self.assertEqual(len(state['upcoming']), 3)

    def test_required_collection_membership_uses_nonblocking_guard(self):
        self.music.dynamic_playlists = {'all': 'all'}
        self.music.playlist_definitions.append({'slug': 'all', 'section': 'playlists'})
        library = SimpleNamespace(music=self.music, tracks=self.lib.tracks)
        for slug in ('all', 'fixture-channel'):
            with self.subTest(slug=slug):
                with self.held_catalog():
                    def busy():
                        with self.assertRaises(PlaybackWorkBusy):
                            Library.collection_ids(library, slug)
                    self.before_release(busy)
                self.assertTrue(Library.collection_ids(library, slug))
