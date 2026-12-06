"""Bound supporting work below the HTTP worker budget; never wait for admission."""
from contextlib import contextmanager
import threading


class PlaybackWorkBusy(Exception):
    pass


class PlaybackWork:
    # 24 HTTP workers: at most 20 may perform media/supporting work, of which
    # at most 12 perform supporting work. Controls retain worker headroom.
    # Parsing/admitted socket limits remain separate, not a hard network QoS guarantee.
    def __init__(self, media_limit=20, background_limit=12, account_limit=4, account_media_limit=8):
        if not 0 < account_limit <= background_limit < media_limit or not account_limit <= account_media_limit < media_limit:
            raise ValueError('Invalid work limits')
        self.media_limit, self.background_limit, self.account_limit = media_limit, background_limit, account_limit
        self.account_media_limit = account_media_limit
        self.lock = threading.Lock()
        self.local = threading.local()
        self.media = self.background = 0
        self.accounts = {}
        self.background_accounts = {}

    def _bind(self, lease, account):
        if account is None:
            return
        if type(account) is not int or account <= 0:
            raise ValueError('Invalid admission account')
        if lease['account'] is not None:
            if lease['account'] != account:
                raise ValueError('Work account changed')
            return
        if self.accounts.get(account, 0) >= self.account_media_limit:
            raise PlaybackWorkBusy()
        if lease['background'] and self.background_accounts.get(account, 0) >= self.account_limit:
            raise PlaybackWorkBusy()
        self.accounts[account] = self.accounts.get(account, 0) + 1
        if lease['background']:
            self.background_accounts[account] = self.background_accounts.get(account, 0) + 1
            lease['counted'] = True
        lease['account'] = account

    def bind(self, account):
        lease = getattr(self.local, 'lease', None)
        if lease is not None:
            with self.lock:
                self._bind(lease, account)

    @contextmanager
    def admit(self, kind, account=None):
        if kind not in ('media', 'background'):
            raise ValueError('Invalid work class')
        lease = getattr(self.local, 'lease', None)
        owner = lease is None
        if owner:
            lease = {'background': False, 'account': None, 'counted': False}
        added_background = False
        with self.lock:
            if account is not None and (type(account) is not int or account <= 0):
                raise ValueError('Invalid admission account')
            if account is not None and lease['account'] is not None and account != lease['account']:
                raise ValueError('Work account changed')
            if owner and self.media >= self.media_limit:
                raise PlaybackWorkBusy()
            if kind == 'background' and not lease['background']:
                uid = lease['account'] if lease['account'] is not None else account
                if self.background >= self.background_limit or (uid is not None and self.background_accounts.get(uid, 0) >= self.account_limit):
                    raise PlaybackWorkBusy()
                self.background += 1
                lease['background'] = added_background = True
                if lease['account'] is not None:
                    self.background_accounts[lease['account']] = self.background_accounts.get(lease['account'], 0) + 1
                    lease['counted'] = True
            try:
                self._bind(lease, account)
            except BaseException:
                if added_background:
                    self.background -= 1
                    lease['background'] = False
                raise
            if owner:
                self.media += 1
                self.local.lease = lease
        try:
            yield
        finally:
            with self.lock:
                if added_background:
                    self.background -= 1
                    lease['background'] = False
                    if lease['counted']:
                        uid = lease['account']
                        self.background_accounts[uid] -= 1
                        if not self.background_accounts[uid]:
                            del self.background_accounts[uid]
                        lease['counted'] = False
                if owner:
                    if lease['account'] is not None:
                        uid = lease['account']
                        self.accounts[uid] -= 1
                        if not self.accounts[uid]:
                            del self.accounts[uid]
                    self.media -= 1
                    self.local.lease = None


def request_work(method, path):
    # Route classification only reserves admission. Every original handler still
    # authenticates/authorizes. Manifest/stream work is refined after validation.
    if path == '/health' or path in {
        '/api/v1/native/capabilities', '/api/v1/native/server-proof',
        '/api/v1/native/sessions', '/api/v1/native/refresh',
        '/api/v1/native/playback', '/api/v1/native/playback/manifest',
        '/api/v1/native/remote-media', '/api/v1/native/remote-media/extension',
        '/api/v1/native/remote-media/discovery', '/api/v1/native/local-presence',
        '/api/v1/native/live-activity', '/api/v1/listening', '/api/v1/player',
        '/api/v1/audiobooks/play', '/api/v1/audiobooks/progress',
        '/api/v1/audiobooks/remote-media', '/api/v1/audiobooks/state',
        '/api/v1/audiobooks/remote-owner',
    }:
        return None
    if path.startswith('/api/v1/stream/') or path.startswith('/api/v1/audiobooks/stream/'):
        return 'media'
    return 'background'
