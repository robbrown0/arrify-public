"""Delayed usage receipts stay separate from current listening and control."""
from app.sonos_service import SonosService
from test_sonos_auth import SonosFixture


class SonosReportingTests(SonosFixture):
    def setUp(self):
        super().setUp()
        self.service = SonosService(self.s, 'https://music.example.com', now=lambda: self.clock)
        self.credentials = self.connect()
        self.user = self.sonos.identity(self.credentials['authToken'], self.household)
        self.report = {'items': [{'objectId': self.service.object_id('track', 1),
            'type': 'update', 'durationPlayedMillis': 10000}]}

    def test_delayed_duplicate_reports_do_not_create_live_playback_or_listening_history(self):
        for _ in range(2):
            self.service.reporting.receive(self.user, 'stable-native-playback', self.report)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_track_reports').fetchone()[0], 1)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM history').fetchone()[0], 0)
        self.assertEqual(self.a.db.execute('SELECT count(*) FROM speaker_queues').fetchone()[0], 0)

    def test_final_cumulative_report_is_not_reduced_by_delayed_updates(self):
        item = self.report['items'][0]
        item['reportId'] = 'single-track-playback'
        self.service.reporting.receive(self.user, 'playback', self.report)
        item.update(type='final', durationPlayedMillis=25000)
        self.service.reporting.receive(self.user, 'playback', self.report)
        item.update(type='update', durationPlayedMillis=5000)
        self.service.reporting.receive(self.user, 'playback', self.report)
        self.assertEqual(tuple(self.a.db.execute('SELECT kind,played_ms FROM sonos_track_reports').fetchone()),
                         ('final', 25000))

    def test_invalid_reports_and_cross_server_objects_fail_atomically(self):
        for change in ({'durationPlayedMillis': -1}, {'type': 'playing'}, {'objectId': 'other-server:track:MQ'}):
            item = {**self.report['items'][0], **change}
            with self.assertRaises((ValueError, LookupError)):
                self.service.reporting.receive(self.user, 'playback', {'items': [self.report['items'][0], item]})
            self.assertEqual(self.a.db.execute('SELECT count(*) FROM sonos_track_reports').fetchone()[0], 0)
