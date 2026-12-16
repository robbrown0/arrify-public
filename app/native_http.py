"""Additive native auth transport; legacy web routes retain their contract."""
import secrets
import re
from .native_auth import NativeError, NativeSessions
from .http_client import rate_limit_client
from .native_catalog import page as catalog_page
from .native_playback import playback, snapshot, queue_page
from . import native_library
from .library import PlaybackConflict
from .control_denials import control_denials

PREFIX = '/api/v1/native/'


def dispatch(handler, path, data=None):
    if not path.startswith(PREFIX):
        return False
    request_id = secrets.token_hex(12)
    headers = {'Cache-Control': 'no-store', 'Pragma': 'no-cache', 'X-Request-ID': request_id}
    a = handler.server.accounts
    service = NativeSessions(a)
    try:
        if re.fullmatch(PREFIX+r'music-downloads/audio/[1-9][0-9]*',path) and data is None:
            from .native_music_downloads import NativeMusicDownloads
            NativeMusicDownloads(handler.server).serve(handler,int(path.rsplit('/',1)[1]))
            return True
        if path == PREFIX + 'capabilities' and data is None:
            result = service.capabilities()
            if getattr(handler.server, 'native_media', None):
                result['features'] += ['native_media_manifest_v1', 'native_catalog_v1', 'native_playback_v1', 'native_library_v1', 'native_queue_v1', 'native_favorites_v1', 'native_live_activity_v1', 'cached_playback_v1', 'native_playlist_edit_v1', 'native_music_downloads_v1', 'native_downloaded_playback_v1', 'native_sound_v1', 'account_tagged_songs_v1', 'stable_media_revisions_v1']
                result['features'] += ['song_shares_v1']
                result['media_profiles'] = ['original', 'aac', 'mp3']
                result['media_leveling_modes'] = ['off']
                result['native_prefetch_tracks'] = 3
        elif path == PREFIX + 'account/delete' and data is not None:
            try:a.rate_limit(('account-delete', rate_limit_client(handler)), 5, 900)
            except ValueError:raise NativeError(429, 'rate_limited', 'Too many attempts. Try again later.') from None
            token, kind = handler.token()
            authenticated = bool(token) and kind == 'native'
            fields = {'password', 'confirm'} if authenticated else {'username', 'password', 'confirm'}
            if not isinstance(data, dict) or set(data) != fields or data.get('confirm') is not True:
                raise NativeError(400, 'invalid_request', 'Confirm permanent account deletion.')
            uid = None
            if authenticated:
                try:uid = a.identity(token, 'native')['id']
                except PermissionError:raise NativeError(401, 'unauthenticated', 'Sign in again or delete using your username and password.') from None
            try:
                result = a.delete_account(data['password'], user_id=uid, username=data.get('username'))
            except PermissionError as exc:raise NativeError(403, 'verification_failed', str(exc)) from None
            uid = result.pop('_erased_id')
            from .account_deletion import finish_runtime_erasure
            finish_runtime_erasure(handler.server,uid)
        elif path == PREFIX + 'register' and data is not None:
            try:a.rate_limit(('native-register', rate_limit_client(handler)), 5, 900)
            except ValueError:raise NativeError(429, 'rate_limited', 'Too many attempts. Try again later.') from None
            if not isinstance(data, dict) or set(data) != {'username', 'password', 'email'}:
                raise NativeError(400, 'invalid_request', 'Provide a username, email and password.')
            try:result = a.register_public(data['username'], data['password'], data['email'])
            except ValueError as exc:raise NativeError(400, 'invalid_registration', str(exc)) from None
        elif path == PREFIX + 'server-proof'  and data is not None:
            try:a.rate_limit(('server-proof', rate_limit_client(handler)), 120, 60)
            except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
            if not isinstance(data,dict) or set(data) != {'nonce'}:raise NativeError(400, 'invalid_request', 'Invalid server verification request.')
            from .server_identity import identity
            result = identity(a).proof(service.capabilities()['server_id'], data['nonce'])
        elif path in (PREFIX + 'sessions', PREFIX + 'refresh') and data is not None:
            try:
                a.rate_limit(('native-auth', rate_limit_client(handler), path), 60 if path.endswith('refresh') else 12, 900)
            except ValueError:
                headers['Retry-After'] = '900'
                raise NativeError(429, 'rate_limited', 'Too many attempts. Try again later.') from None
            if path.endswith('refresh'):
                result = service.refresh(data.get('refresh_token'), data.get('attempt_id'))
            else:
                try:
                    result = service.login(data)
                except ValueError as exc:
                    if str(exc).startswith('Sign-in is busy'):
                        headers['Retry-After'] = '1'
                        raise NativeError(503, 'sign_in_busy', 'Sign-in is busy. Try again.') from None
                    raise NativeError(401, 'invalid_credentials', 'Invalid credentials.') from None
        elif path == PREFIX + 'remote-media/extension' and data is not None:
            result = handler.server.live_activities.remote_media.dispatch(handler.headers.get('X-Arrify-Control-Grant', ''), data)
        elif path in (PREFIX + 'sessions', PREFIX + 'sessions/revoke', PREFIX + 'playback/manifest', PREFIX + 'catalog', PREFIX + 'playback', PREFIX + 'playback/queue', PREFIX + 'library', PREFIX + 'library/detail', PREFIX + 'favorites', PREFIX + 'live-activity', PREFIX + 'remote-media', PREFIX + 'remote-media/discovery', PREFIX + 'local-presence', PREFIX + 'playlists', PREFIX + 'music-downloads/manifest', PREFIX + 'music-downloads/playback', PREFIX + 'sound', PREFIX + 'sound/leveling', PREFIX + 'tagged-songs', PREFIX + 'song-shares', PREFIX + 'song-shares/resolve'):
            token, kind = handler.token()
            if kind != 'native':
                raise NativeError(401, 'unauthenticated', 'A bearer token is required.')
            try:
                user = a.identity(token, kind)
            except PermissionError:
                raise NativeError(401, 'unauthenticated', 'Sign in again.') from None
            work=getattr(handler.server,'playback_work',None)
            if work:work.bind(user['id'])
            if getattr(handler, 'headers', {}).get('X-Arrify-Foreground') == '1':
                service.activity(token)
            if path in (PREFIX + 'song-shares', PREFIX + 'song-shares/resolve') and data is not None:
                try:a.rate_limit(('song-shares',user['id']),60,60)
                except ValueError:raise NativeError(429,'rate_limited','Retry shortly.') from None
                from . import song_shares
                def authorize_share():
                    try:a.identity(token,'native')
                    except PermissionError:raise NativeError(401,'unauthenticated','Sign in again.') from None
                result=(song_shares.resolve_for_account(handler.server,data) if path.endswith('/resolve') else
                        song_shares.create(handler.server,user['id'],data,authorize_share))
            elif path == PREFIX + 'tagged-songs':
                try:a.rate_limit(('account-tagged-songs',user['id']),300,60)
                except ValueError:
                    headers['Retry-After']='60';raise NativeError(429,'rate_limited','Retry shortly.') from None
                from . import tagged_songs
                result=(tagged_songs.page(a,user['id'],handler.path) if data is None else
                        tagged_songs.synchronize(a,user['id'],data,lambda:a.identity(token,'native')))
            elif path == PREFIX + 'sound':
                if data is not None:
                    if not isinstance(data,dict) or set(data)!={'leveling','gapless'}:raise NativeError(400,'invalid_request','Choose sound preferences.')
                    try:a.rate_limit(('sound-settings',user['id']),30,900)
                    except ValueError:
                        headers['Retry-After']='900';raise NativeError(429,'rate_limited','Retry shortly.') from None
                result=handler.server.sound.preferences(user['id'],data)
            elif path == PREFIX + 'sound/leveling' and data is None:
                try:a.rate_limit(('sound-analysis',user['id']),180,900)
                except ValueError:
                    headers['Retry-After']='900';raise NativeError(429,'rate_limited','Retry shortly.') from None
                from .native_sound import leveling
                result=leveling(handler.server,user['id'],token,handler.path)
            elif path == PREFIX + 'music-downloads/playback':
                try:a.rate_limit(('native-downloaded-playback',user['id']),180,60)
                except ValueError:raise NativeError(429,'rate_limited','Retry shortly.') from None
                from .native_downloaded_playback import reconcile,observe
                def authorize_downloaded_playback():
                    try:a.identity(token,'native')
                    except PermissionError:raise NativeError(401,'unauthenticated','Sign in again.') from None
                result=(observe(handler.server.listening,user['id']) if data is None else
                        reconcile(handler.server.listening,handler.server.library,user['id'],data,authorize_downloaded_playback))
            elif path == PREFIX + 'music-downloads/manifest' and data is not None:
                try:a.rate_limit(('native-music-downloads',user['id']),120,60)
                except ValueError:raise NativeError(429,'rate_limited','Retry shortly.') from None
                from .native_music_downloads import NativeMusicDownloads
                result=NativeMusicDownloads(handler.server).manifest(user['id'],token,data)
            elif path == PREFIX + 'remote-media/discovery' and data is None:
                result = handler.server.live_activities.remote_media.discovery(user['id'])
            elif path == PREFIX + 'remote-media' and data is not None:
                result = handler.server.live_activities.remote_media.create(user['id'], token, data)
            elif path == PREFIX + 'local-presence':
                try:a.rate_limit(('native-presence', user['id']), 120, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                with a.lock:
                    result = handler.server.live_activities.local_presence.dispatch(user['id'], token, data, handler.server.listening.state(user['id'])['listening'])
            elif path == PREFIX + 'live-activity':
                try:a.rate_limit(('native-live-activity', user['id']), 30, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = handler.server.live_activities.dispatch(user['id'], token, data, handler)
            elif path == PREFIX + 'playlists' and data is not None:
                try:a.rate_limit(('native-playlists', user['id']), 30, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = native_library.edit_playlist(handler.server.library, a, user['id'], data)
            elif path == PREFIX + 'favorites':
                try:a.rate_limit(('native-favorites', user['id']), 120, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = native_library.favorites(handler.server.library, a, user['id'], data)
            elif path == PREFIX + 'catalog' and data is None:
                try:a.rate_limit(('native-catalog', user['id']), 180, 60)
                except ValueError:
                    headers['Retry-After'] = '60'
                    raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = catalog_page(handler.server.library, handler.path, a, user['id'])
            elif path in (PREFIX + 'library', PREFIX + 'library/detail') and data is None:
                try:a.rate_limit(('native-library', user['id']), 120, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                if path.endswith('/detail'):
                    result = native_library.detail(handler.server.library, a, user['id'], handler.path)
                else:
                    result = native_library.overview(handler.server.library, a, user['id'])
            elif path == PREFIX + 'playback/queue' and data is None:
                try:a.rate_limit(('native-queue', user['id']), 180, 60)
                except ValueError:raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = queue_page(handler.server.listening, user['id'], handler.path)
            elif path == PREFIX + 'playback':
                if data is not None and 'cached_transition_id' in data:
                    from .native_playback import cached_playback
                    # Same-owner selection cannot acquire or renew a remote
                    # control grant. Source preparation runs outside a.lock.
                    def authorize_cached():
                        try: current = a.identity(token, kind)
                        except PermissionError:
                            raise NativeError(401, 'unauthenticated', 'Sign in again.') from None
                        if not current or current['id'] != user['id']:
                            raise NativeError(401, 'unauthenticated', 'Sign in again.')
                    result = cached_playback(handler.server.listening, handler.server.library, user['id'], data,
                                             authorize=authorize_cached)
                else:
                    expanded = data is not None and data.get('action') == 'play' and 'source' in data
                    if expanded:
                        data = native_library.expand_playback(handler.server.library, a, user['id'], data)
                    with a.lock:
                        before = snapshot(handler.server.listening.state(user['id'])) if data is not None else {}
                        result = snapshot(handler.server.listening.command(user['id'], data)) if expanded else playback(handler.server.listening, user['id'], data)
                        live = getattr(handler.server, 'live_activities', None)
                        if live and data is not None:
                            live.local_presence.acquired(user['id'], token, before, result, data)
            elif path.endswith('/manifest') and data is not None:
                try:a.rate_limit(('native-manifest', user['id']), 120, 60)
                except ValueError:
                    headers['Retry-After'] = '60'
                    raise NativeError(429, 'rate_limited', 'Retry shortly.') from None
                result = handler.server.native_media.manifest(user['id'], token, data)
            elif path.endswith('/revoke') and data is not None:
                result = service.revoke(user['id'], data.get('session_id'))
            elif path.endswith('/sessions') and data is None:
                result = service.sessions(user['id'])
            else:
                raise NativeError(405, 'method_not_allowed', 'Method not allowed.')
        else:
            raise NativeError(404, 'not_found', 'Endpoint not found.')
        handler.json(result, extra=headers)
    except PlaybackConflict as exc:
        handler.json({'error': {'code': 'playback_changed', 'message': str(exc), 'request_id': request_id}}, 409, headers)
    except (ValueError, LookupError, TypeError):
        handler.json({'error': {'code': 'invalid_request', 'message': 'Invalid library request.', 'request_id': request_id}}, 400, headers)
    except PermissionError:
        control_denials.record(path, data, 403, 'account_unavailable')
        handler.json({'error': {'code': 'account_unavailable', 'message': 'Account access is unavailable.', 'request_id': request_id}}, 403, headers)
    except NativeError as exc:
        control_denials.record(path, data, exc.status, exc.code, exc.diagnostic_reason)
        if exc.status == 401:
            headers['WWW-Authenticate'] = 'Bearer realm="Arrify"'
        handler.json({'error': {'code': exc.code, 'message': exc.message, 'request_id': request_id}}, exc.status, headers)
    return True


def error(handler, status, code, message):
    request_id = secrets.token_hex(12)
    handler.json({'error': {'code': code, 'message': message, 'request_id': request_id}}, status,
                 {'Cache-Control': 'no-store', 'X-Request-ID': request_id})
