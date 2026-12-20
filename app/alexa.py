"""Opt-in Alexa linking and playback; no changes to native player ownership."""
import base64
import hmac
import json
import os
from pathlib import Path
import re
import stat
import sys
from urllib.parse import urlsplit
from .alexa_auth import AlexaAuth, OAuthError
from .alexa_playback import AlexaPlayback
from .alexa_sonos import SonosObserver
from .alexa_verify import RequestVerifier
from . import alexa_transport as transport


def read_private(path, maximum=16384):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'r') as stream:
        mode = os.fstat(stream.fileno()).st_mode
        if not stat.S_ISREG(mode) or mode & 0o077:
            raise ValueError('Alexa configuration must be private.')
        value = stream.read(maximum + 1)
        if len(value) > maximum:
            raise ValueError('Alexa configuration is too large.')
        return value


def configuration(value, public_origin):
    if not isinstance(value, dict) or value.get('enabled') is not True:
        raise ValueError('Alexa is disabled.')
    client = value.get('client_id', '')
    redirects = value.get('redirect_uris')
    if not isinstance(client, str) or not re.fullmatch(r'[A-Za-z0-9._-]{3,128}', client):
        raise ValueError('Invalid Alexa client.')
    if not isinstance(redirects, list) or not 1 <= len(redirects) <= 8:
        raise ValueError('Configure exact Amazon account-linking redirects.')
    for uri in redirects:
        if not isinstance(uri, str):
            raise ValueError('Invalid redirect URI.')
        parsed = urlsplit(uri)
        if (parsed.scheme != 'https' or parsed.netloc not in ('pitangui.amazon.com', 'layla.amazon.com', 'alexa.amazon.co.jp')
                or not re.fullmatch(r'/api/skill/link/[A-Za-z0-9_-]{3,128}', parsed.path)
                or parsed.query or parsed.fragment):
            raise ValueError('Only exact Amazon account-linking redirects are supported.')
    result = {'client_id': client, 'redirect_uris': redirects, 'origin': transport.origin(public_origin)}
    if 'sonos_players' in value:
        result['sonos_players'] = value['sonos_players']
    if value.get('sonos_continuity') is True:
        result['sonos_continuity'] = True
    if value.get('sonos_owned_queues') is True:
        # Queue ownership requires stable, freshly verified coordinator UUIDs.
        result.update(sonos_owned_queues=True, sonos_discovery=True)
    if value.get('sonos_discovery') is True:
        result['sonos_discovery'] = True
    if value.get('music_enabled') is True:
        result['music_enabled'] = True
        for key in ('music_catalog_file', 'music_relay_secret_file', 'music_allowed_servers'):
            if key in value:
                result[key] = value[key]
    if value.get('broker_secret_file'):
        secret = read_private(value['broker_secret_file']).strip()
        if not re.fullmatch(r'[A-Za-z0-9_-]{43,128}', secret):
            raise ValueError('Invalid publisher secret.')
        result['broker_secret'] = secret
        skill_id = value.get('skill_id', '')
        if not isinstance(skill_id, str) or not re.fullmatch(r'amzn1\.ask\.skill\.[A-Za-z0-9-]{8,128}', skill_id):
            raise ValueError('Configure the publisher skill ID.')
        result['skill_id'] = skill_id
    return result


class AlexaIntegration:
    def __init__(self, server, config):
        self.s, self.config = server, config
        self.auth = AlexaAuth(server.accounts, config)
        self.playback = AlexaPlayback(server, self.auth)
        try:
            self.sonos = SonosObserver(self.playback, self.auth.origin, config.get('sonos_players'))
        except ValueError:
            # Optional telemetry configuration cannot disable Alexa playback.
            self.sonos = SonosObserver(self.playback, self.auth.origin, None)
            print('Sonos playback reporting is disabled: check its private configuration.', file=sys.stderr)
        if config.get('sonos_discovery') is True:
            from .alexa_sonos_discovery import SonosDiscovery
            configured = self.sonos.configured
            self.sonos = SonosObserver(self.playback, self.auth.origin, None,
                discovery=SonosDiscovery([row['address'] for row in configured]))
        self.verifier = RequestVerifier(config['skill_id'], on_fetch=lambda:
            server.accounts.rate_limit(('alexa-certificate-fetch',), 12, 60)) if config.get('skill_id') else None
        self.sonos_continuity = None
        if config.get('sonos_owned_queues') is True and self.sonos.discovery:
            from .alexa_sonos_owned import OwnedSonosQueues
            self.sonos_continuity = OwnedSonosQueues(self.playback, self.sonos)
        elif config.get('sonos_continuity') is True and (self.sonos.players or self.sonos.discovery):
            from .alexa_sonos_continuity import SonosContinuity
            self.sonos_continuity = SonosContinuity(self.playback, self.sonos)
        self.music, self.music_relay = None, None
        if config.get('music_enabled') is True:
            try:
                from .alexa_music import NativeMusic
                from .alexa_music_relay import MusicRelayVerifier
                catalog = json.loads(read_private(config['music_catalog_file'], 4 * 1024 * 1024)) if config.get('music_catalog_file') else {}
                self.music = NativeMusic(self, catalog, allowed_servers=config.get('music_allowed_servers'))
                if config.get('music_relay_secret_file'):
                    secret = read_private(config['music_relay_secret_file']).strip()
                    if secret == config.get('broker_secret'):
                        raise ValueError('Use a dedicated native relay secret.')
                    self.music_relay = MusicRelayVerifier(server.accounts, secret)
            except (ValueError, OSError, TypeError):
                self.music, self.music_relay = None, None
                print('Native Alexa Music is disabled: check its private configuration.', file=sys.stderr)

    def perform(self, server, path, *, data, bearer):
        if server == self.auth.origin:
            try:
                user = self.auth.identity(bearer)
                self.s.accounts.rate_limit(('alexa-playback', user['id']), 180, 60)
                if self.sonos_continuity:
                    return 200, self.sonos_continuity.execute(bearer, data)
                return 200, self.playback.command(bearer, data)
            except OAuthError as error:
                return error.status, {'error': error.code}
            except ValueError as error:
                return 400, {'error': str(error)}
        return transport.request(server, path, data=data, bearer=bearer)

    @classmethod
    def optional(cls, server):
        path = os.environ.get('ARRIFY_ALEXA_CONFIG')
        if not path:
            return None
        try:
            return cls(server, configuration(json.loads(read_private(path)), server.public_origin))
        except (ValueError, OSError, TypeError):
            # An optional integration must not take existing playback offline.
            print('Alexa integration is disabled: check its private configuration.', file=sys.stderr)
            return None

    def public(self):
        return {'service': 'arrify', 'alexa_version': 1, 'enabled': True, 'origin': self.auth.origin,
                'broker': 'broker_secret' in self.config, 'client_id': self.config['client_id'],
                'redirect_uris': self.config['redirect_uris']}

    def broker(self, authorization, data):
        expected = self.config.get('broker_secret')
        if not expected:
            raise OAuthError('temporarily_unavailable', 503)
        try:
            if not isinstance(authorization, str) or len(authorization) > 1024 or not authorization.startswith('Basic '):
                raise ValueError()
            supplied = base64.b64decode(authorization[6:], validate=True).decode('ascii')
            wanted = self.config['client_id'] + ':' + expected
            if not hmac.compare_digest(supplied, wanted):
                raise ValueError()
        except (ValueError, UnicodeError):
            raise OAuthError('invalid_client', 401) from None
        grant = data.get('grant_type')
        if grant not in ('authorization_code', 'refresh_token'):
            raise OAuthError('unsupported_grant_type')
        key = 'code' if grant == 'authorization_code' else 'refresh_token'
        try:
            server, token = transport.unpack(data.get(key))
            forwarded = {'grant_type': grant, 'client_id': self.config['client_id'], key: token}
            if grant == 'authorization_code':
                if data.get('redirect_uri') not in self.config['redirect_uris']:
                    raise OAuthError('invalid_grant')
                forwarded.update(redirect_uri=data['redirect_uri'], code_verifier=data.get('code_verifier', ''))
            # Deliberately omit Amazon's Basic header and publisher secret.
            status, value = transport.request(server, '/api/v1/alexa/oauth/token', data=forwarded, form=True)
            if status != 200:
                raise OAuthError('invalid_grant' if status in (400, 401, 403) else 'temporarily_unavailable',
                                 400 if status in (400, 401, 403) else 503)
            if value.get('token_type', '').casefold() != 'bearer' or type(value.get('expires_in')) is not int or not 1 <= value['expires_in'] <= 3600:
                raise ValueError()
            if not re.fullmatch(r'[A-Za-z0-9_-]{43}', value.get('access_token', '')) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', value.get('refresh_token', '')):
                raise ValueError()
            return {'access_token': transport.envelope(server, value['access_token']),
                    'refresh_token': transport.envelope(server, value['refresh_token']),
                    'token_type': 'Bearer', 'expires_in': value['expires_in'], 'scope': 'music:play'}
        except OAuthError:
            raise
        except (ValueError, OSError, TypeError, KeyError):
            raise OAuthError('temporarily_unavailable', 503) from None
