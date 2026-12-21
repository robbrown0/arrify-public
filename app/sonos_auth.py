"""Sonos browser linking with household-bound, independently revocable sessions."""
import base64
import hashlib
import hmac
import re
import secrets
import time
from urllib.parse import urlencode
from .alexa_transport import origin

LINK_SECONDS = 420
ACCESS_SECONDS = 3600
# The household link has no inactivity timeout. Year 9999 represents an
# explicitly revocable link in the existing NOT NULL expiry schema and keeps
# generic account-session cleanup from deleting its anchor.
LINK_EXPIRES = 253402300799
SECRET = re.compile(r'[A-Za-z0-9_-]{43}')
# Sonos caps the browser link code at 32 characters. Accept earlier codes only
# for their existing short lifetime; device/access/refresh secrets stay separate.
LINK_CODE = re.compile(r'(?:[A-Za-z0-9_-]{32}|[A-Za-z0-9_-]{43})')


class SonosAuthError(PermissionError):
    def __init__(self, code='LoginUnauthorized', *, reason='credentials'):
        self.code = code
        self.reason = reason
        super().__init__('Link your Arrify account in Sonos again.')


def household(value):
    if (not isinstance(value, str) or not 1 <= len(value) <= 255
            or any(ord(c) < 32 or ord(c) == 127 for c in value)):
        raise SonosAuthError()
    return value


def derive(secret, context):
    return base64.urlsafe_b64encode(hmac.digest(secret.encode(),
        ('arrify-sonos-v1:' + context).encode(), 'sha256')).decode().rstrip('=')


class SonosAuth:
    def __init__(self, accounts, public_origin, *, now=time.time):
        self.a, self.origin, self.now = accounts, origin(public_origin), now
        with self.a.lock:
            self.namespace = self.a.db.execute('SELECT value FROM server_identity WHERE id=1').fetchone()[0]
            self.a.db.executescript('''
              CREATE TABLE IF NOT EXISTS sonos_links(
                digest TEXT PRIMARY KEY, device TEXT NOT NULL, household TEXT NOT NULL,
                user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
                web_session TEXT REFERENCES sessions(digest) ON DELETE CASCADE,
                family TEXT REFERENCES native_families(id) ON DELETE SET NULL,
                issued INTEGER NOT NULL DEFAULT 0, expires INTEGER NOT NULL);
              CREATE TABLE IF NOT EXISTS sonos_families(
                family TEXT PRIMARY KEY REFERENCES native_families(id) ON DELETE CASCADE,
                household TEXT NOT NULL);
              CREATE TABLE IF NOT EXISTS sonos_access(
                digest TEXT PRIMARY KEY, family TEXT NOT NULL
                  REFERENCES native_families(id) ON DELETE CASCADE, expires INTEGER NOT NULL);
              CREATE INDEX IF NOT EXISTS sonos_access_family ON sonos_access(family);
            ''')
        # Upgrade only links that are still authorized under the old policy.
        # Never recreate deleted anchors or revive expired/revoked links.
        with self.a.transaction():
            families = self.a.db.execute('''SELECT f.id,f.anchor FROM sonos_families x
                JOIN native_families f ON f.id=x.family JOIN sessions s ON s.digest=f.anchor
                JOIN users u ON u.id=f.user_id WHERE f.expires>? AND s.expires>?
                AND s.kind='sonos-refresh' AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (int(self.now()), int(self.now()))).fetchall()
            for family in families:
                self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?',
                                  (LINK_EXPIRES, family['id']))
                self.a.db.execute('UPDATE sessions SET expires=? WHERE digest=?',
                                  (LINK_EXPIRES, family['anchor']))

    def begin(self, household_id):
        target = self.a.digest(household(household_id))
        code, device = secrets.token_urlsafe(24), secrets.token_urlsafe(32)
        with self.a.transaction():
            self.a.db.execute('DELETE FROM sonos_links WHERE expires<=?', (int(self.now()),))
            self.a.db.execute('INSERT INTO sonos_links(digest,device,household,expires) VALUES(?,?,?,?)',
                (self.a.digest(code), self.a.digest(device), target, int(self.now()) + LINK_SECONDS))
        # The browser never receives the device's proof secret. Only the player
        # that requested the link can subsequently obtain its credentials.
        return {'regUrl': self.origin + '/sonos/link?' + urlencode({'code': code}),
                'linkCode': code, 'showLinkCode': False, 'linkDeviceId': device}

    def pending(self, code):
        if not isinstance(code, str) or not LINK_CODE.fullmatch(code):
            raise SonosAuthError('NOT_LINKED_FAILURE', reason='link-code-format')
        row = self.a.db.execute('SELECT * FROM sonos_links WHERE digest=? AND expires>?',
                                (self.a.digest(code), int(self.now()))).fetchone()
        if not row:
            raise SonosAuthError('NOT_LINKED_FAILURE', reason='link-code-expired')
        return row

    def approve(self, code, web_token):
        with self.a.transaction():
            user = self.a.identity(web_token, 'web')
            row = self.pending(code)
            if row['issued'] or row['user_id'] not in (None, user['id']):
                raise SonosAuthError('NOT_LINKED_FAILURE')
            self.a.db.execute('UPDATE sonos_links SET user_id=?,web_session=? WHERE digest=?',
                (user['id'], self.a.digest(web_token), row['digest']))
        return {'ok': True}

    def family_valid(self, uid, family):
        with self.a.lock:
            return bool(self.a.db.execute('''SELECT 1 FROM sonos_families x
                JOIN native_families f ON f.id=x.family JOIN sessions s ON s.digest=f.anchor
                JOIN users u ON u.id=f.user_id WHERE f.id=? AND f.user_id=?
                AND f.expires>? AND s.expires>? AND s.kind='sonos-refresh'
                AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                (family, uid, int(self.now()), int(self.now()))).fetchone())

    def poll(self, code, device, household_id, *, diagnostics=None):
        if not isinstance(device, str) or not SECRET.fullmatch(device):
            raise SonosAuthError('NOT_LINKED_FAILURE', reason='device-proof-format')
        target = self.a.digest(household(household_id))
        with self.a.transaction():
            row = self.pending(code)
            if not hmac.compare_digest(row['device'], self.a.digest(device)):
                raise SonosAuthError('NOT_LINKED_FAILURE', reason='device-proof-mismatch')
            if not hmac.compare_digest(row['household'], target):
                raise SonosAuthError('NOT_LINKED_FAILURE', reason='household-mismatch')
            if row['user_id'] is None:
                raise SonosAuthError('NOT_LINKED_RETRY')
            access, refresh = (derive(device, label + ':' + code) for label in ('access', 'refresh'))
            if row['issued']:
                if not row['family'] or not self.family_valid(row['user_id'], row['family']):
                    raise SonosAuthError('NOT_LINKED_FAILURE')
            else:
                # Recheck the approving browser at the issuance boundary. Its
                # password, approval and account status may have changed.
                valid = self.a.db.execute('''SELECT u.username FROM sessions s JOIN users u ON u.id=s.user_id
                    WHERE s.digest=? AND s.user_id=? AND s.kind='web' AND s.expires>?
                    AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                    (row['web_session'], row['user_id'], int(self.now()))).fetchone()
                if not valid:
                    raise SonosAuthError('NOT_LINKED_FAILURE')
                family = secrets.token_hex(16)
                now, expires = int(self.now()), LINK_EXPIRES
                self.a.db.execute('INSERT INTO sessions VALUES(?,?,?,?)',
                    (self.a.digest(refresh), row['user_id'], expires, 'sonos-refresh'))
                self.a.db.execute('INSERT INTO native_families VALUES(?,?,?,?,?,?)',
                    (family, self.a.digest(refresh), row['user_id'], 'Sonos', now, expires))
                self.a.db.execute('INSERT INTO sonos_families VALUES(?,?)', (family, target))
                self.a.db.execute('INSERT INTO sonos_access VALUES(?,?,?)',
                    (self.a.digest(access), family, now + ACCESS_SECONDS))
                self.a.db.execute('UPDATE sonos_links SET family=?,issued=1 WHERE digest=?', (family, row['digest']))
            result = self.result(access, refresh, row['user_id'])
            if diagnostics is not None:
                # Controlled state only; determine this under the issuance lock
                # so simultaneous controller/player polls cannot both claim it.
                diagnostics['link_state'] = 'reused' if row['issued'] else 'issued'
            return result

    def result(self, access, refresh, uid):
        return {'authToken': access, 'privateKey': refresh, 'userInfo': self.user_info(uid)}

    def user_info(self, uid):
        with self.a.lock:
            user = self.a.db.execute('SELECT username FROM users WHERE id=?', (uid,)).fetchone()
        # The opaque identifier is stable on this server, not an email/name.
        return {'userIdHashCode': self.a.digest('sonos-user:' + self.namespace + ':' + str(uid)),
                'nickname': user['username'][:32]}

    def identity(self, access, household_id):
        target = self.a.digest(household(household_id))
        if not isinstance(access, str) or not SECRET.fullmatch(access):
            raise SonosAuthError()
        with self.a.lock:
            row = self.a.db.execute('''SELECT f.user_id,f.id family,x.expires,h.household FROM sonos_access x
                JOIN native_families f ON f.id=x.family JOIN sonos_families h ON h.family=f.id
                WHERE x.digest=?''', (self.a.digest(access),)).fetchone()
            if not row:
                # A different player may have refreshed and pruned this old
                # access row. A SOAP refresh key can still prove the link.
                raise SonosAuthError(reason='access-token-unknown')
            if (not hmac.compare_digest(row['household'], target)
                    or not self.family_valid(row['user_id'], row['family'])):
                raise SonosAuthError()
            if row['expires'] <= int(self.now()):
                raise SonosAuthError('AuthTokenExpired')
            return {'id': row['user_id'], 'family': row['family']}

    def refresh(self, private_key, household_id):
        if not isinstance(private_key, str) or not SECRET.fullmatch(private_key):
            raise SonosAuthError('AuthTokenExpired')
        target = self.a.digest(household(household_id))
        with self.a.transaction():
            row = self.a.db.execute('''SELECT f.user_id,f.id family,h.household FROM native_families f
                JOIN sonos_families h ON h.family=f.id WHERE f.anchor=?''',
                (self.a.digest(private_key),)).fetchone()
            if (not row or not hmac.compare_digest(row['household'], target)
                    or not self.family_valid(row['user_id'], row['family'])):
                raise SonosAuthError('AuthTokenExpired')
            now = int(self.now())
            # A shared refresh credential allows several apps/players to refresh
            # concurrently, as required by Sonos credential propagation. Each
            # half-hour retry window returns one stable, short-lived access token.
            access = derive(private_key, 'refresh:' + str(now // (ACCESS_SECONDS // 2)))
            self.a.db.execute('DELETE FROM sonos_access WHERE expires<=?', (now - ACCESS_SECONDS,))
            self.a.db.execute('INSERT OR IGNORE INTO sonos_access VALUES(?,?,?)',
                (self.a.digest(access), row['family'], now + ACCESS_SECONDS))
            self.a.db.execute('UPDATE native_families SET expires=? WHERE id=?',
                (LINK_EXPIRES, row['family']))
            self.a.db.execute('UPDATE sessions SET expires=? WHERE digest=?',
                (LINK_EXPIRES, self.a.digest(private_key)))
            return self.result(access, private_key, row['user_id'])

    def bearer_identity(self, access):
        """Cloud Queue and HTTP-header SMAPI share the household-bound token."""
        if not isinstance(access, str) or not SECRET.fullmatch(access):
            raise SonosAuthError()
        with self.a.lock:
            row = self.a.db.execute('''SELECT x.family,f.user_id,x.expires FROM sonos_access x
                JOIN native_families f ON f.id=x.family WHERE x.digest=?''',
                (self.a.digest(access),)).fetchone()
            if not row or not self.family_valid(row['user_id'], row['family']):
                raise SonosAuthError()
            if row['expires'] <= int(self.now()):
                # HTTP-header authentication requires a 401 challenge so Sonos
                # can call refreshAuthToken and retry without user interaction.
                raise SonosAuthError('AuthTokenExpired')
            return {'id': row['user_id'], 'family': row['family']}
