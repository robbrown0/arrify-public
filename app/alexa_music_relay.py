"""Server-side verification of the native Music Skill's dedicated relay."""
import hmac
import re
import sqlite3
import time
from .alexa_music_adapter import MAX_BYTES, SECRET, signature


class MusicRelayVerifier:
    def __init__(self, accounts, secret, *, now=time.time):
        if not isinstance(secret, str) or not SECRET.fullmatch(secret):
            raise ValueError('Configure a dedicated native Alexa relay secret.')
        self.a, self.secret, self.now = accounts, secret, now
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS alexa_music_relay_nonces(
                digest TEXT PRIMARY KEY, expires INTEGER NOT NULL)''')

    def verify(self, headers, body):
        if not isinstance(body, bytes) or not 1 <= len(body) <= MAX_BYTES:
            raise PermissionError('Invalid Music Skill relay.')
        timestamp = headers.get('X-Arrify-Relay-Time', '')
        nonce = headers.get('X-Arrify-Relay-Nonce', '')
        supplied = headers.get('X-Arrify-Relay-Signature', '')
        if (not isinstance(timestamp, str) or not re.fullmatch(r'[0-9]{10,11}', timestamp)
                or not isinstance(nonce, str) or not re.fullmatch(r'[a-f0-9]{32}', nonce)
                or not isinstance(supplied, str) or not re.fullmatch(r'[a-f0-9]{64}', supplied)
                or abs(int(self.now()) - int(timestamp)) > 60
                or not hmac.compare_digest(supplied, signature(self.secret, timestamp, nonce, body))):
            raise PermissionError('Invalid Music Skill relay.')
        now = int(self.now())
        # A durable nonce prevents replay across worker threads and restarts.
        # HMAC verification comes first, so unauthenticated callers cannot fill
        # this table or consume another request's nonce.
        try:
            with self.a.transaction():
                self.a.db.execute('DELETE FROM alexa_music_relay_nonces WHERE expires<=?', (now,))
                self.a.db.execute('INSERT INTO alexa_music_relay_nonces VALUES(?,?)',
                                  (self.a.digest(nonce), now + 125))
        except sqlite3.IntegrityError:
            raise PermissionError('Invalid Music Skill relay.') from None
