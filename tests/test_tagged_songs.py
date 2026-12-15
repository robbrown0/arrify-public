import json
import tempfile
import time
import unittest
import uuid
from types import SimpleNamespace
from app.accounts import Accounts
from app.native_auth import NativeError, NativeSessions
from app.native_http import dispatch
from app import tagged_songs


class TaggedSongsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.accounts = Accounts(self.tmp.name)
        self.device = str(uuid.uuid4()); self.sequence = 0
        for name in ('listener', 'other'):
            self.accounts.register(name, 'long-test-password', name + '@example.invalid')
            self.accounts.approve(name)
        self.uid = self.accounts.db.execute("SELECT id FROM users WHERE username='listener'").fetchone()[0]
        self.other = self.accounts.db.execute("SELECT id FROM users WHERE username='other'").fetchone()[0]

    def tearDown(self):
        self.accounts.db.close(); self.tmp.cleanup()

    def mutation(self, kind='upsert', identifier='12345', **changes):
        self.sequence += 1
        song = {'shazam_id': identifier, 'title': 'First Light', 'artist': 'Arrify Studio', 'discovered_at': time.time(),
                'apple_music_url': 'https://music.apple.com/us/song/12345'}
        return {'operation_id': str(uuid.uuid4()), 'sequence': self.sequence, 'kind': kind, 'shazam_id': identifier,
                **({'song': song} if kind != 'delete' else {}), **changes}

    def send(self, *changes, uid=None):
        return tagged_songs.synchronize(self.accounts, self.uid if uid is None else uid, {'device_id': self.device, 'mutations': list(changes)}, lambda: None)

    def test_two_devices_share_account_history_but_other_accounts_are_isolated(self):
        self.send(self.mutation())
        phone = tagged_songs.page(self.accounts, self.uid, '/tags')
        tablet = tagged_songs.page(self.accounts, self.uid, '/tags')
        self.assertEqual(phone, tablet)
        self.assertEqual(phone['entries'][0]['title'], 'First Light')
        self.assertEqual(tagged_songs.page(self.accounts, self.other, '/tags')['entries'], [])

    def test_ambiguous_retry_survives_restart_without_reapplying_over_a_later_delete(self):
        change = self.mutation(); first = self.send(change)
        self.send(self.mutation('delete'))
        self.accounts.db.close(); self.accounts = Accounts(self.tmp.name)
        self.assertEqual(self.send(change), first)
        self.assertEqual(tagged_songs.page(self.accounts, self.uid, '/tags')['entries'], [])
        altered = {**change, 'song': {**change['song'], 'title': 'Different'}}
        self.assertEqual(self.send(altered), first)
        self.assertEqual(tagged_songs.page(self.accounts, self.uid, '/tags')['entries'], [])

    def test_legacy_import_from_an_old_device_cannot_restore_a_deleted_tag(self):
        self.send(self.mutation('import')); self.send(self.mutation('delete'))
        self.send(self.mutation('import'))
        self.assertEqual(tagged_songs.page(self.accounts, self.uid, '/tags')['entries'], [])
        self.send(self.mutation())  # A new explicit identification can save it again.
        self.assertEqual(len(tagged_songs.page(self.accounts, self.uid, '/tags')['entries']), 1)

    def test_page_revision_rejects_a_mixture_of_before_and_after_other_device_edits(self):
        for index in range(51): self.send(self.mutation(identifier=str(1000 + index)))
        first = tagged_songs.page(self.accounts, self.uid, '/tags')
        self.assertEqual(first['next_offset'], 50); self.assertEqual(len(first['entries']), 50)
        tail = tagged_songs.page(self.accounts, self.uid, '/tags?offset=50&revision=' + str(first['revision']))
        self.assertEqual(len(tail['entries']), 1)
        self.send(self.mutation('delete', '1000'))
        with self.assertRaises(NativeError) as error:
            tagged_songs.page(self.accounts, self.uid, '/tags?offset=50&revision=' + str(first['revision']))
        self.assertEqual(error.exception.code, 'tagged_songs_changed')

    def test_invalid_or_audio_payload_rolls_back_the_entire_batch(self):
        valid = self.mutation()
        for bad in (self.mutation(signature='audio'), self.mutation(song={'title': 'missing'}),
                    self.mutation(song={**valid['song'], 'discovered_at': float('nan')}),
                    self.mutation(song={**valid['song'], 'apple_music_url': 'https://evil.invalid/music'})):
            with self.assertRaises(NativeError): self.send(valid, bad)
            self.assertEqual(tagged_songs.page(self.accounts, self.uid, '/tags')['entries'], [])

    def test_authentication_is_checked_inside_the_write_transaction(self):
        def revoked(): raise PermissionError('Revoked')
        with self.assertRaises(PermissionError):
            tagged_songs.synchronize(self.accounts, self.uid, {'device_id': self.device, 'mutations': [self.mutation()]}, revoked)
        self.assertEqual(tagged_songs.page(self.accounts, self.uid, '/tags')['entries'], [])

    def test_http_uses_the_bearer_account_and_never_an_incoming_user_id(self):
        auth = NativeSessions(self.accounts)
        session = auth.login({'username': 'listener', 'password': 'long-test-password', 'device_name': 'iPhone'})
        responses = []
        handler = SimpleNamespace(server=SimpleNamespace(accounts=self.accounts), path='/api/v1/native/tagged-songs',
            headers={}, client_address=('127.0.0.1', 1), token=lambda: (session['access_token'], 'native'),
            json=lambda value, status=200, extra=None: responses.append((status, value)))
        dispatch(handler, handler.path, {'device_id': self.device, 'mutations': [self.mutation()]})
        self.assertEqual(responses[-1][0], 200)
        dispatch(handler, handler.path, {'device_id': self.device, 'mutations': [self.mutation()], 'user_id': self.other})
        self.assertEqual(responses[-1][0], 400)
        handler.token = lambda: ('', 'native')
        dispatch(handler, handler.path)
        self.assertEqual(responses[-1][0], 401)
        self.assertEqual(tagged_songs.page(self.accounts, self.other, '/tags')['entries'], [])

    def test_account_deletion_erases_tags_and_receipts_and_late_writes_fail(self):
        self.send(self.mutation())
        self.accounts.delete_account('long-test-password', user_id=self.uid)
        for table in ('tagged_songs', 'tagged_song_state', 'tagged_song_devices'):
            self.assertEqual(self.accounts.db.execute('SELECT count(*) FROM ' + table + ' WHERE user_id=?', (self.uid,)).fetchone()[0], 0)
        with self.assertRaises(PermissionError): self.send(self.mutation())

    def test_unchanged_reads_and_old_retries_do_not_write_the_database(self):
        change = self.mutation(); self.send(change)
        before = self.accounts.db.total_changes
        tagged_songs.page(self.accounts, self.uid, '/tags'); self.send(change)
        self.assertEqual(self.accounts.db.total_changes, before)
