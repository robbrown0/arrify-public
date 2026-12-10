import unittest

from app.playback_work import PlaybackWorkBusy
from app.work_deferrals import WorkDeferralLog, endpoint_name


class WorkDeferralEvidenceTests(unittest.TestCase):
    def test_route_names_remove_identifiers_queries_and_untrusted_paths(self):
        for path, expected in [
            ('/api/v1/native/playback/manifest?token=secret', '/api/v1/native/playback/manifest'),
            ('/api/v1/audiobooks/stream/private-grant/7?token=secret', '/api/v1/audiobooks/stream/:grant/:part'),
            ('/api/v1/stream/123', '/api/v1/stream/:id'),
            ('/api/v1/artwork/123?grant=secret', '/api/v1/artwork/:id'),
            ('/api/v1/native/remote-media/extension', '/api/v1/native/remote-media/extension'),
            ('/api/v1/native/live-activity', '/api/v1/native/live-activity'),
            ('/api/v1/apple-music/token', '/api/v1/apple-music/token'),
            ('/untrusted/private\nlog-injection', 'other'),
        ]:
            with self.subTest(path=path): self.assertEqual(endpoint_name(path), expected)

    def test_timestamp_endpoint_reason_and_exact_limit_are_recorded(self):
        messages = []
        log = WorkDeferralLog(wall=lambda: 1796910141, emit=lambda fmt, *args: messages.append(fmt % args))
        log.record('GET', '/api/v1/stream/123?token=secret', 'background',
                   PlaybackWorkBusy('account_background', 10, 10))
        self.assertEqual(len(messages), 1)
        for field in ('at=2026-12-10T13:42:21.000+00:00', 'method=GET',
                      'endpoint=/api/v1/stream/:id', 'request_class=background',
                      'reason=account_background', 'active=10 limit=10', 'status=503 retry_after=1'):
            self.assertIn(field, messages[0])
        for private in ('123', 'secret', 'token='): self.assertNotIn(private, messages[0])

    def test_log_volume_is_bounded_and_suppression_is_reported(self):
        clock, messages = [0], []
        log = WorkDeferralLog(clock=lambda: clock[0], emit=lambda fmt, *args: messages.append(fmt % args))
        for _ in range(75): log.record('GET', '/api/v1/home', 'background', PlaybackWorkBusy())
        self.assertEqual(len(messages), 60)
        self.assertEqual(len(log.recent), 60)
        clock[0] = 60
        log.record('GET', '/api/v1/home', 'background', PlaybackWorkBusy())
        self.assertEqual(len(messages), 61)
        self.assertIn('suppressed=15', messages[-1])

    def test_background_rendition_is_not_misreported_as_http_failure(self):
        messages = []
        log = WorkDeferralLog(emit=lambda fmt, *args: messages.append(fmt % args))
        log.record('POST', '/api/v1/native/playback/manifest', 'background',
                   PlaybackWorkBusy('account_background', 10, 10), operation='rendition')
        self.assertIn('operation=rendition', messages[0])
        self.assertIn('status=deferred retry_after=none', messages[0])
        self.assertNotIn('status=503', messages[0])

    def test_diagnostic_sink_failure_does_not_escape_to_request(self):
        def broken(*args): raise OSError('log sink unavailable')
        log = WorkDeferralLog(emit=broken)
        log.record('GET', '/api/v1/home', 'background', PlaybackWorkBusy('account_background', 10, 10))

