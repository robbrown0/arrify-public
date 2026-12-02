"""Regression tests for legacy APNs authorization leases and token rotation races."""
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch
from app.native_auth import NativeError
from tests import test_live_activity


class LegacyActivityLifecycleTests(unittest.TestCase):
    setUp = test_live_activity.LiveActivityTests.setUp
    verify = test_live_activity.LiveActivityTests.verify
    register = test_live_activity.LiveActivityTests.register

    def raw_register(self, token='a'*64):
        return self.service.dispatch(self.uid, self.login['access_token'], dict(
            action='register', activity_id='first', token=token, owner_device_id='player'))

    def row(self):
        return self.a.db.execute('SELECT * FROM live_activities WHERE activity=?', ('first',)).fetchone()

    def test_registration_requires_fresh_family_bound_lan_verification(self):
        with self.assertRaises(NativeError) as error:
            self.raw_register()
        self.assertEqual(error.exception.status, 403)
        self.verify()
        self.a.db.execute('UPDATE live_activity_presence SET verified_until=?', (int(time.time())-1,))
        with self.assertRaises(NativeError): self.raw_register()
        self.assertIsNone(self.row())

    def test_family_verification_cannot_be_reused_by_another_signed_in_device(self):
        self.verify()
        other = self.auth.login({'username':'listener','password':'long-test-password','device_name':'Another controller'})
        with self.assertRaises(NativeError) as error:
            self.service.dispatch(self.uid, other['access_token'], dict(action='register',activity_id='second',token='b'*64,owner_device_id='player'))
        self.assertEqual(error.exception.status, 403)

    def test_same_push_token_cannot_be_reassigned_to_another_activity(self):
        self.register()
        with self.assertRaises(NativeError) as error:
            self.service.dispatch(self.uid, self.login['access_token'], dict(action='register',activity_id='second',token='a'*64,owner_device_id='player'))
        self.assertEqual(error.exception.status, 409)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM live_activities').fetchone()[0], 1)

    def test_verify_renews_only_matching_owner_epoch(self):
        self.register()
        self.a.db.execute('UPDATE live_activities SET verified_until=1')
        self.verify()
        self.assertGreater(self.row()['verified_until'], int(time.time()))
        self.state['listening']['epoch'] += 1
        self.verify()
        with self.assertRaises(NativeError): self.raw_register()
        self.service.tick()
        self.assertEqual(self.calls[-1][1]['aps']['event'], 'end')
        self.assertIsNone(self.row())

    def test_expired_lan_lease_ends_without_new_metadata(self):
        self.register()
        self.a.db.execute('UPDATE live_activities SET verified_until=?', (int(time.time())-1,))
        self.state['track']['title'] = 'New private title after network departure'
        self.service.tick()
        aps = self.calls[-1][1]['aps']
        self.assertEqual(aps['event'], 'end')
        self.assertNotEqual(aps['content-state']['title'], self.state['track']['title'])
        self.assertLessEqual(aps['stale-date'], int(time.time()))
        self.assertIsNone(self.row())

    def test_push_staleness_cannot_outlive_verified_lease(self):
        self.register()
        deadline = int(time.time()) + 12
        self.a.db.execute('UPDATE live_activities SET verified_until=?', (deadline,))
        self.service.tick()
        self.assertEqual(self.calls[-1][1]['aps']['stale-date'], deadline)

    def test_seven_hour_expiry_sends_end_instead_of_silently_dropping(self):
        self.register()
        self.a.db.execute('UPDATE live_activities SET expires=?', (int(time.time())-1,))
        self.service.tick()
        self.assertEqual(self.calls[-1][1]['aps']['event'], 'end')
        self.assertIsNone(self.row())

    def test_rotated_token_gets_update_even_when_content_unchanged(self):
        self.register(); self.service.tick()
        self.raw_register('b'*64); self.service.tick()
        self.assertEqual([call[0] for call in self.calls], ['a'*64, 'b'*64])

    def test_old_token_response_cannot_delete_or_cache_rotated_subscription(self):
        self.register()
        for code, reason in ((410, 'Unregistered'), (200, '')):
            with self.subTest(code=code):
                self.raw_register('a'*64)
                self.service.sent.clear()
                def rotating_send(*args):
                    self.raw_register('b'*64)
                    return code, reason
                self.service.sender = SimpleNamespace(send=rotating_send)
                self.service.tick()
                self.assertEqual(self.row()['token'], 'b'*64)
                self.assertFalse(self.service.sent)
                self.service.sender = SimpleNamespace(send=lambda *args:self.calls.append(args) or (200,''))
                self.service.tick()
                self.assertEqual(self.calls[-1][0], 'b'*64)

    def test_owner_reacquisition_does_not_authorize_old_activity_controls(self):
        self.register()
        self.state['listening'].update(epoch=4, revision=7)
        with patch.object(self.service.local_presence, 'consume', return_value=True) as consume:
            with self.assertRaises(NativeError):
                self.service.dispatch(self.uid, self.login['access_token'], dict(action='control',activity_id='first',
                    command='next',owner_device_id='player',owner_epoch=4,nonce='n',proof='p'))
            consume.assert_not_called()

    def test_migrated_legacy_rows_default_to_expired_network_authorization(self):
        self.a.db.execute('''INSERT INTO live_activities(family,activity,token,owner,expires)
            VALUES(?,?,?,?,?)''', (self.login['session_id'], 'old', 'a'*64, 'player', int(time.time())+1000))
        self.service.tick()
        self.assertEqual(self.calls[-1][1]['aps']['event'], 'end')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM live_activities').fetchone()[0], 0)
