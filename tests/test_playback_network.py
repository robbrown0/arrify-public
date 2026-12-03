import threading
import unittest
from types import SimpleNamespace
from app.playback_network import PlaybackNetwork
from app.connections import ActiveStreams


class PlaybackNetworkTests(unittest.TestCase):
    def setUp(self):
        self.now = 100.0
        self.network = PlaybackNetwork('10.67.67.1/32,127.0.0.1/32,::1/128', clock=lambda:self.now)

    def handler(self, peer, forwarded=''):
        return SimpleNamespace(client_address=(peer, 1234), headers={'X-Forwarded-For':forwarded})

    def test_proxy_chain_rejects_spoofed_leftmost_and_untrusted_direct_headers(self):
        self.assertEqual(self.network.address(self.handler('10.67.67.1', '1.2.3.4, 203.0.113.10')),
                         ('203.0.113.10', 'forwarded_for'))
        self.assertEqual(self.network.address(self.handler('203.0.113.20', '1.2.3.4')),
                         ('203.0.113.20', 'socket_peer'))
        self.assertEqual(self.network.address(self.handler('::1', '2001:db8::123, 127.0.0.1')),
                         ('2001:db8::123', 'forwarded_for'))
        for invalid in ('garbage', '203.0.113.10, unknown', 'x'*2049, ''):
            self.assertEqual(self.network.address(self.handler('10.67.67.1', invalid)),
                             ('10.67.67.1', 'socket_peer'))
        self.assertEqual(PlaybackNetwork().address(self.handler('127.0.0.1','1.2.3.4')),
                         ('127.0.0.1','socket_peer'))

    def test_ip_follows_owner_epoch_source_and_expires_without_disk_writes(self):
        self.network.observe(1, 'library', 'device', 3, self.handler('203.0.113.10'))
        self.assertEqual(self.network.client(1,'library','device',3)[0],'203.0.113.10')
        for args in ((2,'library','device',3),(1,'library','other',3),(1,'library','device',4),(1,'spotify','device',3)):
            self.assertEqual(self.network.client(*args),(None,None))
        self.now += 60
        self.assertEqual(self.network.client(1,'library','device',3),(None,None))
        self.assertEqual(len(self.network.addresses),0)

    def test_bytes_survive_completed_requests_and_age_out_independent_of_polling(self):
        streams = ActiveStreams(telemetry=self.network)
        self.now = 110.5
        key = streams.open(1,10,'original')
        streams.transferred(key,250000); streams.transferred(key,750000); streams.close(key)
        streams.transferred(key,999)  # closed/unknown streams cannot add bytes
        self.assertEqual(streams.snapshot()['items'],[])
        self.now = 111
        self.assertEqual(self.network.bandwidth(1),(1000000,800000))
        self.assertEqual(self.network.bandwidth(1),(1000000,800000))
        self.assertEqual(self.network.bandwidth(2),(0,0))
        self.now = 120.99
        self.assertEqual(self.network.bandwidth(1),(1000000,800000))
        self.now = 121
        self.assertEqual(self.network.bandwidth(1),(0,0))
        self.assertEqual(self.network.traffic,{})

    def test_startup_unknown_concurrent_transfers_and_erasure(self):
        self.assertEqual(self.network.bandwidth(1),(None,None))
        self.now = 110.1
        threads = [threading.Thread(target=lambda:[self.network.sent(1,1000) for _ in range(100)]) for _ in range(8)]
        for thread in threads:thread.start()
        for thread in threads:thread.join()
        self.now = 111
        self.assertEqual(self.network.bandwidth(1),(800000,640000))
        self.network.observe(1,'library','device',1,self.handler('203.0.113.10'))
        self.network.forget(1)
        self.assertEqual(self.network.bandwidth(1),(0,0))
        self.assertEqual(self.network.client(1,'library','device',1),(None,None))
