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

    def test_twenty_background_requests_keep_four_metadata_and_eight_media_slots_available(self):
        work = PlaybackWork.server_capacity()
        release = threading.Event()
        specs = [('background', 1)] * 20 + [('metadata', 1)] * 4 + [('media', 1)] * 8
        gates = [threading.Event() for _ in specs]
        with ThreadPoolExecutor(len(specs)) as pool:
            jobs = []
            try:
                for i, (kind, account) in enumerate(specs):
                    jobs.append(pool.submit(self.hold, work, kind, account, gates[i], release))
                    self.assertTrue(gates[i].wait(3))
                    if i == 19:
                        with self.assertRaises(PlaybackWorkBusy) as caught:
                            with work.admit('background', 1): self.fail('Global background cap exceeded')
                        self.assertEqual((caught.exception.reason, caught.exception.active, caught.exception.limit),
                                         ('global_background', 20, 20))
                    if i == 23:
                        with self.assertRaises(PlaybackWorkBusy) as caught:
                            with work.admit('metadata', 1): self.fail('Supporting work consumed media reserve')
                        self.assertEqual((caught.exception.reason, caught.exception.active, caught.exception.limit),
                                         ('account_supporting', 24, 24))
                self.assertEqual(work.accounts[1], 32)
                self.assertEqual(work.background_accounts[1], 20)
                self.assertEqual(work.metadata_accounts[1], 4)
                with self.assertRaises(PlaybackWorkBusy) as caught:
                    with work.admit('media', 1): self.fail('Account total exceeded')
                self.assertEqual((caught.exception.reason, caught.exception.active, caught.exception.limit),
                                 ('account_classified', 32, 32))
                with work.admit('metadata', 2): self.assertEqual(work.metadata_accounts[2], 1)
                with work.admit('media', 2): self.assertEqual(work.accounts[2], 1)
                self.assertFalse(release.is_set())
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual(work.health()['active'], {'classified': 0, 'background': 0, 'metadata': 0})
        self.assertEqual((work.accounts, work.background_accounts, work.metadata_accounts), ({}, {}, {}))

    def test_mixed_account_burst_preserves_metadata_cap_and_other_accounts_media_capacity(self):
        work = PlaybackWork.server_capacity()
        release = threading.Event()
        specs = [('background', 1)] * 16 + [('metadata', 1)] * 8 + [('media', 1)] * 8 + [('metadata', 2)] * 4
        gates = [threading.Event() for _ in specs]
        with ThreadPoolExecutor(len(specs)) as pool:
            jobs = []
            try:
                for i, (kind, account) in enumerate(specs):
                    jobs.append(pool.submit(self.hold, work, kind, account, gates[i], release))
                    self.assertTrue(gates[i].wait(3))
                    if i == 23:
                        for extra_kind in ('metadata', 'background'):
                            with self.assertRaises(PlaybackWorkBusy) as caught:
                                with work.admit(extra_kind, 1): self.fail('Supporting reserve exceeded')
                            self.assertEqual(caught.exception.reason, 'account_supporting')
                self.assertEqual(work.health()['active'], {'classified': 36, 'background': 16, 'metadata': 12})
                with work.admit('media', 2): self.assertEqual(work.accounts[2], 5)
                self.assertNotIn('accounts', work.health())
                self.assertFalse(release.is_set())
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual(work.health()['active'], {'classified': 0, 'background': 0, 'metadata': 0})
        self.assertEqual((work.accounts, work.background_accounts, work.metadata_accounts), ({}, {}, {}))

    def test_metadata_per_account_cap_stays_eight_with_more_background_headroom(self):
        work = PlaybackWork.server_capacity()
        release = threading.Event()
        gates = [threading.Event() for _ in range(8)]
        with ThreadPoolExecutor(8) as pool:
            jobs = [pool.submit(self.hold, work, 'metadata', 1, gate, release) for gate in gates]
            try:
                for gate in gates: self.assertTrue(gate.wait(3))
                with self.assertRaises(PlaybackWorkBusy) as caught:
                    with work.admit('metadata', 1): self.fail('Ninth metadata read admitted')
                self.assertEqual((caught.exception.reason, caught.exception.active, caught.exception.limit),
                                 ('account_metadata', 8, 8))
                with work.admit('background', 1): self.assertEqual(work.accounts[1], 9)
                with work.admit('metadata', 2): self.assertEqual(work.metadata_accounts[2], 1)
            finally:
                release.set()
                for job in jobs: job.result(3)
        self.assertEqual(work.health()['active'], {'classified': 0, 'background': 0, 'metadata': 0})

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
