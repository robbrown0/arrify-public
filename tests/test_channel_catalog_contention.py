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
    def setUp(self):
        fixtures.NativeChannelCacheTests.setUp(self)
        # Match the app's source-based Play path, whose browse metadata used to
        # wait on this writer lock before required channel selection even ran.
        def collections():
            with self.music.lock:
                return [dict(self.music.playlist_definitions[0], tracks=80)]
        self.lib.collections = collections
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

    def test_empty_tail_next_uses_committed_membership_and_advances_once(self):
        self.tail([])
        events = ListeningEvents()
        self.s.listening.events = events
        before = self.saved()
        with self.held_catalog():
            status, body, _ = self.before_release(lambda: self.native('next', transition_id='demanded-once'))
            self.assertEqual(status, 200)
            self.assertNotEqual(body['current_track_id'], 1)
            self.assertEqual(body['upcoming_track_ids'], [])
            after = self.saved()
            self.assertEqual(after['history'], before['history'] + [before['current']])
            self.assertEqual(events.version(1), 1)
            self.assertEqual(self.before_release(lambda: self.native(
                'next', transition_id='demanded-once'))[0], 200)
            self.assertEqual(self.saved(), after)

    def test_initial_channel_play_reads_committed_membership_during_publication(self):
        with self.held_catalog():
            self.music.db.execute('BEGIN IMMEDIATE')
            try:
                # Unpublished replacement must neither block Play nor leak into it.
                self.music.db.execute('DELETE FROM playlist_tracks WHERE track_id<>80')
                self.music.db.execute('UPDATE tracks SET available=0 WHERE id=2')
                status, body, _ = self.before_release(lambda: self.native(
                    'play', channel='fixture-channel', track_id=2))
                self.assertEqual(status, 200)
                self.assertEqual(body['current_track_id'], 2)
                self.assertEqual(self.saved()['channel'], 'fixture-channel')
                self.assertEqual(body['upcoming_track_ids'], [], 'Optional rotation remains deferred')
                status, body, _ = self.before_release(lambda: self.native(
                    'play', channel='fixture-channel'))
                self.assertEqual(status, 200)
                self.assertIn(body['current_track_id'], range(1, 81))
                self.music.db.execute('COMMIT')
                # Read the new committed view even while the Python writer lock
                # remains held. A permanent stale candidate cache is insufficient.
                status, body, _ = self.before_release(lambda: self.native(
                    'play', channel='fixture-channel'))
                self.assertEqual(status, 200)
                self.assertEqual(body['current_track_id'], 80)
            finally:
                if self.music.db.in_transaction:
                    self.music.db.execute('ROLLBACK')

    def test_app_channel_source_plays_without_waiting_for_browse_metadata(self):
        for extra in ({}, {'track_id': 2}):
            with self.subTest(extra=extra), self.held_catalog():
                self.music.db.execute('BEGIN IMMEDIATE')
                try:
                    self.music.db.execute('DELETE FROM playlist_tracks WHERE track_id<>80')
                    status, body, _ = self.before_release(lambda: self.native('play',
                        source={'kind': 'channels', 'id': 'fixture-channel'}, **extra))
                    self.assertEqual(status, 200)
                    if extra:
                        self.assertEqual(body['current_track_id'], 2)
                    else:
                        self.assertIn(body['current_track_id'], range(1, 81))
                    self.assertEqual(body['context'], {
                        'kind': 'channels', 'id': 'fixture-channel', 'name': 'Fixture channel'})
                finally:
                    if self.music.db.in_transaction:
                        self.music.db.execute('ROLLBACK')

    def test_app_channel_source_validation_remains_atomic_during_publication(self):
        self.lib.tracks[81] = {'id': 81, 'title': 'Fixture', 'artist': '', 'album': ''}
        self.music.playlist_definitions.append({'slug': 'ordinary', 'name': 'Playlist', 'section': 'playlists'})
        for extra, status_expected in (({'track_id': 81}, 409), ({'track_id': True}, 409),
                                      ({'shuffle': 1}, 400),
                                      ({'source': {'kind': 'channels', 'id': 'missing'}}, 404),
                                      ({'source': {'kind': 'channels', 'id': 'ordinary'}}, 404)):
            with self.subTest(extra=extra), self.held_catalog():
                before = self.persisted()
                data = {'source': {'kind': 'channels', 'id': 'fixture-channel'}, **extra}
                status, _, _ = self.before_release(lambda: self.native('play', **data))
                self.assertEqual(status, status_expected)
                self.assertEqual(self.persisted(), before)
        with self.held_catalog():
            self.music.db.execute('DELETE FROM playlist_tracks')
            before = self.persisted()
            status, _, _ = self.before_release(lambda: self.native('play',
                source={'kind': 'channels', 'id': 'fixture-channel'}))
            self.assertEqual(status, 409)
            self.assertEqual(self.persisted(), before)

    def test_invalid_channel_member_during_publication_cannot_change_playback(self):
        self.lib.tracks[81] = {'id': 81, 'title': 'Fixture', 'artist': '', 'album': ''}
        with self.held_catalog():
            self.music.db.execute('BEGIN IMMEDIATE')
            try:
                self.music.db.execute("INSERT INTO playlist_tracks VALUES ('fixture-channel',81,81)")
                self.music.db.execute('INSERT INTO tracks VALUES (81,1)')
                before = self.persisted()
                events = ListeningEvents()
                self.s.listening.events = events
                status, _, _ = self.before_release(lambda: self.native(
                    'play', channel='fixture-channel', track_id=81))
                self.assertEqual(status, 400)
                self.assertEqual(self.persisted(), before)
                self.assertEqual(events.version(1), 0)
            finally:
                self.music.db.execute('ROLLBACK')

    def test_channel_play_during_publication_preserves_revision_and_owner_fences(self):
        for extra in ({'expected_revision': -1}, {'device_id': 'b' * 32, 'automatic': True}):
            with self.subTest(extra=extra), self.held_catalog():
                before = self.persisted()
                events = ListeningEvents()
                self.s.listening.events = events
                status, _, _ = self.before_release(lambda: self.native(
                    'play', channel='fixture-channel', **extra))
                self.assertEqual(status, 409)
                self.assertEqual(self.persisted(), before)
                self.assertEqual(events.version(1), 0)

    def test_committed_unavailable_member_cannot_replace_current_playback(self):
        with self.held_catalog():
            self.music.db.execute('UPDATE tracks SET available=0 WHERE id=2')
            before = self.persisted()
            status, _, _ = self.before_release(lambda: self.native(
                'play', channel='fixture-channel', track_id=2))
            self.assertEqual(status, 400)
            self.assertEqual(self.persisted(), before)

    def test_actual_sqlite_read_lock_defers_without_mutation_then_recovers(self):
        # WAL normally permits readers during publication. Exercise a real read
        # lock too, so the bounded fallback is not mistaken for unlimited waits.
        self.music.db.execute('PRAGMA journal_mode=DELETE')
        self.tail([])
        with self.held_catalog():
            self.music.db.execute('BEGIN EXCLUSIVE')
            try:
                before = self.persisted()
                events = ListeningEvents()
                self.s.listening.events = events
                for action, extra in (('play', {'channel': 'fixture-channel'}),
                                      ('play', {'source': {'kind': 'channels', 'id': 'fixture-channel'}}),
                                      ('next', {'transition_id': 'busy-next'})):
                    status, body, headers = self.before_release(lambda: self.native(action, **extra))
                    self.assertEqual(status, 503)
                    self.assertEqual(body['error']['code'], 'playback_priority')
                    self.assertEqual(headers['Retry-After'], '1')
                    self.assertEqual(self.persisted(), before)
                    self.assertEqual(events.version(1), 0)
            finally:
                self.music.db.execute('ROLLBACK')
            self.music.db.execute('PRAGMA journal_mode=WAL')
            self.assertEqual(self.before_release(lambda: self.native(
                'play', channel='fixture-channel'))[0], 200)

    def test_demanded_next_preserves_expected_successor_fence(self):
        self.tail([])
        with self.held_catalog():
            before = self.persisted()
            status, _, _ = self.before_release(lambda: self.native(
                'next', transition_id='stale-successor', expected_next=None))
            self.assertEqual(status, 409)
            self.assertEqual(self.persisted(), before)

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

    def test_required_collection_membership_completes_before_writer_releases(self):
        self.music.dynamic_playlists = {'all': 'all'}
        self.music.playlist_definitions.append({'slug': 'all', 'section': 'playlists'})
        library = SimpleNamespace(music=self.music, tracks=self.lib.tracks,
                                  index_lock=threading.RLock())
        for slug in ('all', 'fixture-channel'):
            with self.subTest(slug=slug):
                expected = Library.collection_ids(library, slug)
                with self.held_catalog():
                    def select():
                        # Both policies are safe: retry before mutation, or use
                        # a committed snapshot independent of the writer lock.
                        try:
                            return Library.collection_ids(library, slug)
                        except PlaybackWorkBusy:
                            return None
                    selected = self.before_release(select)
                    if selected is not None:
                        self.assertEqual(selected, expected)
                self.assertEqual(Library.collection_ids(library, slug), expected)

    def test_required_membership_never_exposes_uncommitted_availability(self):
        import sqlite3
        self.music.dynamic_playlists = {}
        library = SimpleNamespace(music=self.music, tracks=self.lib.tracks,
                                  index_lock=threading.RLock())
        expected = Library.collection_ids(library, 'fixture-channel')
        self.assertTrue(expected)
        writer = sqlite3.connect(self.music.database_path, isolation_level=None)
        try:
            writer.execute('BEGIN IMMEDIATE')
            writer.execute('UPDATE tracks SET available=0 WHERE id=?', (expected[0],))
            with self.held_catalog():
                def select():
                    try:
                        return Library.collection_ids(library, 'fixture-channel')
                    except PlaybackWorkBusy:
                        return None
                selected = self.before_release(select)
                if selected is not None:
                    self.assertEqual(selected, expected)
        finally:
            writer.execute('ROLLBACK')
            writer.close()
        self.assertEqual(Library.collection_ids(library, 'fixture-channel'), expected)
