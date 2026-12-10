from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler
import socket
import threading
import unittest

from app.playback_work import PlaybackWork, PlaybackWorkBusy
from app.server import ArrifyHTTPServer


class ExpandedServerCapacityTests(unittest.TestCase):
    def hold(self, work, kind, account, entered, release):
        with work.admit(kind, account):
            entered.set()
            if not release.wait(10): raise AssertionError('Capacity test was not released')

    def test_ten_background_requests_keep_metadata_and_four_media_slots_available(self):
        work = PlaybackWork.server_capacity()
        release = threading.Event()
        specs = [('background', 1)] * 10 + [('metadata', 1)] * 2 + [('media', 1)] * 4
        gates = [threading.Event() for _ in specs]
        with ThreadPoolExecutor(16) as pool:
            jobs = []
            try:
                for i, (kind, account) in enumerate(specs):
                    jobs.append(pool.submit(self.hold, work, kind, account, gates[i], release))
                    self.assertTrue(gates[i].wait(3))
                    if i == 9:
                        with self.assertRaises(PlaybackWorkBusy) as caught:
                            with work.admit('background', 1): self.fail('Eleventh background request admitted')
                        self.assertEqual((caught.exception.reason, caught.exception.active, caught.exception.limit),
                                         ('account_background', 10, 10))
                self.assertEqual(work.accounts[1], 16)
                self.assertEqual(work.background_accounts[1], 10)
                self.assertEqual(work.metadata_accounts[1], 2)
                with work.admit('background', 2): self.assertEqual(work.background_accounts[2], 1)
                self.assertFalse(release.is_set())
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual(work.health()['active'], {'classified': 0, 'background': 0, 'metadata': 0})

    def test_two_devices_can_hold_eight_metadata_reads_and_four_bulk_reads_with_media_reserved(self):
        work=PlaybackWork.server_capacity()
        release=threading.Event()
        gates=[threading.Event() for _ in range(20)]
        with ThreadPoolExecutor(20) as pool:
            jobs=[pool.submit(self.hold,work,'metadata' if i<8 else 'background',1,gates[i],release)
                  for i in range(12)]
            try:
                for gate in gates[:12]:self.assertTrue(gate.wait(3))
                self.assertEqual(work.health()['active'],{'classified':12,'background':4,'metadata':8})
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('metadata',1):self.fail('Supporting work consumed media reserve')
                self.assertEqual(work.health()['rejections'],{'account_supporting':1})
                jobs.extend(pool.submit(self.hold,work,'media',1,gates[i],release) for i in range(12,16))
                for gate in gates[12:16]:self.assertTrue(gate.wait(3))
                jobs.extend(pool.submit(self.hold,work,'metadata',2,gates[i],release) for i in range(16,20))
                for gate in gates[16:20]:self.assertTrue(gate.wait(3))
                self.assertEqual(work.health()['active'],{'classified':20,'background':4,'metadata':12})
                self.assertNotIn('accounts',work.health())
                self.assertFalse(release.is_set())
            finally:
                release.set()
                for job in jobs:job.result(3)
        self.assertEqual(work.health()['active'],{'classified':0,'background':0,'metadata':0})

    def test_full_mixed_budget_preserves_eight_media_and_eight_control_workers(self):
        work=PlaybackWork.server_capacity()
        limits=work.health()['limits']
        self.assertGreaterEqual(ArrifyHTTPServer.worker_limit-limits['classified'],8)
        self.assertGreaterEqual(limits['classified']-limits['background']-limits['metadata'],8)
        specs=([('events',1)]*4+[('events',2)]*4+
               [('background',3)]*6+[('background',4)]*6+
               [('metadata',5)]*6+[('metadata',6)]*6+
               [('media',7)]*4+[('media',8)]*4)
        release=threading.Event();gates=[threading.Event() for _ in specs]
        with ThreadPoolExecutor(len(specs)) as pool:
            jobs=[pool.submit(self.hold,work,kind,account,gate,release)
                  for (kind,account),gate in zip(specs,gates)]
            try:
                for gate in gates:self.assertTrue(gate.wait(3))
                self.assertEqual(work.health()['active'],{'classified':40,'background':20,'metadata':12})
                with self.assertRaises(PlaybackWorkBusy):
                    with work.admit('media',9):self.fail('Global worker reserve exceeded')
                self.assertEqual(work.health()['rejections'],{'global_classified':1})
            finally:
                release.set()
                for job in jobs:job.result(3)
        self.assertEqual(work.health()['active'],{'classified':0,'background':0,'metadata':0})

    def test_saturated_http_admission_returns_bounded_503_and_records_pressure(self):
        server=ArrifyHTTPServer(('127.0.0.1',0),BaseHTTPRequestHandler)
        accepted=[]
        local,remote=socket.socketpair()
        remote.settimeout(3)
        try:
            for _ in range(server.request_limit):
                self.assertTrue(server.request_slots.acquire(blocking=False));accepted.append(True)
            server.process_request(local,('127.0.0.1',0))
            response=remote.recv(4096)
            self.assertIn(b'503 Service Unavailable',response)
            self.assertIn(b'Retry-After: 1',response)
            health=server.admission_health()
            self.assertEqual(health['request_rejections'],1)
            self.assertEqual(health['workers'],48)
            self.assertEqual(health['accepted_requests'],96)
        finally:
            for _ in accepted:server.request_slots.release()
            local.close();remote.close();server.server_close()

    def test_invalid_support_budgets_do_not_erase_reserves(self):
        for options in [dict(metadata_limit=8),dict(account_metadata_limit=5),dict(account_support_limit=9)]:
            with self.assertRaises(ValueError):PlaybackWork(**options)


if __name__=='__main__':unittest.main()
