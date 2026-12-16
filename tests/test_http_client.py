"""Trusted proxy rate limits must remain fair without granting LAN privileges."""
from email.message import Message
import http.client
import json
import threading
from http.server import ThreadingHTTPServer
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from app.accounts import Accounts
from app.http_client import rate_limit_client, secure_transport
from app.native_auth import NativeError
from app.server import Handler


class ClientAddressTests(unittest.TestCase):
    def handler(self, peer, forwarded=None):
        result = Handler.__new__(Handler)
        result.client_address = (peer, 1234)
        result.headers = Message()
        if forwarded is not None:
            result.headers['X-Forwarded-For'] = forwarded
        return result

    def test_untrusted_peer_cannot_choose_rate_limit_bucket(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32'}):
            self.assertEqual(rate_limit_client(self.handler('198.51.100.10', '192.168.1.5')), '198.51.100.10')

    def test_header_is_ignored_without_explicit_proxy_configuration(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': ''}):
            self.assertEqual(rate_limit_client(self.handler('127.0.0.1', '198.51.100.10')), '127.0.0.1')

    def test_proxy_chain_stops_before_client_supplied_prefix(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32,172.27.0.1/32'}):
            h = self.handler('172.27.0.1', '203.0.113.99,198.51.100.10,10.67.67.1')
            self.assertEqual(rate_limit_client(h), '198.51.100.10')

    def test_invalid_missing_ambiguous_and_oversized_headers_fail_closed(self):
        values = [None, '', 'unknown', '198.51.100.1,', '198.51.100.1:80', '[2001:db8::1]',
                  '198.51.100.1,garbage', ','.join(['198.51.100.1'] * 17), ' ' * 1025]
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32'}):
            for value in values:
                with self.subTest(value=value):
                    self.assertEqual(rate_limit_client(self.handler('10.67.67.1', value)), '10.67.67.1')
            duplicate = self.handler('10.67.67.1', '198.51.100.1')
            duplicate.headers['X-Forwarded-For'] = '198.51.100.2'
            self.assertEqual(rate_limit_client(duplicate), '10.67.67.1')

    def test_invalid_trust_configuration_cannot_enable_header_trust(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32,invalid'}):
            self.assertEqual(rate_limit_client(self.handler('10.67.67.1', '198.51.100.10')), '10.67.67.1')

    def test_ipv6_and_ipv4_mapped_addresses_are_normalized(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32,2001:db8:1::1/128'}):
            self.assertEqual(rate_limit_client(self.handler('2001:db8:1::1', '2001:DB8:2:0::5')), '2001:db8:2::5')
            self.assertEqual(rate_limit_client(self.handler('::ffff:10.67.67.1', '::ffff:198.51.100.10')), '198.51.100.10')

    def test_forwarded_lan_address_never_authorizes_owner_setup(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32'}):
            h = self.handler('10.67.67.1', '192.168.1.50')
            self.assertEqual(rate_limit_client(h), '192.168.1.50')
            self.assertFalse(h.setup_allowed())

    def test_https_marker_requires_a_trusted_peer_and_one_exact_value(self):
        self.assertFalse(secure_transport(SimpleNamespace(headers={'X-Forwarded-Proto': 'https'})))
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '10.67.67.1/32'}):
            h = self.handler('10.67.67.1')
            self.assertFalse(secure_transport(h))
            h.headers['X-Forwarded-Proto'] = 'https'
            self.assertTrue(secure_transport(h))
            h.headers['X-Forwarded-Proto'] = 'http'
            self.assertFalse(secure_transport(h))
            other = self.handler('198.51.100.10')
            other.headers['X-Forwarded-Proto'] = 'https'
            self.assertFalse(secure_transport(other))


class ProxyLoginRateLimitTests(unittest.TestCase):
    def setUp(self):
        # Exercise the real HTTP routing and limiter without stored accounts or
        # password work. This fixture cannot access production credentials.
        accounts = Accounts.__new__(Accounts)
        accounts.lock = threading.RLock()
        accounts.attempts = {}
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.accounts = accounts
        self.server.library = self.server.player = SimpleNamespace()
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        login = patch('app.native_http.NativeSessions.login', return_value={'simulated': True})
        self.login = login.start()
        self.addCleanup(login.stop)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request_status(self, path, data, forwarded, extra_headers=None):
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            connection.request('POST', path, json.dumps(data),
                               {'Content-Type': 'application/json', 'X-Forwarded-For': forwarded,
                                **(extra_headers or {})})
            response = connection.getresponse()
            self.last_headers = dict(response.getheaders())
            response.read()
            return response.status
        finally:
            connection.close()

    def login_status(self, forwarded):
        return self.request_status('/api/v1/native/sessions', {'device_name': 'fixture'}, forwarded)

    def test_one_client_cannot_exhaust_another_clients_proxy_login_bucket(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '127.0.0.1/32'}):
            for _ in range(12):
                self.assertEqual(self.login_status('198.51.100.10'), 200)
            self.assertEqual(self.login_status('198.51.100.10'), 429)
            self.assertEqual(self.login_status('203.0.113.99,198.51.100.10'), 429)
            self.assertEqual(self.login_status('198.51.100.20'), 200)
            self.assertEqual(self.login.call_count, 13)

    def test_direct_clients_cannot_evade_login_limit_using_forwarded_headers(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': ''}):
            for index in range(12):
                self.assertEqual(self.login_status('198.51.100.' + str(index + 1)), 200)
            self.assertEqual(self.login_status('198.51.100.20'), 429)
            self.assertEqual(self.login.call_count, 12)

    def test_invalid_refresh_flood_cannot_block_another_clients_renewal(self):
        def refresh(token, attempt=None):
            if token != 'valid-fixture':
                raise NativeError(401, 'invalid_refresh', 'Sign in again.')
            return {'simulated': True}
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '127.0.0.1/32'}), \
                patch('app.native_http.NativeSessions.refresh', side_effect=refresh):
            for _ in range(60):
                self.assertEqual(self.request_status('/api/v1/native/refresh',
                    {'refresh_token': 'invalid-fixture'}, '198.51.100.10'), 401)
            self.assertEqual(self.request_status('/api/v1/native/refresh',
                {'refresh_token': 'invalid-fixture'}, '198.51.100.10'), 429)
            self.assertEqual(self.request_status('/api/v1/native/refresh',
                {'refresh_token': 'valid-fixture'}, '198.51.100.20'), 200)

    def test_hsts_is_sent_for_trusted_https_only_and_runtime_version_is_hidden(self):
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': '127.0.0.1/32'}):
            self.assertEqual(self.login_status('198.51.100.10'), 200)
            self.assertEqual(self.last_headers.get('Server'), 'Arrify')
            self.assertNotIn('Strict-Transport-Security', self.last_headers)
            self.assertEqual(self.request_status('/api/v1/native/sessions', {'device_name': 'fixture'},
                '198.51.100.10', {'X-Forwarded-Proto': 'https'}), 200)
            self.assertEqual(self.last_headers.get('Strict-Transport-Security'), 'max-age=31536000')
        with patch.dict('os.environ', {'ARRIFY_TRUSTED_PROXIES': ''}):
            self.assertEqual(self.request_status('/api/v1/native/sessions', {'device_name': 'fixture'},
                '198.51.100.10', {'X-Forwarded-Proto': 'https'}), 200)
            self.assertNotIn('Strict-Transport-Security', self.last_headers)
