"""A receiver may reuse its playback ID after a station queue expires."""
from app.speaker_queues import QUEUE_SECONDS
from test_sonos_radio import SonosRadioFixture


class SonosRadioExpirationTests(SonosRadioFixture):
    def start(self, queue):
        context = self.radio.context(self.user, queue, {}, wait_for_start=True)
        return self.radio.window(self.user, queue, {
            'reason': 'load', 'isExplicit': 'true',
            'contextVersion': context['contextVersion'], 'upcomingWindowSize': '1'})

    def test_same_receiver_playback_id_starts_again_after_queue_expiration(self):
        old = self.radio.session(self.user, self.container, 'persistent-receiver-id')
        previous = self.start(old)
        self.clock += QUEUE_SECONDS + 1
        replacement = self.radio.session(self.user, self.container, 'persistent-receiver-id')
        self.assertNotEqual(replacement, old)
        restarted = self.start(replacement)
        self.assertTrue(restarted['items'])
        self.assertNotEqual(restarted['items'][0]['id'], previous['items'][0]['id'])
        self.assertEqual(self.radio.session(self.user, self.container, 'persistent-receiver-id'), replacement)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertTrue(self.sonos.family_valid(self.user['id'], self.user['family']))

    def test_late_usage_report_cannot_recreate_an_expired_queue(self):
        old = self.radio.session(self.user, self.container, 'late-report')
        self.start(old)
        self.clock += QUEUE_SECONDS
        before = list(self.a.db.execute('SELECT id,expires FROM speaker_queues'))
        with self.assertRaises(LookupError):
            self.radio.session(self.user, self.container, 'late-report', create=False)
        self.assertEqual(list(self.a.db.execute('SELECT id,expires FROM speaker_queues')), before)

    def test_recovering_one_room_preserves_another_unexpired_station_queue(self):
        old = self.radio.session(self.user, self.container, 'living-room')
        self.start(old)
        self.clock += QUEUE_SECONDS // 2
        active = self.radio.session(self.user, self.container, 'office')
        before = self.start(active)
        self.clock += QUEUE_SECONDS // 2 + 1
        replacement = self.radio.session(self.user, self.container, 'living-room')
        self.assertNotEqual(old, replacement)
        self.start(replacement)
        self.assertEqual(self.radio.session(self.user, self.container, 'office'), active)
        self.assertEqual(self.radio.window(self.user, active, {'upcomingWindowSize': '1'})['items'], before['items'])

    def test_expiration_recovery_does_not_reauthorize_a_revoked_family(self):
        self.radio.session(self.user, self.container, 'revoked')
        self.clock += QUEUE_SECONDS + 1
        self.a.db.execute('DELETE FROM native_families WHERE id=?', (self.user['family'],))
        with self.assertRaises(PermissionError):
            self.radio.session(self.user, self.container, 'revoked')
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_radio_sessions').fetchone()[0], 0)
