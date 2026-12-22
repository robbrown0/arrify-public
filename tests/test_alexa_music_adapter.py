"""Native relay authentication, isolation, deployment limits and fail-closed I/O."""
from contextlib import contextmanager
from email.message import Message
import io
import json
import sqlite3
import threading
import unittest
from unittest.mock import patch
from contextlib import redirect_stdout, redirect_stderr

from app import alexa_music_adapter as adapter
from app.alexa_music_relay import MusicRelayVerifier
from app.alexa_transport import envelope
from tools.alexa_music_lambda import template

SECRET = 'a' * 43
EVENT = {'header': {'namespace': 'Alexa.Audio.PlayQueue', 'name': 'GetNextItem',
                   'payloadVersion': '1.0', 'messageId': 'request-123'},
         'payload': {'requestContext': {'user': {'accessToken': envelope('https://music.example.com', 'p' * 43)}},
                     'currentItemReference': {'id': 'item-1', 'queueId': 'queue-1'}}}
RESPONSE = {'header': {'namespace': 'Alexa.Audio.PlayQueue', 'name': 'GetNextItem.Response',
                     'payloadVersion': '1.0', 'messageId': 'response-123'},
            'payload': {'isQueueFinished': True}}


class Accounts:
    def __init__(self):
        self.db = sqlite3.connect(':memory:')
        self.lock = threading.RLock()

    @staticmethod
    def digest(value):
        import hashlib
        return hashlib.sha256(value.encode()).hexdigest()

    @contextmanager
    def transaction(self):
        with self.lock, self.db:
            yield


class RelayAuthenticationTests(unittest.TestCase):
    def setUp(self):
        self.accounts = Accounts()
        self.addCleanup(self.accounts.db.close)
        self.now = 1800000000
        self.verify = MusicRelayVerifier(self.accounts, SECRET, now=lambda: self.now)
        self.body = adapter.event_bytes(EVENT)
        self.headers = adapter.relay_headers(SECRET, self.body, self.now)

    def test_authenticates_once_across_verifier_restart(self):
        self.verify.verify(self.headers, self.body)
        restarted = MusicRelayVerifier(self.accounts, SECRET, now=lambda: self.now)
        with self.assertRaises(PermissionError):
            restarted.verify(self.headers, self.body)
        fresh = adapter.relay_headers(SECRET, self.body, self.now)
        restarted.verify(fresh, self.body)

    def test_modified_body_or_headers_and_wrong_secret_are_rejected(self):
        alternatives = [(self.headers, self.body + b' '),
            ({**self.headers, 'X-Arrify-Relay-Time': str(self.now + 1)}, self.body),
            ({**self.headers, 'X-Arrify-Relay-Nonce': 'f' * 32}, self.body),
            (adapter.relay_headers('b' * 43, self.body, self.now), self.body),
            ({**self.headers, 'X-Arrify-Relay-Signature': 'bad'}, self.body)]
        for headers, body in alternatives:
            with self.subTest(headers=headers.keys()), self.assertRaises(PermissionError):
                self.verify.verify(headers, body)
        self.assertEqual(self.accounts.db.execute('SELECT count(*) FROM alexa_music_relay_nonces').fetchone()[0], 0)
        self.verify.verify(self.headers, self.body)

    def test_stale_future_and_oversize_requests_fail_before_storage(self):
        for seconds in (-61, 61):
            with self.subTest(seconds=seconds), self.assertRaises(PermissionError):
                self.verify.verify(adapter.relay_headers(SECRET, self.body, self.now + seconds), self.body)
        with self.assertRaises(PermissionError):
            self.verify.verify(self.headers, b'x' * (adapter.MAX_BYTES + 1))
        self.assertEqual(self.accounts.db.execute('SELECT count(*) FROM alexa_music_relay_nonces').fetchone()[0], 0)

    def test_expired_nonces_are_pruned_but_old_request_still_fails(self):
        self.verify.verify(self.headers, self.body)
        self.now += 126
        self.verify.verify(adapter.relay_headers(SECRET, self.body, self.now), self.body)
        self.assertEqual(self.accounts.db.execute('SELECT count(*) FROM alexa_music_relay_nonces').fetchone()[0], 1)
        with self.assertRaises(PermissionError):
            self.verify.verify(self.headers, self.body)


class Connection:
    def __init__(self, status=200, payload=None, mime='application/json'):
        self.status, self.closed, self.requested = status, False, None
        self.payload = json.dumps(RESPONSE).encode() if payload is None else payload
        self.headers = Message()
        self.headers['Content-Type'] = mime

    def request(self, method, path, **options):
        self.requested = method, path, options

    def getresponse(self):
        return self

    def read(self, size):
        return self.payload[:size]

    def close(self):
        self.closed = True


class AdapterTests(unittest.TestCase):
    def test_forwards_only_to_fixed_publisher_and_preserves_request(self):
        connection = Connection()
        result = adapter.forward(EVENT, 'https://music.example.com' + adapter.PATH, SECRET, connection=connection)
        self.assertEqual(result, RESPONSE)
        method, path, options = connection.requested
        self.assertEqual((method, path), ('POST', adapter.PATH))
        self.assertEqual(json.loads(options['body']), EVENT)
        self.assertNotIn('Authorization', options['headers'])
        self.assertNotIn(SECRET, json.dumps(options['headers']))
        self.assertTrue(connection.closed)

    def test_rejects_redirect_bad_mime_invalid_and_large_response(self):
        for connection in (Connection(status=302), Connection(status=401), Connection(mime='text/html'),
                           Connection(payload=b'[]'), Connection(payload=b'{'),
                           Connection(payload=b'x' * (adapter.MAX_BYTES + 1))):
            with self.subTest(status=connection.status), self.assertRaises(ValueError):
                adapter.forward(EVENT, 'https://music.example.com' + adapter.PATH, SECRET, connection=connection)
            self.assertTrue(connection.closed)

    def test_endpoint_cannot_redirect_accounts_to_a_user_selected_host_or_path(self):
        for endpoint in ('http://music.example.com' + adapter.PATH, 'https://127.0.0.1' + adapter.PATH,
                         'https://music.example.com/elsewhere', 'https://music.example.com' + adapter.PATH + '?target=x',
                         'https://user:password@music.example.com' + adapter.PATH,
                         'https://music.example.com:8443' + adapter.PATH,
                         'https://music.internal' + adapter.PATH):
            with self.subTest(endpoint=endpoint), self.assertRaises(ValueError):
                adapter.endpoint_host(endpoint)

    def test_other_servers_and_invalid_link_tokens_do_not_reach_the_network(self):
        context = type('Context', (), {'get_remaining_time_in_millis': lambda _: 4000})()
        tokens = [envelope('https://other.example.com', 'p' * 43),
                  envelope('https://music.example.com.evil.com', 'p' * 43),
                  envelope('https://music.example.com', 'not-an-access-token'),
                  'not-an-envelope', '', None]
        for token in tokens:
            event = json.loads(json.dumps(EVENT))
            event['payload']['requestContext']['user']['accessToken'] = token
            with self.subTest(token=type(token).__name__), \
                    patch.dict('os.environ', {'ARRIFY_MUSIC_ENDPOINT': 'https://music.example.com' + adapter.PATH,
                                              'ARRIFY_MUSIC_RELAY_SECRET': SECRET}), \
                    patch.object(adapter.http.client, 'HTTPSConnection') as network:
                result = adapter.handler(event, context)
            self.assertEqual(result['payload']['type'], 'INVALID_AUTHORIZATION_CREDENTIAL')
            network.assert_not_called()

    def test_lambda_uses_remaining_deadline_and_never_logs_payload_or_exception(self):
        context = type('Context', (), {'get_remaining_time_in_millis': lambda _: 1000})()
        output = io.StringIO()
        with patch.dict('os.environ', {'ARRIFY_MUSIC_ENDPOINT': 'https://music.example.com' + adapter.PATH,
                                      'ARRIFY_MUSIC_RELAY_SECRET': SECRET}), \
                patch.object(adapter, 'forward', side_effect=OSError('private-account-token')) as forward, \
                redirect_stdout(output), redirect_stderr(output):
            result = adapter.handler(EVENT, context)
        self.assertEqual(forward.call_args.kwargs['timeout'], .75)
        self.assertEqual(result['payload']['type'], 'INTERNAL_ERROR')
        self.assertEqual(output.getvalue(), '')
        self.assertNotIn('private-account-token', json.dumps(result))

    def test_explicit_demo_origin_is_approved_without_opening_other_servers(self):
        event = json.loads(json.dumps(EVENT))
        event['payload']['requestContext']['user']['accessToken'] = envelope('https://demo.example.com', 'p' * 43)
        connection = Connection()
        result = adapter.forward(event, 'https://music.example.com' + adapter.PATH, SECRET,
                                 connection=connection, allowed_servers='["https://demo.example.com"]')
        self.assertEqual(result, RESPONSE)
        self.assertEqual(connection.requested[1], adapter.PATH)
        self.assertEqual(adapter.allowed_origins('music.example.com', '["https://demo.example.com"]'),
                         {'https://music.example.com', 'https://demo.example.com'})
        event['payload']['requestContext']['user']['accessToken'] = envelope('https://other.example.com', 'p' * 43)
        with patch.object(adapter.http.client, 'HTTPSConnection') as network, self.assertRaises(PermissionError):
            adapter.forward(event, 'https://music.example.com' + adapter.PATH, SECRET,
                            allowed_servers='["https://demo.example.com"]')
        network.assert_not_called()
        for values in ('["*"]', '{}', '"*"', '["http://demo.example.com"]', '["https://demo.example.com/path"]',
                       '["https://127.0.0.1"]', json.dumps(['https://demo.example.com'] * 9)):
            with self.subTest(config=values), self.assertRaises(ValueError):
                adapter.allowed_origins('music.example.com', values)

    def test_invalid_custom_skill_event_does_not_reach_network(self):
        with patch.object(adapter, 'forward') as forward:
            result = adapter.handler({'request': {'type': 'LaunchRequest'}}, None)
        forward.assert_not_called()
        self.assertEqual(result['payload']['type'], 'INVALID_DIRECTIVE')

    def test_stack_is_skill_pinned_resource_limited_and_has_no_monthly_compute_reservation(self):
        resources = template()['Resources']
        self.assertEqual(resources['AlexaInvoke']['Properties']['EventSourceToken'], {'Ref': 'SkillId'})
        function = resources['Adapter']['Properties']
        self.assertEqual(function['MemorySize'], 128)
        self.assertEqual(function['ReservedConcurrentExecutions'], 2)
        self.assertNotIn('VpcConfig', function)
        self.assertEqual(resources['Logs']['Properties']['RetentionInDays'], 7)
        self.assertEqual(resources['CostAlert']['Properties']['Budget']['BudgetLimit']['Amount'], 5)
        self.assertTrue(template()['Parameters']['RelaySecret']['NoEcho'])
        actions = resources['Role']['Properties']['Policies'][0]['PolicyDocument']['Statement'][0]['Action']
        self.assertEqual(set(actions), {'logs:CreateLogStream', 'logs:PutLogEvents'})
        self.assertEqual(template()['Parameters']['AllowedServerOrigins']['Default'], '[]')

    def test_standby_stack_cannot_execute_and_reuses_an_existing_account_budget(self):
        result = template(include_budget=False, standby=True)
        self.assertEqual(result['Resources']['Adapter']['Properties']['ReservedConcurrentExecutions'], 0)
        self.assertNotIn('CostAlert', result['Resources'])
        self.assertNotIn('AlertEmail', result['Parameters'])
        self.assertEqual(result['Resources']['AlexaInvoke']['Properties']['EventSourceToken'], {'Ref': 'SkillId'})


if __name__ == '__main__':
    unittest.main()
