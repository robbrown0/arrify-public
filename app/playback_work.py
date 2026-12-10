"""Bound supporting work below the HTTP worker budget; never wait for admission."""
from contextlib import contextmanager
import threading


class PlaybackWorkBusy(Exception):
    def __init__(self, reason='unknown', active=None, limit=None):
        super().__init__()
        self.reason, self.active, self.limit = reason, active, limit


class PlaybackWork:
    # The default preserves existing small/embedded configurations. Production
    # explicitly selects the larger balanced budget below.
    def __init__(self, media_limit=20, background_limit=12, account_limit=4, account_media_limit=8,
                 metadata_limit=None, account_metadata_limit=None, account_support_limit=None):
        if not 0 < account_limit <= background_limit < media_limit or not account_limit <= account_media_limit < media_limit:
            raise ValueError('Invalid work limits')
        self.media_limit, self.background_limit, self.account_limit = media_limit, background_limit, account_limit
        self.account_media_limit = account_media_limit
        self.metadata_limit = max(0, min(4, media_limit - background_limit - 1)) if metadata_limit is None else metadata_limit
        # Retain old legal small configurations; reserve up to two account media
        # credits when the existing heavy-vs-bulk margin permits it.
        self.account_support_limit = (account_media_limit - min(2, account_media_limit - account_limit)
                                      if account_support_limit is None else account_support_limit)
        self.account_metadata_limit = (min(self.metadata_limit, self.account_support_limit)
                                       if account_metadata_limit is None else account_metadata_limit)
        if (not 0 <= self.metadata_limit < media_limit - background_limit or
                not 0 <= self.account_metadata_limit <= self.metadata_limit or
                not account_limit <= self.account_support_limit <= account_media_limit or
                self.account_metadata_limit > self.account_support_limit):
            raise ValueError('Invalid supporting work limits')
        self.lock = threading.Lock()
        self.local = threading.local()
        self.media = self.background = self.metadata = 0
        self.accounts = {}
        self.background_accounts = {}
        self.metadata_accounts = {}
        self.rejections = {}

    @classmethod
    def server_capacity(cls):
        #48 workers: supporting work<=32 leaves8 media and8 control workers.
        # One account gets12 supporting credits, reserving4 of its16 for media.
        # Existing SSE limits remain8 globally/4 per account.
        return cls(media_limit=40, background_limit=20, account_limit=10, account_media_limit=16,
                   metadata_limit=12, account_metadata_limit=8, account_support_limit=12)

    def health(self):
        with self.lock:
            return {'limits': {'classified': self.media_limit, 'background': self.background_limit,
                               'metadata': self.metadata_limit, 'per_account': self.account_media_limit,
                               'background_per_account': self.account_limit,
                               'metadata_per_account': self.account_metadata_limit,
                               'supporting_per_account': self.account_support_limit},
                    'active': {'classified': self.media, 'background': self.background, 'metadata': self.metadata},
                    'rejections': dict(self.rejections)}

    def _reject(self, reason, active, limit):
        # Called only under self.lock. Closed reason names, no account/URL data.
        self.rejections[reason] = self.rejections.get(reason, 0) + 1
        raise PlaybackWorkBusy(reason, active, limit)

    def _support(self, account):
        return self.background_accounts.get(account, 0) + self.metadata_accounts.get(account, 0)

    def _bind(self, lease, account):
        if account is None: return
        if type(account) is not int or account <= 0: raise ValueError('Invalid admission account')
        if lease['account'] is not None:
            if lease['account'] != account: raise ValueError('Work account changed')
            return
        if lease['scope'] == 'events':
            lease['account'] = account
            return
        supporting = lease['background'] or lease['scope'] == 'metadata'
        if self.accounts.get(account, 0) >= self.account_media_limit: self._reject('account_classified', self.accounts.get(account, 0), self.account_media_limit)
        if supporting and self._support(account) >= self.account_support_limit: self._reject('account_supporting', self._support(account), self.account_support_limit)
        if lease['background'] and self.background_accounts.get(account, 0) >= self.account_limit: self._reject('account_background', self.background_accounts.get(account, 0), self.account_limit)
        if lease['scope'] == 'metadata' and self.metadata_accounts.get(account, 0) >= self.account_metadata_limit: self._reject('account_metadata', self.metadata_accounts.get(account, 0), self.account_metadata_limit)
        self.accounts[account] = self.accounts.get(account, 0) + 1
        lease['account_counted'] = True
        if lease['background']:
            self.background_accounts[account] = self.background_accounts.get(account, 0) + 1
            lease['counted'] = True
        if lease['scope'] == 'metadata':
            self.metadata_accounts[account] = self.metadata_accounts.get(account, 0) + 1
            lease['metadata_counted'] = True
        lease['account'] = account

    def bind(self, account):
        lease = getattr(self.local, 'lease', None)
        if lease is not None:
            with self.lock: self._bind(lease, account)

    @contextmanager
    def admit(self, kind, account=None):
        if kind not in ('media', 'background', 'events', 'metadata'): raise ValueError('Invalid work class')
        if kind == 'metadata' and self.metadata_limit == 0: kind = 'background'
        scope = kind if kind in ('events', 'metadata') else 'ordinary'
        lease = getattr(self.local, 'lease', None)
        owner = lease is None
        if owner:
            lease = dict(background=False, account=None, counted=False, account_counted=False,
                         metadata_counted=False, scope=scope)
        added_background = added_metadata = False
        with self.lock:
            if lease['scope'] != scope: raise ValueError('Work class changed')
            if account is not None and (type(account) is not int or account <= 0): raise ValueError('Invalid admission account')
            if account is not None and lease['account'] is not None and account != lease['account']: raise ValueError('Work account changed')
            if owner and self.media >= self.media_limit: self._reject('global_classified', self.media, self.media_limit)
            if owner and scope == 'metadata':
                if self.metadata >= self.metadata_limit: self._reject('global_metadata', self.metadata, self.metadata_limit)
                self.metadata += 1; added_metadata = True
            if kind in ('background', 'events') and not lease['background']:
                uid = lease['account'] if lease['account'] is not None else account
                if self.background >= self.background_limit: self._reject('global_background', self.background, self.background_limit)
                if scope != 'events' and uid is not None:
                    if self.background_accounts.get(uid, 0) >= self.account_limit: self._reject('account_background', self.background_accounts.get(uid, 0), self.account_limit)
                    if self._support(uid) >= self.account_support_limit: self._reject('account_supporting', self._support(uid), self.account_support_limit)
                self.background += 1; lease['background'] = added_background = True
                if lease['account'] is not None and scope != 'events':
                    self.background_accounts[lease['account']] = self.background_accounts.get(lease['account'], 0) + 1
                    lease['counted'] = True
            try: self._bind(lease, account)
            except BaseException:
                if added_background: self.background -= 1; lease['background'] = False
                if added_metadata: self.metadata -= 1
                raise
            if owner: self.media += 1; self.local.lease = lease
        try: yield
        finally:
            with self.lock:
                if added_background:
                    self.background -= 1; lease['background'] = False
                    if lease['counted']:
                        uid = lease['account']; self.background_accounts[uid] -= 1
                        if not self.background_accounts[uid]: del self.background_accounts[uid]
                        lease['counted'] = False
                if added_metadata:
                    self.metadata -= 1
                    if lease['metadata_counted']:
                        uid = lease['account']; self.metadata_accounts[uid] -= 1
                        if not self.metadata_accounts[uid]: del self.metadata_accounts[uid]
                        lease['metadata_counted'] = False
                if owner:
                    if lease['account_counted']:
                        uid = lease['account']; self.accounts[uid] -= 1
                        if not self.accounts[uid]: del self.accounts[uid]
                    self.media -= 1; self.local.lease = None


def request_work(method, path):
    # Only fixed server routes select a class. No caller header elevates work.
    if method == 'GET' and path == '/api/v1/listening/events': return 'events'
    if method in ('GET', 'HEAD') and (path in {
        '/api/v1/native/catalog', '/api/v1/native/library', '/api/v1/native/library/detail',
        '/api/v1/native/favorites', '/api/v1/native/playlists', '/api/v1/native/playback/queue',
    } or path.startswith('/api/v1/tracks/') and path.removeprefix('/api/v1/tracks/').isascii()
          and path.removeprefix('/api/v1/tracks/').isdigit()):
        return 'metadata'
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
    }: return None
    if path.startswith('/api/v1/stream/') or path.startswith('/api/v1/audiobooks/stream/'): return 'media'
    return 'background'
