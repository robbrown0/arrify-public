import concurrent.futures
import unittest
from app.control_denials import ControlDenialLog


class ControlDenialLogTests(unittest.TestCase):
    def setUp(self):
        self.now = 100.0
        self.lines = []
        self.log = ControlDenialLog(clock=lambda: self.now, emit=lambda fmt, *args: self.lines.append(fmt % args))

    def test_only_closed_metadata_can_be_logged(self):
        self.log.record('/api/v1/native/local-presence', {'action': 'PRIVATE_TOKEN', 'secret': 'PRIVATE_SECRET'},
                        403, 'PRIVATE_CODE', 'PRIVATE_ADDRESS')
        self.assertEqual(self.lines, ['native-control-denied endpoint=local-presence action=other status=403 code=other reason=unspecified'])
        self.log.record('/private/PRIVATE_ACCOUNT', {}, 403, 'local_network_required')
        self.log.record('/api/v1/native/local-presence', {'action': 'challenge'}, 200, 'local_network_required')
        self.assertEqual(len(self.lines), 1)

    def test_duplicate_and_global_flood_limits_recover_without_growing_state(self):
        for _ in range(100):
            self.log.record('/api/v1/native/local-presence', {'action': 'challenge'}, 403, 'local_network_required', 'presence-unavailable')
        self.assertEqual(len(self.lines), 1)
        self.now += 10
        self.log.record('/api/v1/native/local-presence', {'action': 'challenge'}, 403, 'local_network_required', 'presence-unavailable')
        self.assertEqual(len(self.lines), 2)
        for action in sorted(self.log.ACTIONS):
            for status in [401, 403, 409, 429]:
                self.log.record('/api/v1/native/remote-media/extension', {'action': action}, status, 'invalid_grant')
        self.assertEqual(len(self.lines), 12)
        self.assertLessEqual(len(self.log.recent), 12)
        self.now += 60
        self.log.record('/api/v1/native/local-presence', {'action': 'challenge'}, 403, 'local_network_required', 'presence-unavailable')
        self.assertEqual(len(self.lines), 13)

    def test_concurrent_refusals_stay_bounded_and_logging_failure_is_nonfatal(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=16) as workers:
            list(workers.map(lambda _: self.log.record('/api/v1/native/local-presence', {'action': 'challenge'},
                403, 'local_network_required', 'presence-unavailable'), range(200)))
        self.assertEqual(len(self.lines), 1)
        def fail(*args): raise OSError('PRIVATE_ERROR')
        ControlDenialLog(emit=fail).record('/api/v1/native/local-presence', {'action': 'publish'}, 403,
                                         'owner_session_required', 'binding-unavailable')
