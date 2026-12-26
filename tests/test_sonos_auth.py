"""Real account/session tests for household-bound Sonos browser authentication."""
from unittest.mock import patch
from concurrent.futures import ThreadPoolExecutor
import tempfile
from app.accounts import Accounts
from urllib.parse import parse_qs, urlsplit
from app.alexa_auth import OAuthError
from app.native_auth import NativeSessions
from app.sonos_auth import SonosAuth, SonosAuthError, ACCESS_SECONDS, LINK_SECONDS, LINK_EXPIRES
from test_alexa import Fixture, CONFIG


class SonosFixture(Fixture):
    def setUp(self):
        super().setUp()
        self.sonos = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        self.household = 'Sonos_private-household-one'
        self.link = self.sonos.begin(self.household)

    def connect(self):
        self.sonos.approve(self.link['linkCode'], self.web)
        return self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)


class SonosAuthenticationTests(SonosFixture):
    def test_concurrent_refresh_lost_reply_and_window_boundary_preserve_identity(self):
        issued = self.connect()
        original = self.sonos.identity(issued['authToken'], self.household)
        self.clock += ACCESS_SECONDS + 1
        # Several controllers/players can retry a refresh whose reply was lost.
        with ThreadPoolExecutor(max_workers=8) as workers:
            replies = list(workers.map(lambda _: self.sonos.refresh(
                issued['privateKey'], self.household), range(16)))
        self.assertTrue(all(reply == replies[0] for reply in replies))
        self.clock = (self.clock // 1800 + 1) * 1800
        later = self.sonos.refresh(issued['privateKey'], self.household)
        for reply in (replies[0], later):
            self.assertEqual(self.sonos.identity(reply['authToken'], self.household), original)
            self.assertEqual(reply['userInfo'], issued['userInfo'])
            self.assertEqual(reply['privateKey'], issued['privateKey'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_families').fetchone()[0], 1)

    def test_database_reopen_and_unrelated_login_cleanup_retain_link(self):
        issued = self.connect()
        original = self.sonos.identity(issued['authToken'], self.household)
        self.a.db.execute('DELETE FROM sessions WHERE digest=?', (self.a.digest(self.web),))
        self.a.db.close()
        reopened = Accounts(self.directory.name)
        self.addCleanup(reopened.db.close)
        self.clock += 401 * 86400
        with patch('app.accounts.time.time', return_value=self.clock):
            reopened.login('bobby', 'correct horse battery staple')
        restarted = SonosAuth(reopened, CONFIG['origin'], now=lambda: self.clock)
        fresh = restarted.refresh(issued['privateKey'], self.household)
        self.assertEqual(restarted.identity(fresh['authToken'], self.household), original)
        self.assertEqual(fresh['userInfo'], issued['userInfo'])
        with tempfile.TemporaryDirectory() as directory:
            unrelated = Accounts(directory)
            try:
                other = SonosAuth(unrelated, CONFIG['origin'], now=lambda: self.clock)
                with self.assertRaises(SonosAuthError):
                    other.refresh(issued['privateKey'], self.household)
                with self.assertRaises(SonosAuthError):
                    other.bearer_identity(fresh['authToken'])
            finally:
                unrelated.db.close()

    def test_account_freeze_unfreeze_and_password_reset_do_not_restore_links(self):
        issued = self.connect()
        self.a.manage_user(self.other, {'id': self.uid, 'action': 'freeze'})
        self.a.manage_user(self.other, {'id': self.uid, 'action': 'unfreeze'})
        restarted = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        with self.assertRaises(SonosAuthError):
            restarted.refresh(issued['privateKey'], self.household)
        self.web = self.a.login('alice', 'correct horse battery staple')
        self.link = self.sonos.begin(self.household)
        replacement = self.connect()
        self.a.enable_recovery('alice')
        self.a.finish_recovery(self.a.claim_recovery(), 'another correct horse battery staple')
        restarted = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        for credentials in (issued, replacement):
            with self.assertRaises(SonosAuthError):
                restarted.refresh(credentials['privateKey'], self.household)
            with self.assertRaises(SonosAuthError):
                restarted.bearer_identity(credentials['authToken'])

    def test_browser_never_receives_device_proof_and_pending_poll_has_retry_fault(self):
        query = parse_qs(urlsplit(self.link['regUrl']).query)
        self.assertEqual(query, {'code': [self.link['linkCode']]})
        self.assertEqual(len(self.link['linkCode']), 32)
        self.assertEqual(len(self.link['linkDeviceId']), 43)
        self.assertFalse(self.link['showLinkCode'])
        with self.assertRaises(SonosAuthError) as caught:
            self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)
        self.assertEqual(caught.exception.code, 'NOT_LINKED_RETRY')

    def test_existing_long_link_codes_work_until_their_original_expiration(self):
        code, device = 'c' * 43, 'd' * 43
        self.a.db.execute('INSERT INTO sonos_links(digest,device,household,expires) VALUES(?,?,?,?)',
            (self.a.digest(code), self.a.digest(device), self.a.digest(self.household), int(self.clock) + LINK_SECONDS))
        self.sonos.approve(code, self.web)
        issued = self.sonos.poll(code, device, self.household)
        self.assertEqual(self.sonos.identity(issued['authToken'], self.household)['id'], self.uid)
        self.clock += LINK_SECONDS + 1
        with self.assertRaises(SonosAuthError):
            self.sonos.poll(code, device, self.household)
        for invalid in ('c' * 31, 'c' * 33, 'c' * 44, 'c' * 31 + '/'):
            with self.assertRaises(SonosAuthError):
                self.sonos.pending(invalid)

    def test_issuing_and_retrying_one_link_creates_one_revocable_household_session(self):
        issued = self.connect()
        repeated = self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)
        self.assertEqual(issued, repeated)
        user = self.sonos.identity(issued['authToken'], self.household)
        self.assertEqual(user['id'], self.uid)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_families').fetchone()[0], 1)
        self.assertEqual(NativeSessions(self.a).sessions(self.uid)['items'][0]['device_name'], 'Sonos')
        with self.assertRaises(OAuthError):
            self.auth.identity(issued['authToken'])
        self.assertNotEqual(issued['userInfo']['userIdHashCode'], str(self.uid))

    def test_household_device_and_account_substitution_are_rejected(self):
        issued = self.connect()
        for code, device, home in [(self.link['linkCode'], 'x' * 43, self.household),
                                    (self.link['linkCode'], self.link['linkDeviceId'], 'another-household')]:
            with self.assertRaises(SonosAuthError):
                self.sonos.poll(code, device, home)
        with self.assertRaises(SonosAuthError):
            self.sonos.identity(issued['authToken'], 'another-household')
        with self.assertRaises(SonosAuthError):
            self.sonos.refresh(issued['privateKey'], 'another-household')
        with self.assertRaises(SonosAuthError):
            self.sonos.approve(self.link['linkCode'], self.a.login('bobby', 'correct horse battery staple'))

    def test_link_expiry_and_browser_logout_prevent_issuance(self):
        self.clock += LINK_SECONDS + 1
        with self.assertRaises(SonosAuthError) as caught:
            self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)
        self.assertEqual(caught.exception.code, 'NOT_LINKED_FAILURE')
        self.link = self.sonos.begin(self.household)
        self.sonos.approve(self.link['linkCode'], self.web)
        self.a.db.execute('DELETE FROM sessions WHERE digest=?', (self.a.digest(self.web),))
        with self.assertRaises(SonosAuthError):
            self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)

    def test_expired_access_refreshes_without_invalidating_another_household_player(self):
        issued = self.connect()
        original = self.sonos.identity(issued['authToken'], self.household)
        self.clock += ACCESS_SECONDS + 1
        with self.assertRaises(SonosAuthError) as caught:
            self.sonos.identity(issued['authToken'], self.household)
        self.assertEqual(caught.exception.code, 'AuthTokenExpired')
        fresh = self.sonos.refresh(issued['privateKey'], self.household)
        self.assertEqual(fresh, self.sonos.refresh(issued['privateKey'], self.household))
        self.assertEqual(self.sonos.identity(fresh['authToken'], self.household)['id'], self.uid)
        self.clock += ACCESS_SECONDS
        newer = self.sonos.refresh(issued['privateKey'], self.household)
        self.assertNotEqual(newer['authToken'], fresh['authToken'])
        self.assertEqual(self.sonos.identity(newer['authToken'], self.household), original)
        self.assertEqual(newer['userInfo'], issued['userInfo'])
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_families').fetchone()[0], 1)

    def test_expired_bearer_is_refreshable_but_invalid_bearer_is_unauthorized(self):
        issued = self.connect()
        self.assertEqual(self.sonos.bearer_identity(issued['authToken'])['id'], self.uid)
        self.clock += ACCESS_SECONDS + 1
        with self.assertRaises(SonosAuthError) as caught:
            self.sonos.bearer_identity(issued['authToken'])
        self.assertEqual(caught.exception.code, 'AuthTokenExpired')
        with self.assertRaises(SonosAuthError) as caught:
            self.sonos.bearer_identity('x' * 43)
        self.assertEqual(caught.exception.code, 'LoginUnauthorized')

    def test_revocation_cannot_be_undone_by_link_polling_or_refresh(self):
        issued = self.connect()
        user = self.sonos.identity(issued['authToken'], self.household)
        NativeSessions(self.a).revoke(self.uid, user['family'])
        for action in (lambda: self.sonos.identity(issued['authToken'], self.household),
                       lambda: self.sonos.refresh(issued['privateKey'], self.household),
                       lambda: self.sonos.poll(self.link['linkCode'], self.link['linkDeviceId'], self.household)):
            with self.assertRaises(SonosAuthError):
                action()

    def test_link_survives_years_without_browser_login_or_activity(self):
        issued = self.connect()
        original = self.sonos.identity(issued['authToken'], self.household)
        for days in (400, 800):
            self.clock += days * 86400
            # Account login runs generic expiry cleanup. It must preserve the
            # Sonos anchor even when the approving browser is long expired.
            with patch('app.accounts.time.time', return_value=self.clock):
                self.a.login('bobby', 'correct horse battery staple')
            self.assertIsNone(self.a.db.execute('SELECT 1 FROM sessions WHERE digest=?',
                              (self.a.digest(self.web),)).fetchone())
            restarted = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
            fresh = restarted.refresh(issued['privateKey'], self.household)
            self.assertEqual(fresh['privateKey'], issued['privateKey'])
            self.assertEqual(restarted.identity(fresh['authToken'], self.household), original)
            self.assertEqual(fresh['userInfo'], issued['userInfo'])
        NativeSessions(self.a).revoke(self.uid, original['family'])
        with self.assertRaises(SonosAuthError):
            restarted.refresh(issued['privateKey'], self.household)

    def test_existing_live_links_migrate_but_expired_links_do_not_revive(self):
        issued = self.connect()
        family = self.sonos.identity(issued['authToken'], self.household)['family']
        anchor = self.a.digest(issued['privateKey'])
        for table, column in (('native_families', 'id'), ('sessions', 'digest')):
            value = family if table == 'native_families' else anchor
            self.a.db.execute('UPDATE ' + table + ' SET expires=? WHERE ' + column + '=?',
                              (self.clock + 30 * 86400, value))
        SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        self.assertEqual(self.a.db.execute('SELECT expires FROM sessions WHERE digest=?',
                         (anchor,)).fetchone()[0], LINK_EXPIRES)
        self.a.db.execute('UPDATE sessions SET expires=? WHERE digest=?', (self.clock - 1, anchor))
        restarted = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        with self.assertRaises(SonosAuthError):
            restarted.refresh(issued['privateKey'], self.household)
        self.assertEqual(self.a.db.execute('SELECT expires FROM sessions WHERE digest=?',
                         (anchor,)).fetchone()[0], self.clock - 1)

    def test_security_actions_still_revoke_long_lived_links(self):
        issued = self.connect()
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(SonosAuthError):
            self.sonos.refresh(issued['privateKey'], self.household)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        self.a.db.execute('DELETE FROM sessions WHERE user_id=?', (self.uid,))
        restarted = SonosAuth(self.a, CONFIG['origin'], now=lambda: self.clock)
        with self.assertRaises(SonosAuthError):
            restarted.refresh(issued['privateKey'], self.household)
