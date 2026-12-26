"""Sonos retries/seek links retain identity and honor account revocation."""
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit
from app.native_auth import NativeSessions
from app.sonos_media import SonosMedia, MEDIA_SECONDS
from test_sonos_auth import SonosFixture


class SonosMediaTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.credentials = self.connect()
        self.user = self.sonos.identity(self.credentials['authToken'], self.household)
        self.media = SonosMedia(self.s, self.sonos)

    @staticmethod
    def token(url):
        return parse_qs(urlsplit(url).query)['grant'][0]

    def test_seek_and_coordinator_retries_keep_uri_across_restart_without_false_history(self):
        first = self.media.media_url(self.user, 1, 'audio', 'playback-session-one')
        self.clock += 100
        restarted = SonosMedia(self.s, self.sonos)
        self.assertEqual(first, restarted.media_url(self.user, 1, 'audio', 'playback-session-one'))
        self.assertNotEqual(first, restarted.media_url(self.user, 1, 'audio', 'playback-session-two'))
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.media.stream_identity(self.token(first), 1, 'audio'), self.user)

    def test_media_roles_tracks_protocols_and_families_are_separate(self):
        url = self.media.media_url(self.user, 1, 'audio', 'playback-one')
        token = self.token(url)
        for tid, role in [(2, 'audio'), (1, 'artwork')]:
            with self.assertRaises(PermissionError):
                self.media.stream_identity(token, tid, role)
        with self.assertRaises(PermissionError):
            self.playback.stream_identity(token, 1, 'audio')
        other_link = self.sonos.begin(self.household)
        self.sonos.approve(other_link['linkCode'], self.web)
        other = self.sonos.poll(other_link['linkCode'], other_link['linkDeviceId'], self.household)
        other_user = self.sonos.identity(other['authToken'], self.household)
        self.assertNotEqual(url, self.media.media_url(other_user, 1, 'audio', 'playback-one'))

    def test_expiry_frozen_account_and_explicit_revoke_are_enforced(self):
        token = self.token(self.media.media_url(self.user, 1, 'audio', 'playback-one'))
        self.clock += MEDIA_SECONDS + 1
        with self.assertRaises(PermissionError):
            self.media.stream_identity(token, 1, 'audio')
        self.media.stream_identity(token, 1, 'audio', check_expiry=False)
        self.a.db.execute('UPDATE users SET frozen=1 WHERE id=?', (self.uid,))
        with self.assertRaises(PermissionError):
            self.media.stream_identity(token, 1, 'audio', check_expiry=False)
        self.a.db.execute('UPDATE users SET frozen=0 WHERE id=?', (self.uid,))
        NativeSessions(self.a).revoke(self.uid, self.user['family'])
        with self.assertRaises(PermissionError):
            self.media.stream_identity(token, 1, 'audio', check_expiry=False)

    def test_playback_metadata_reads_known_duration_without_probing_every_browse_item(self):
        calls = []
        self.library.technical = lambda tid: calls.append(tid) or {'duration': 209.3}
        self.assertNotIn('duration', self.media.metadata(1))
        self.assertEqual(calls, [])
        self.assertEqual(self.media.metadata(1, technical=True)['duration'], 209)
        self.assertEqual(calls, [1])
        self.library.tracks[1]['duration'] = 30
        self.assertEqual(self.media.metadata(1, technical=True)['duration'], 30)
        self.assertEqual(calls, [1])

    def test_authenticated_retry_renews_expiry_without_changing_the_media_uri(self):
        first = self.media.media_url(self.user, 1, 'audio', 'long-playback')
        self.clock += MEDIA_SECONDS - 5
        self.assertEqual(first, self.media.media_url(self.user, 1, 'audio', 'long-playback'))
        self.clock += 10
        self.assertEqual(self.media.stream_identity(self.token(first), 1, 'audio'), self.user)
        self.clock += MEDIA_SECONDS
        with self.assertRaises(PermissionError):
            self.media.stream_identity(self.token(first), 1, 'audio')
        self.assertEqual(first, self.media.media_url(self.user, 1, 'audio', 'long-playback'))
        self.assertEqual(self.media.stream_identity(self.token(first), 1, 'audio'), self.user)
