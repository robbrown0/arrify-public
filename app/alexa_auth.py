"""Alexa-only OAuth authorization-code/PKCE grants over existing revocation.

OAuth access tokens do not appear in the first-party sessions table. Alexa's
anchor is listed in existing device sessions and revocation/reset/deletion
cascades through the native family. No Arrify passwords leave the user's server.
"""
import base64
import hashlib
import hmac
import re
import secrets
import time
from urllib.parse import urlencode, urlsplit
from .alexa_transport import envelope, origin

SCOPE = 'music:play'
ACCESS_SECONDS = 3600
REFRESH_SECONDS = 30 * 86400


class OAuthError(Exception):
    def __init__(self, code='invalid_grant', status=400):
        self.code, self.status = code, status


def parameters(config, data):
    if not isinstance(data, dict) or any(not isinstance(value, str) for value in data.values()):
        raise OAuthError('invalid_request')
    if data.get('client_id') != config['client_id']:
        raise OAuthError('unauthorized_client')
    if data.get('redirect_uri') not in config['redirect_uris']:
        raise OAuthError('invalid_request')
    if data.get('response_type') != 'code':
        raise OAuthError('unsupported_response_type')
    if data.get('scope') != SCOPE:
        raise OAuthError('invalid_scope')
    if data.get('code_challenge_method') != 'S256' or not re.fullmatch(r'[A-Za-z0-9_-]{43}', data.get('code_challenge', '')):
        raise OAuthError('invalid_request')
    state = data.get('state', '')
    if not 1 <= len(state) <= 2048 or any(ord(c) < 32 for c in state):
        raise OAuthError('invalid_request')
    return {key: data[key] for key in ['client_id', 'redirect_uri', 'response_type', 'scope',
                                      'code_challenge', 'code_challenge_method', 'state']}


class AlexaAuth:
    def __init__(self, accounts, config, now=time.time):
        self.a, self.config, self.now = accounts, config, now
        self.origin = origin(config['origin'])
        with accounts.lock:
            accounts.db.executescript('''
              CREATE TABLE IF NOT EXISTS alexa_codes(
                digest TEXT PRIMARY KEY, web_session TEXT NOT NULL REFERENCES sessions(digest) ON DELETE CASCADE,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                redirect_uri TEXT NOT NULL, challenge TEXT NOT NULL, expires INTEGER NOT NULL);
              CREATE TABLE IF NOT EXISTS alexa_access(
                digest TEXT PRIMARY KEY, family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                expires INTEGER NOT NULL);
              CREATE INDEX IF NOT EXISTS alexa_access_family ON alexa_access(family);
            ''')

    def authorize(self, uid, web_token, data):
        args = parameters(self.config, data)
        code = secrets.token_urlsafe(32)
        now = int(self.now())
        with self.a.transaction():
            user = self.a.identity(web_token, 'web')
            if user['id'] != uid:
                raise OAuthError('access_denied', 403)
            self.a.db.execute('DELETE FROM alexa_codes WHERE expires<=?', (now,))
            self.a.db.execute('INSERT INTO alexa_codes VALUES(?,?,?,?,?,?)',
                (self.a.digest(code), self.a.digest(web_token), uid, args['redirect_uri'], args['code_challenge'], now + 300))
        # Amazon's fixed token endpoint can discover the selected personal server.
        # The envelope contains a single-use PKCE code, never a user password.
        return args['redirect_uri'] + '?' + urlencode({'code': envelope(self.origin, code), 'state': args['state']})

    def issue_access(self, family):
        access = secrets.token_urlsafe(32)
        now = int(self.now())
        self.a.db.execute('DELETE FROM alexa_access WHERE expires<=?', (now,))
        self.a.db.execute('INSERT INTO alexa_access VALUES(?,?,?)', (self.a.digest(access), family, now + ACCESS_SECONDS))
        return {'access_token': access, 'token_type': 'Bearer', 'expires_in': ACCESS_SECONDS, 'scope': SCOPE}

    def token(self, data):
        if data.get('client_id') != self.config['client_id']:
            raise OAuthError('invalid_client', 401)
        now = int(self.now())
        if data.get('grant_type') == 'authorization_code':
            verifier = data.get('code_verifier', '')
            code = data.get('code', '')
            if not isinstance(verifier, str) or not re.fullmatch(r'[A-Za-z0-9._~-]{43,128}', verifier):
                raise OAuthError()
            if not isinstance(code, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', code):
                raise OAuthError()
            challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip('=')
            with self.a.transaction():
                row = self.a.db.execute('''SELECT c.* FROM alexa_codes c
                    JOIN sessions s ON s.digest=c.web_session JOIN users u ON u.id=c.user_id
                    WHERE c.digest=? AND c.expires>? AND s.expires>? AND s.kind='web'
                    AND s.user_id=c.user_id AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                    (self.a.digest(code), now, now)).fetchone()
                if not row or row['redirect_uri'] != data.get('redirect_uri') or not hmac.compare_digest(row['challenge'], challenge):
                    raise OAuthError()
                self.a.db.execute('DELETE FROM alexa_codes WHERE digest=?', (self.a.digest(code),))
                refresh = secrets.token_urlsafe(32)
                anchor = self.a.digest(refresh)
                family = secrets.token_hex(16)
                self.a.db.execute('INSERT INTO sessions VALUES(?,?,?,?)', (anchor, row['user_id'], now + REFRESH_SECONDS, 'alexa-refresh'))
                self.a.db.execute('INSERT INTO native_families VALUES(?,?,?,?,?,?)',
                    (family, anchor, row['user_id'], 'Alexa', now, now + REFRESH_SECONDS))
                result = self.issue_access(family)
                result['refresh_token'] = refresh
                return result
        if data.get('grant_type') == 'refresh_token':
            refresh = data.get('refresh_token', '')
            if not isinstance(refresh, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', refresh):
                raise OAuthError()
            with self.a.transaction():
                row = self.a.db.execute('''SELECT f.id FROM native_families f
                    JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
                    WHERE f.anchor=? AND s.kind='alexa-refresh' AND s.expires>? AND f.expires>?
                    AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''', (self.a.digest(refresh), now, now)).fetchone()
                if not row:
                    raise OAuthError()
                self.a.db.execute('UPDATE sessions SET expires=? WHERE digest=?', (now + REFRESH_SECONDS, self.a.digest(refresh)))
                self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?', (now + REFRESH_SECONDS, row['id']))
                result = self.issue_access(row['id'])
                result['refresh_token'] = refresh
                return result
        raise OAuthError('unsupported_grant_type')

    def identity(self, token):
        if not isinstance(token, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', token):
            raise OAuthError('invalid_token', 401)
        now = int(self.now())
        with self.a.lock:
            row = self.a.db.execute('''SELECT f.user_id,f.id family FROM alexa_access x
                JOIN native_families f ON f.id=x.family JOIN sessions s ON s.digest=f.anchor
                JOIN users u ON u.id=f.user_id WHERE x.digest=? AND x.expires>? AND f.expires>?
                AND s.expires>? AND s.kind='alexa-refresh' AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (self.a.digest(token), now, now, now)).fetchone()
        if not row:
            raise OAuthError('invalid_token', 401)
        return {'id': row['user_id'], 'family': row['family']}

    def family_valid(self, uid, family):
        now = int(self.now())
        with self.a.lock:
            return bool(self.a.db.execute('''SELECT 1 FROM native_families f JOIN sessions s ON s.digest=f.anchor
                JOIN users u ON u.id=f.user_id WHERE f.id=? AND f.user_id=? AND s.kind='alexa-refresh'
                AND f.expires>? AND s.expires>? AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (family, uid, now, now)).fetchone())
