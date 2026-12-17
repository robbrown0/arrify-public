"""Amazon's documented SHA-256 request verification, using system OpenSSL.

No signatures, timestamps or application-ID checks can be disabled in runtime
configuration. Certificate loading/CA paths are injectable only in unit fixtures.
"""
import base64
from collections import OrderedDict
import datetime
import http.client
import json
from pathlib import Path
import re
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlsplit


class VerificationError(Exception):
    pass


def certificate_url(value):
    try:
        parsed = urlsplit(value)
        if (not isinstance(value, str) or len(value) > 2048 or parsed.scheme != 'https'
                or parsed.hostname != 's3.amazonaws.com' or parsed.port not in (None, 443)
                or parsed.username is not None or parsed.password is not None or parsed.query or parsed.fragment
                or not re.fullmatch(r'/echo\.api/[A-Za-z0-9_./-]+\.pem', parsed.path)
                or any(part in ('.', '..', '') for part in parsed.path.split('/')[2:])):
            raise ValueError()
        return 'https://s3.amazonaws.com' + parsed.path
    except (ValueError, TypeError, AttributeError):
        raise VerificationError('Invalid Alexa certificate address.') from None


def load_certificate(url):
    path = urlsplit(certificate_url(url)).path
    connection = http.client.HTTPSConnection('s3.amazonaws.com', 443, timeout=3,
                                            context=ssl.create_default_context())
    try:
        connection.request('GET', path)
        response = connection.getresponse()
        if response.status != 200:
            raise VerificationError('Alexa certificate is unavailable.')
        result = response.read(65537)
        if len(result) > 65536:
            raise VerificationError('Invalid Alexa certificate.')
        return result
    finally:
        connection.close()


class RequestVerifier:
    def __init__(self, skill_id, *, now=time.time, loader=load_certificate, ca_file=None, on_fetch=None):
        self.skill_id, self.now, self.loader = skill_id, now, loader
        self.ca_file = ca_file or ssl.get_default_verify_paths().cafile
        self.on_fetch = on_fetch
        self.certificates = OrderedDict()
        self.lock = threading.Lock()
        self.slots = threading.BoundedSemaphore(2)

    @staticmethod
    def run(args, data=None):
        result = subprocess.run(['openssl', *args], input=data, capture_output=True, timeout=3)
        if result.returncode:
            raise VerificationError('Alexa signature verification failed.')
        return result.stdout

    def verify(self, headers, body):
        try:
            if not isinstance(body, bytes) or not 1 <= len(body) <= 128000:
                raise ValueError()
            event = json.loads(body)
            app_ids = [event.get('context', {}).get('System', {}).get('application', {}).get('applicationId'),
                       event.get('session', {}).get('application', {}).get('applicationId')]
            if {value for value in app_ids if value} != {self.skill_id}:
                raise ValueError()
            timestamp = event['request']['timestamp']
            if not isinstance(timestamp, str) or len(timestamp) > 40:
                raise ValueError()
            when = datetime.datetime.fromisoformat(timestamp.replace('Z', '+00:00'))
            if when.utcoffset() is None or abs(self.now() - when.timestamp()) > 150:
                raise ValueError()
            for key in ['Signature-256', 'SignatureCertChainUrl']:
                if hasattr(headers, 'get_all') and len(headers.get_all(key, [])) != 1:
                    raise ValueError()
            signature = headers.get('Signature-256', '')
            if not isinstance(signature, str) or len(signature) > 2048:
                raise ValueError()
            signature = base64.b64decode(signature, validate=True)
            if not 128 <= len(signature) <= 1024:
                raise ValueError()
            url = certificate_url(headers.get('SignatureCertChainUrl', ''))
            if not self.slots.acquire(blocking=False):
                raise VerificationError('Alexa verification is busy.')
            try:
                with self.lock:
                    cached = self.certificates.get(url)
                if not cached or self.now() - cached[0] > 300:
                    if self.on_fetch:
                        self.on_fetch()
                    chain = self.loader(url)
                    with self.lock:
                        self.certificates[url] = (self.now(), chain)
                        while len(self.certificates) > 8:
                            self.certificates.popitem(last=False)
                else:
                    chain = cached[1]
                if not isinstance(chain, bytes) or len(chain) > 65536:
                    raise ValueError()
                certificates = re.findall(b'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', chain, re.S)
                if not 1 <= len(certificates) <= 6:
                    raise ValueError()
                with tempfile.TemporaryDirectory(prefix='arrify-alexa-verify-') as directory:
                    directory = Path(directory)
                    leaf = directory / 'leaf.pem'
                    leaf.write_bytes(certificates[0])
                    args = ['verify', '-CAfile', str(self.ca_file)]
                    if len(certificates) > 1:
                        intermediate = directory / 'intermediate.pem'
                        intermediate.write_bytes(b'\n'.join(certificates[1:]))
                        args += ['-untrusted', str(intermediate)]
                    self.run([*args, str(leaf)])
                    san = self.run(['x509', '-in', str(leaf), '-noout', '-ext', 'subjectAltName']).decode('ascii')
                    if not re.search(r'DNS:echo-api\.amazon\.com(?=[,\s]|$)', san):
                        raise ValueError()
                    public = directory / 'public.pem'
                    public.write_bytes(self.run(['x509', '-in', str(leaf), '-pubkey', '-noout']))
                    signed = directory / 'signature'
                    signed.write_bytes(signature)
                    self.run(['dgst', '-sha256', '-verify', str(public), '-signature', str(signed)], body)
            finally:
                self.slots.release()
            return event
        except VerificationError:
            raise
        except (ValueError, TypeError, KeyError, AttributeError, UnicodeError, OSError,
                http.client.HTTPException, subprocess.SubprocessError):
            raise VerificationError('Invalid Alexa request.') from None
