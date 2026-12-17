"""Real X.509/RSA verification with an isolated test CA; no Amazon traffic."""
import base64
import datetime
from email.message import Message
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

from app.alexa_verify import RequestVerifier, VerificationError, certificate_url

SKILL = 'amzn1.ask.skill.test-signature-fixture'
CERTIFICATE = 'https://s3.amazonaws.com/echo.api/test-fixture.pem'


class SignatureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.root = Path(cls.directory.name)
        def run(*args, data=None):
            return subprocess.run(['openssl', *args], input=data, capture_output=True, check=True).stdout
        cls.openssl = staticmethod(run)
        run('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', str(cls.root/'ca.key'),
            '-out', str(cls.root/'ca.pem'), '-subj', '/CN=Arrify isolated test CA', '-days', '2')
        run('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-keyout', str(cls.root/'leaf.key'),
            '-out', str(cls.root/'leaf.csr'), '-subj', '/CN=echo-api.amazon.com')
        for name, san in [('valid', 'echo-api.amazon.com'), ('wrong', 'other.example.com')]:
            extension = cls.root/(name+'.ext')
            extension.write_text('subjectAltName=DNS:'+san+'\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n')
            run('x509', '-req', '-in', str(cls.root/'leaf.csr'), '-CA', str(cls.root/'ca.pem'),
                '-CAkey', str(cls.root/'ca.key'), '-CAcreateserial', '-out', str(cls.root/(name+'.pem')),
                '-days', '1', '-extfile', str(extension))

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def signed(self, *, skill=SKILL, timestamp=None):
        timestamp = timestamp or datetime.datetime.now(datetime.timezone.utc).isoformat()
        value = {'context': {'System': {'application': {'applicationId': skill}}},
                 'request': {'type': 'LaunchRequest', 'requestId': 'test-request', 'timestamp': timestamp}}
        body = json.dumps(value).encode()
        signature = self.openssl('dgst', '-sha256', '-sign', str(self.root/'leaf.key'), data=body)
        headers = Message()
        headers['Signature-256'] = base64.b64encode(signature).decode()
        headers['SignatureCertChainUrl'] = CERTIFICATE
        return headers, body

    def verifier(self, name='valid', ca=True):
        return RequestVerifier(SKILL, loader=lambda _: (self.root/(name+'.pem')).read_bytes(),
                               ca_file=str(self.root/'ca.pem') if ca else None)

    def test_correct_chain_exact_san_signature_timestamp_and_skill_are_accepted(self):
        headers, body = self.signed()
        self.assertEqual(self.verifier().verify(headers, body)['request']['type'], 'LaunchRequest')

    def test_tampering_with_signed_body_is_rejected(self):
        headers, body = self.signed()
        with self.assertRaises(VerificationError):
            self.verifier().verify(headers, body.replace(b'LaunchRequest', b'IntentRequest'))

    def test_untrusted_ca_and_wrong_san_are_rejected(self):
        headers, body = self.signed()
        for verifier in [self.verifier(ca=False), self.verifier('wrong')]:
            with self.assertRaises(VerificationError):
                verifier.verify(headers, body)

    def test_wrong_skill_old_future_and_timezone_free_requests_are_rejected(self):
        cases = [self.signed(skill='amzn1.ask.skill.other'),
            self.signed(timestamp=(datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(seconds=151)).isoformat()),
            self.signed(timestamp=(datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=300)).isoformat()),
            self.signed(timestamp=datetime.datetime.now().isoformat())]
        for headers, body in cases:
            with self.assertRaises(VerificationError):
                self.verifier().verify(headers, body)

    def test_missing_legacy_and_duplicate_headers_cannot_disable_verification(self):
        headers, body = self.signed()
        signature = headers['Signature-256']
        del headers['Signature-256']
        headers['Signature'] = signature
        with self.assertRaises(VerificationError):
            self.verifier().verify(headers, body)
        headers['Signature-256'] = signature
        headers['Signature-256'] = signature
        with self.assertRaises(VerificationError):
            self.verifier().verify(headers, body)

    def test_certificate_url_cannot_be_used_as_an_ssrf_or_redirect(self):
        for url in ['http://s3.amazonaws.com/echo.api/test.pem', 'https://127.0.0.1/echo.api/test.pem',
            'https://s3.amazonaws.com.evil.example/echo.api/test.pem', 'https://s3.amazonaws.com:8443/echo.api/test.pem',
            'https://user:pass@s3.amazonaws.com/echo.api/test.pem', 'https://s3.amazonaws.com/echo.api/../test.pem',
            'https://s3.amazonaws.com/echo.api/%2e%2e/test.pem', 'https://s3.amazonaws.com/echo.api/test.pem?redirect=internal']:
            with self.subTest(url=url), self.assertRaises(VerificationError):
                certificate_url(url)

    def test_certificate_cache_does_not_skip_request_signature_checks(self):
        verifier = self.verifier()
        headers, body = self.signed()
        verifier.verify(headers, body)
        verifier.verify(headers, body)
        self.assertEqual(len(verifier.certificates), 1)
        with self.assertRaises(VerificationError):
            verifier.verify(headers, body.replace(b'test-request', b'evil-request'))

    def test_slow_personal_server_response_has_an_overall_deadline(self):
        import socket
        import ssl
        import threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from app import alexa_transport
        class Slow(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                self.send_response(200);self.send_header('Content-Length', '1000');self.end_headers()
                try:
                    self.wfile.write(b'{');self.wfile.flush()
                    for _ in range(30):
                        time.sleep(.1);self.wfile.write(b' ');self.wfile.flush()
                except OSError:
                    pass
        server = ThreadingHTTPServer(('127.0.0.1', 0), Slow)
        server.daemon_threads = True
        secure = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        secure.load_cert_chain(self.root/'valid.pem', self.root/'leaf.key')
        server.socket = secure.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True);thread.start()
        client = ssl.create_default_context(cafile=str(self.root/'ca.pem'))
        def connect(address, timeout):
            result = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            result.settimeout(timeout);result.connect(server.server_address)
            return result
        answers = [(2, 1, 6, '', ('8.8.8.8', 443))]
        try:
            with patch('socket.getaddrinfo', return_value=answers), patch('socket.create_connection', side_effect=connect), \
                    patch('app.alexa_transport.ssl.create_default_context', return_value=client):
                started = time.monotonic()
                with self.assertRaises(ValueError):
                    alexa_transport.request('https://echo-api.amazon.com', '/api/v1/alexa/config', timeout=.3)
                self.assertLess(time.monotonic()-started, 1)
        finally:
            server.shutdown();server.server_close();thread.join()
