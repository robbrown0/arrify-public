"""Opt-in SMAPI content service. Sonos owns native finite playback queues."""
import base64
import hashlib
import json
import logging
import os
import re
import secrets
import sys
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as E
from .playlists import Playlists
from .sonos_auth import SonosAuth, SonosAuthError
from .sonos_media import SonosMedia
from .sonos_search import CATEGORIES as SEARCH_CATEGORIES, page as search_page

SOAP = 'http://schemas.xmlsoap.org/soap/envelope/'
NS = 'http://www.sonos.com/Services/1.1'
MAX_REQUEST = 128 * 1024
OPERATIONS = frozenset(('getAppLink', 'getDeviceAuthToken', 'refreshAuthToken',
                       'getMetadata', 'search', 'getLastUpdate', 'getUserInfo',
                       'getExtendedMetadata', 'getExtendedMetadataText',
                       'getMediaMetadata', 'getMediaURI', 'reportAccountAction'))
LOG = logging.getLogger(__name__)
STARTUP_OPERATIONS = frozenset(('getAppLink', 'getDeviceAuthToken', 'getUserInfo',
                               'refreshAuthToken', 'reportAccountAction'))
CLIENT_TYPES = frozenset(('controller', 'player', 'cloud', 'other'))
ROOT_COLLECTIONS = (
    ('tracks', 'Songs', 'trackList'), ('artists', 'Artists', 'container'),
    ('albums', 'Albums', 'albumList'), ('playlists', 'Playlists', 'container'),
    ('channels', 'Channels', 'container'),
)


def client_type(user_agent):
    """A bounded diagnostic hint, never an authentication or routing decision."""
    if not isinstance(user_agent, str) or len(user_agent) > 512:
        return 'other'
    agent = user_agent.casefold()
    if any(token in agent for token in ('icru', 'acr_', 'mdcr', 'wdcr', 'sonosapp/')):
        return 'controller'
    if 'sonos/' in agent and any(token in agent for token in ('iphone', 'ipad', 'android', 'macintosh', 'windows')):
        return 'controller'
    if 'sonos/' in agent and re.search(r'\((?:zp[a-z0-9]+|s[0-9]{1,3})\)', agent):
        return 'player'
    if any(token in agent for token in ('sonoscloud/', 'sonos-cloud/', 'sonos cloud/', 'sonos-smapi/')):
        return 'cloud'
    return 'other'


def callback_service_id(callback):
    """Extract only a numeric SID; do not retain the callback or encoded state."""
    if (not isinstance(callback, str) or not 1 <= len(callback) <= 2048
            or any(ord(char) < 33 or ord(char) == 127 for char in callback)):
        return None
    try:
        parsed = urlsplit(callback)
        if (not re.fullmatch(r'sonos(?:-[12](?:-(?:alpha|beta|dev))?)?', parsed.scheme)
                or parsed.netloc != 'x-callback-url' or parsed.fragment
                or parsed.path not in ('/addAccount', '/reauthorizeAccount')):
            return None
        query = parse_qs(parsed.query, keep_blank_values=True, strict_parsing=True, max_num_fields=16)
        if len(query.get('state', ())) != 1:
            return None
        state = parse_qs(query['state'][0], keep_blank_values=True, strict_parsing=True, max_num_fields=16)
        if len(state.get('sid', ())) != 1 or not re.fullmatch(r'[1-9][0-9]{0,9}', state['sid'][0]):
            return None
        sid = int(state['sid'][0])
        return sid if sid <= 2147483647 else None
    except (TypeError, ValueError):
        return None


def startup_log(action, status, client, *, link_state=None, service_id=None):
    if action not in STARTUP_OPERATIONS:
        return
    # All fields are allowlisted labels/numbers. Never log SOAP arguments,
    # callbacks, device identifiers, credentials, or raw HTTP headers.
    LOG.warning('Sonos SMAPI startup: operation=%s status=%d client=%s link=%s service_id=%s',
                action, status if status in (200, 401, 500) else 500,
                client if client in CLIENT_TYPES else 'other',
                link_state if link_state in ('issued', 'reused') else '-',
                service_id if type(service_id) is int and 1 <= service_id <= 2147483647 else '-')


def element(parent, tag, value):
    values = value if isinstance(value, list) else [value]
    for value in values:
        node = E.SubElement(parent, '{' + NS + '}' + tag)
        if isinstance(value, dict):
            for key, child in value.items():
                if tag == 'mediaCollection' and key == 'readOnly':
                    node.set(key, str(child).lower())
                else:
                    element(node, key, child)
        else:
            node.text = str(value).lower() if isinstance(value, bool) else str(value)


def reply(action, data):
    root = E.Element('{' + SOAP + '}Envelope')
    body = E.SubElement(root, '{' + SOAP + '}Body')
    response = E.SubElement(body, '{' + NS + '}' + action + 'Response')
    # This notification's response has an empty complexType in the Sonos WSDL.
    if action != 'reportAccountAction':
        if action == 'search' and '_search_order' in data:
            # The All category mixes object types. Preserve its page order in
            # XML instead of regrouping collections and tracks by dictionary key.
            result = E.SubElement(response, '{' + NS + '}searchResult')
            for key in ('index', 'count', 'total'):
                element(result, key, data[key])
            for key, row in data['_search_order']:
                element(result, key, row)
        else:
            element(response, action + 'Result', data)
    return E.tostring(root, encoding='utf-8', xml_declaration=True)


def fault(code, data=None):
    root = E.Element('{' + SOAP + '}Envelope')
    body = E.SubElement(root, '{' + SOAP + '}Body')
    node = E.SubElement(body, '{' + SOAP + '}Fault')
    E.SubElement(node, 'faultcode').text = 'Client.' + code
    E.SubElement(node, 'faultstring').text = 'Arrify could not complete this Sonos request.'
    if data is not None:
        detail = E.SubElement(node, 'detail')
        element(detail, 'refreshAuthTokenResult', data)
    elif code in ('NOT_LINKED_RETRY', 'NOT_LINKED_FAILURE'):
        detail = E.SubElement(node, 'detail')
        element(detail, 'ExceptionInfo', code)
        element(detail, 'SonosError', '5' if code == 'NOT_LINKED_RETRY' else '6')
    return E.tostring(root, encoding='utf-8', xml_declaration=True)


def parse(raw, soap_action):
    if (not isinstance(soap_action, str) or not isinstance(raw, bytes) or not 1 <= len(raw) <= MAX_REQUEST or b'\x00' in raw
            or b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper()):
        raise ValueError('Invalid Sonos request.')
    root = E.fromstring(raw)
    body = root.find('{' + SOAP + '}Body')
    if root.tag != '{' + SOAP + '}Envelope' or body is None or len(body) != 1:
        raise ValueError('Invalid Sonos request.')
    node = body[0]
    action = node.tag.removeprefix('{' + NS + '}')
    if node.tag != '{' + NS + '}' + action or soap_action.strip('"') != NS + '#' + action:
        raise ValueError('Invalid Sonos operation.')
    args = {}
    for child in node:
        key = child.tag.removeprefix('{' + NS + '}')
        if child.tag != '{' + NS + '}' + key or key in args or len(child):
            raise ValueError('Invalid Sonos arguments.')
        args[key] = child.text or ''
    credentials = root.find('{' + SOAP + '}Header/{' + NS + '}credentials/{' + NS + '}loginToken')
    login = {key: credentials.findtext('{' + NS + '}' + key, '') for key in ('token', 'key', 'householdId')} if credentials is not None else {}
    return action, args, login


class SonosService:
    def __init__(self, server, public_origin, *, now=None):
        self.s, self.a = server, server.accounts
        self.auth = SonosAuth(self.a, public_origin, **({'now': now} if now else {}))
        self.playback = SonosMedia(server, self.auth)
        from .sonos_artwork import SonosArtwork
        self.artwork = SonosArtwork(self.auth.origin)
        self.prefix = self.auth.namespace[:16] + ':'
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS sonos_versions(
                scope TEXT PRIMARY KEY,user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
                fingerprint TEXT NOT NULL,version TEXT NOT NULL)''')
        from .sonos_radio import SonosRadio
        self.radio = SonosRadio(self)
        from .sonos_program_handoffs import SonosProgramHandoffs
        self.program_handoffs = SonosProgramHandoffs(self, clock=self.auth.now)
        from .sonos_reporting import SonosReporting
        self.reporting = SonosReporting(self)

    @classmethod
    def optional(cls, server):
        path = os.environ.get('ARRIFY_SONOS_CONFIG')
        if not path:
            return None
        try:
            from .alexa import read_private
            config = json.loads(read_private(path))
            if not isinstance(config, dict) or config.get('enabled') is not True:
                return None
            return cls(server, server.public_origin)
        except (ValueError, OSError, TypeError):
            print('Sonos integration is disabled: check its private configuration.', file=sys.stderr)
            return None

    def object_id(self, kind, value):
        encoded = base64.urlsafe_b64encode(str(value).encode()).decode().rstrip('=')
        result = self.prefix + kind + ':' + encoded
        if len(result) > 128:
            raise ValueError('Sonos object ID too long.')
        return result

    def close(self):
        self.playback.close()

    def unpack(self, value):
        if not isinstance(value, str) or len(value) > 128 or not value.startswith(self.prefix):
            raise LookupError('Unknown Sonos object.')
        kind, encoded = value[len(self.prefix):].split(':', 1)
        ident = base64.b64decode(encoded + '=' * (-len(encoded) % 4), altchars=b'-_', validate=True).decode()
        if self.object_id(kind, ident) != value:
            raise ValueError('Invalid Sonos object.')
        return kind, ident

    def rows(self):
        with self.s.library.index_lock:
            return [dict(row) for row in self.s.library.tracks.values()]

    @staticmethod
    def group_id(row, kind):
        value = row.get(kind + '_id')
        return str(value) if value and len(str(value)) <= 64 else hashlib.sha256(str(row.get(kind) or '').encode()).hexdigest()[:32]

    def track(self, user, tid, *, technical=False):
        row = self.playback.metadata(tid, technical=technical)
        # SMAPI requires each ID before its corresponding display label.
        details = {}
        for kind in ('artist', 'album'):
            if row.get(kind + '_id'):
                details[kind + 'Id'] = self.object_id(kind, row[kind + '_id'])
            details[kind] = row[kind]
        if 'duration' in row:
            details['duration'] = row['duration']
        details.update(albumArtURI=self.playback.media_url(user, tid, 'artwork'),
                       canPlay=True, canSkip=True, canAddToFavorites=True, canSeek=True)
        return {'id': self.object_id('track', tid), 'itemType': 'track', 'title': row['title'],
                'mimeType': 'audio/mpeg', 'trackMetadata': details}

    def collection(self, user, kind, ident, label, *, tid=None):
        result = {'id': self.object_id(kind, ident), 'itemType': {'playlist': 'playlist', 'curated': 'playlist', 'album': 'album', 'artist': 'artist'}[kind],
                  'title': str(label)[:200], 'canPlay': True, 'canEnumerate': True, 'readOnly': True}
        if tid is not None:
            result['_art_tid'] = tid
        return result

    def present_collections(self, user, entries):
        result = []
        for entry in entries:
            entry = dict(entry)
            tid = entry.pop('_art_tid', None)
            if tid is not None:
                entry['albumArtURI'] = self.playback.media_url(user, tid, 'artwork')
            result.append(entry)
        return result

    def visible_playlists(self, user):
        playlists = Playlists(self.a, self.s.library)
        return {p['id']: p for p in playlists.rows(user['id']) + playlists.rows(user['id'], 'shared')}

    def curated_collections(self):
        # Match Arrify's finite collection inventory. Personal station hiding
        # applies to channels, which remain in the separate radio namespace.
        return [dict(row) for row in self.s.library.collections()
                if row.get('section', 'playlists') in ('playlists', 'moods')
                and not row.get('hidden') and row.get('slug') != 'jazz-for-sleep'
                and isinstance(row.get('slug'), str)
                and re.fullmatch(r'[a-z0-9][a-z0-9-]{0,71}', row['slug'])]

    def curated_selection(self, slug):
        row = next((row for row in self.curated_collections() if row['slug'] == slug), None)
        if row is None:
            raise LookupError('Unknown Sonos curated collection.')
        return row

    def curated_ids(self, row):
        # Use the installed library's committed/cached selection helper. Do
        # not shuffle, deduplicate, scan files or borrow personal playlist IDs.
        ids = self.s.library.collection_ids(row['slug'])
        with self.s.library.index_lock:
            return [tid for tid in ids if type(tid) is int and tid in self.s.library.tracks]

    def curated_entry(self, user, row):
        # Library cover URLs require app login. Resolve only a known local
        # track reference, then mint the existing household-scoped Sonos URL.
        covers = [row.get('artwork')]
        if isinstance(row.get('artworks'), (list, tuple)):
            covers.extend(row['artworks'])
        tid = None
        for cover in covers:
            if not isinstance(cover, str) or len(cover) > 2048:
                continue
            try:
                parsed = urlsplit(cover)
            except ValueError:
                continue
            match = re.fullmatch(r'/api/v1/artwork/([0-9]+)', parsed.path)
            if parsed.scheme or parsed.netloc or not match:
                continue
            candidate = int(match[1])
            with self.s.library.index_lock:
                if candidate in self.s.library.tracks:
                    tid = candidate
                    break
        return self.collection(user, 'curated', row['slug'], row['name'], tid=tid)

    def last_update(self, user):
        curated = [self.a.digest(json.dumps([row['slug'], row['name'], row.get('section'),
            row.get('artwork'), row.get('artworks'), self.curated_ids(row)], separators=(',', ':')))
            for row in self.curated_collections()]
        fingerprints = {'catalog': [getattr(self.s.library, 'last_refresh_success', None), len(self.s.library.tracks),
                                    'browse-presentation:5', curated],
                        'favorites': [[(p['id'], p['edit_revision']) for p in self.visible_playlists(user).values()],
                                      self.radio.channels(user)]}
        result = {}
        with self.a.transaction():
            for kind, values in fingerprints.items():
                scope = kind if kind == 'catalog' else kind + ':' + str(user['id'])
                digest = self.a.digest(json.dumps(values, separators=(',', ':')))
                old = self.a.db.execute('SELECT * FROM sonos_versions WHERE scope=?', (scope,)).fetchone()
                version = old['version'] if old and old['fingerprint'] == digest else secrets.token_hex(16)
                self.a.db.execute('INSERT OR REPLACE INTO sonos_versions VALUES(?,?,?,?)',
                                  (scope, user['id'] if kind == 'favorites' else None, digest, version))
                result[kind] = version
        result['pollInterval'] = 120
        return result

    def folder(self, key, title, kind):
        result = {'id': key, 'itemType': kind}
        if key != 'tracks':
            result['displayType'] = 'arrifyGrid'
        result.update(title=title, canPlay=False,
                      albumArtURI=self.auth.origin + '/sonos-assets/category-' + key + '.png?v=browse-v1')
        return result

    def browse(self, user, ident, index=0, count=100, recursive=False, term=None):
        if type(index) is not int or type(count) is not int or not 0 <= index <= 1000000 or not 1 <= count <= 100:
            raise ValueError('Choose a bounded Sonos page.')
        if term is not None and ident in dict(SEARCH_CATEGORIES):
            return search_page(self, user, ident, term, index, count)
        entries, tracks = [], False
        rows = []
        if ident == 'root':
            entries = [self.folder(key, title, kind) for key, title, kind in ROOT_COLLECTIONS]
        elif ident == 'search':
            entries = [{'id': key, 'itemType': 'search', 'title': title} for key, title in SEARCH_CATEGORIES]
        elif ident in ('artists', 'albums'):
            rows = self.rows()
            kind = ident[:-1]
            groups = {}
            for row in rows:
                groups.setdefault(self.group_id(row, kind), row)
            entries = [self.collection(user, kind, key, row.get(kind) or 'Unknown ' + kind, tid=row['id']) for key, row in groups.items()]
        elif ident == 'playlists':
            personal = [self.collection(user, 'playlist', row['id'], row['name'],
                                        tid=row['track_ids'][0] if row['track_ids'] else None)
                        for row in self.visible_playlists(user).values()]
            personal.sort(key=lambda row: (row['title'].casefold(), row['id']))
            entries = [self.curated_entry(user, row) for row in self.curated_collections()] + personal
        elif ident in ('channels', 'stations'):
            programs = [self.radio.program(user, definition) for definition in self.radio.channels(user)]
            if term is not None:
                programs = [row for row in programs if term.casefold() in row['title'].casefold()]
            if ident == 'stations' or term is not None:
                programs.sort(key=lambda row: (row['title'].casefold(), row['id']))
            return {'index': index, 'count': len(programs[index:index + count]), 'total': len(programs),
                    'mediaMetadata': programs[index:index + count]}
        else:
            tracks = True
            if ident == 'tracks':
                rows = self.rows()
                ids = [row['id'] for row in sorted(rows, key=lambda row: (str(row.get('title', '')).casefold(), row['id']))]
            else:
                kind, selected = self.unpack(ident)
                if kind == 'playlist':
                    ids = Playlists(self.a, self.s.library).get(user['id'], int(selected))['track_ids']
                elif kind == 'curated':
                    ids = self.curated_ids(self.curated_selection(selected))
                elif kind in ('artist', 'album'):
                    rows = self.rows()
                    ids = [row['id'] for row in rows if self.group_id(row, kind) == selected]
                    if not ids:
                        raise LookupError('Unknown Sonos collection.')
                    if kind == 'artist' and not recursive:
                        albums = {}
                        selected_ids = set(ids)
                        for row in rows:
                            if row['id'] in selected_ids:
                                albums.setdefault(self.group_id(row, 'album'), row)
                        entries = [self.collection(user, 'album', key, row.get('album') or 'Unknown album', tid=row['id'])
                                   for key, row in albums.items()]
                        entries.sort(key=lambda row: (row['title'].casefold(), row['id']))
                        return {'index': index, 'count': len(entries[index:index + count]),
                                'total': len(entries), 'mediaCollection': self.present_collections(user, entries[index:index + count])}
                    selected_ids = set(ids)
                    selected_rows = {row['id']: row for row in rows if row['id'] in selected_ids}
                    def number(tid):
                        row = selected_rows[tid]
                        try:
                            return (str(row.get('album', '')).casefold() if kind == 'artist' else '',
                                    int(str(row.get('disc_number') or '1').split('/')[0]),
                                    int(str(row.get('track_number') or '0').split('/')[0]), tid)
                        except ValueError:
                            return ('', 0, 0, tid)
                    ids.sort(key=number)
                else:
                    raise LookupError('Unknown Sonos container.')
            if term is not None:
                ids = [tid for tid in ids if term.casefold() in str(self.s.library.tracks[tid].get('title', '')).casefold()]
            total = len(ids)
            entries = [self.track(user, tid) for tid in ids[index:index + count]]
        if not tracks:
            if term is not None:
                entries = [row for row in entries if term.casefold() in row['title'].casefold()]
            if ident not in ('root', 'search', 'playlists'):
                entries.sort(key=lambda row: (row['title'].casefold(), row['id']))
            total = len(entries)
            entries = self.present_collections(user, entries[index:index + count])
        return {'index': index, 'count': len(entries), 'total': total,
                'mediaMetadata' if tracks else 'mediaCollection': entries}

    def extended(self, user, ident):
        folder = next((row for row in ROOT_COLLECTIONS if row[0] == ident), None)
        if folder:
            return {'mediaCollection': self.folder(folder[0], folder[1], folder[2])}
        kind, selected = self.unpack(ident)
        if kind == 'track':
            return {'mediaMetadata': self.track(user, int(selected), technical=True),
                    'relatedText': {'id': ident, 'type': 'ARRIFY_AUDIO_FORMAT'}}
        if kind == 'channel':
            return {'mediaMetadata': self.radio.program(user, self.radio.definition(user, ident)),
                    'relatedText': {'id': ident, 'type': 'ARRIFY_AUDIO_FORMAT'}}
        if kind == 'alexa-program':
            try:
                return {'mediaMetadata': self.program_handoffs.program(user, ident),
                        'relatedText': {'id': ident, 'type': 'ARRIFY_AUDIO_FORMAT'}}
            except PermissionError:
                raise SonosAuthError() from None
        if kind == 'playlist':
            row = Playlists(self.a, self.s.library).get(user['id'], int(selected))
            result = self.collection(user, kind, selected, row['name'],
                                     tid=row['track_ids'][0] if row['track_ids'] else None)
        elif kind == 'curated':
            result = self.curated_entry(user, self.curated_selection(selected))
        elif kind in ('artist', 'album'):
            row = next((row for row in self.rows() if self.group_id(row, kind) == selected), None)
            if row is None:
                raise LookupError('Unknown Sonos collection.')
            result = self.collection(user, kind, selected, row.get(kind) or 'Unknown ' + kind, tid=row['id'])
        else:
            raise LookupError('Unknown Sonos item.')
        return {'mediaCollection': self.present_collections(user, [result])[0]}

    def request_identity(self, login, bearer=None, household_id=None):
        """Accept Sonos' configured HTTP token transport with the same fences."""
        if bearer is None:
            return self.auth.identity(login.get('token'), login.get('householdId'))
        households = list(dict.fromkeys(value for value in (login.get('householdId'), household_id) if value))
        user = (self.auth.identity(bearer, households[0]) if households
                else self.auth.bearer_identity(bearer))
        for household in households[1:]:
            if self.auth.identity(bearer, household) != user:
                raise SonosAuthError()
        if login.get('token') and self.auth.identity(login['token'], login.get('householdId')) != user:
            raise SonosAuthError()
        return user

    def dispatch(self, raw, soap_action, *, playback_id='smapi', client='other', bearer=None, household_id=None):
        action = 'unknown'
        diagnostics, service_id = {}, None
        try:
            action, args, login = parse(raw, soap_action)
            if action == 'getAppLink':
                service_id = callback_service_id(args.get('callbackPath'))
                result = {'authorizeAccount': {'appUrlStringId': 'ARRIFY_LINK',
                                              'deviceLink': self.auth.begin(args.get('householdId'))}}
            elif action == 'getDeviceAuthToken':
                result = self.auth.poll(args.get('linkCode'), args.get('linkDeviceId'), args.get('householdId'),
                                        diagnostics=diagnostics)
            elif action == 'refreshAuthToken':
                result = self.auth.refresh(login.get('key'), login.get('householdId'))
            elif action == 'reportAccountAction':
                if args != {'type': 'addAccount'}:
                    raise ValueError('Unsupported Sonos account notification.')
                # An informational callback may omit credentials. Acknowledging
                # it grants no access and does not establish installed/playing
                # state; only authenticated requests can use the account.
                result = None
            else:
                try:
                    user = self.request_identity(login, bearer, household_id)
                except SonosAuthError as error:
                    if (error.code == 'AuthTokenExpired' or error.reason == 'access-token-unknown') and login.get('key'):
                        startup_log(action, 500, client)
                        try:
                            renewed = self.auth.refresh(login['key'], login['householdId'])
                        except SonosAuthError:
                            # A supplied refresh key that fails validation is
                            # a terminal link failure, even with a bearer header.
                            return 500, fault('AuthTokenExpired')
                        return 500, fault('TokenRefreshRequired', renewed)
                    raise
                if action in ('getMetadata', 'search'):
                    term = args.get('term') if action == 'search' else None
                    if action == 'search' and (term is None or not 1 <= len(term) <= 200):
                        raise ValueError('Invalid Sonos search.')
                    result = self.browse(user, args.get('id', 'root'), int(args.get('index', '0')),
                                         int(args.get('count', '100')), args.get('recursive') in ('true', '1'), term)
                    if action == 'search':
                        category = args.get('id') if args.get('id') in dict(SEARCH_CATEGORIES) else 'scoped'
                        LOG.warning('Sonos SMAPI search: category=%s count=%d total=%d client=%s',
                                    category, result['count'], result['total'], client if client in CLIENT_TYPES else 'other')
                elif action == 'getLastUpdate':
                    result = self.last_update(user)
                elif action == 'getUserInfo':
                    result = self.auth.user_info(user['id'])
                elif action == 'getExtendedMetadata':
                    result = self.extended(user, args.get('id'))
                elif action == 'getExtendedMetadataText':
                    metadata = next(iter(self.extended(user, args.get('id')).values()))
                    if args.get('type') == 'ARRIFY_AUDIO_FORMAT':
                        # Describe the delivered stream rather than the source
                        # file's quality; this path currently delivers MP3.
                        labels = {'audio/mpeg': 'MP3', 'audio/aac': 'AAC',
                                  'audio/flac': 'Lossless'}
                        result = 'Audio format: ' + labels.get(metadata.get('mimeType'), 'Unknown')
                    else:
                        result = metadata['title']
                elif action in ('getMediaMetadata', 'getMediaURI'):
                    kind, ident = self.unpack(args.get('id'))
                    if kind == 'channel' and action == 'getMediaMetadata':
                        result = self.radio.program(user, self.radio.definition(user, args['id']))
                        return 200, reply(action, result)
                    if kind == 'alexa-program' and action == 'getMediaMetadata':
                        try:
                            result = self.program_handoffs.program(user, args['id'])
                        except PermissionError:
                            raise SonosAuthError() from None
                        return 200, reply(action, result)
                    if kind != 'track':
                        raise LookupError('Unknown Sonos track.')
                    tid = int(ident)
                    if action == 'getMediaMetadata':
                        result = self.track(user, tid, technical=True)
                    else:
                        self.playback.metadata(tid)
                        result = self.playback.media_url(user, tid, 'audio', playback_id)
                else:
                    raise ValueError('Unsupported Sonos operation.')
            startup_log(action, 200, client, link_state=diagnostics.get('link_state'), service_id=service_id)
            return 200, reply(action, result)
        except SonosAuthError as error:
            # With request-header authentication Sonos cannot receive a SOAP
            # refresh key on ordinary calls. An expired bearer must be an HTTP
            # 401 so Sonos invokes refreshAuthToken and retries the request.
            # An older controller token may have been pruned after another
            # player refreshed. Challenge all ordinary bearer auth failures;
            # refreshAuthToken still validates the private key and household.
            status = 401 if bearer is not None and action not in (
                'getAppLink', 'getDeviceAuthToken', 'refreshAuthToken', 'reportAccountAction') else 500
            if error.code != 'NOT_LINKED_RETRY':
                LOG.warning('Sonos SMAPI rejected: operation=%s code=%s reason=%s',
                            action if action in OPERATIONS else 'unknown', error.code, error.reason)
                startup_log(action, status, client, service_id=service_id)
            return status, fault(error.code)
        except LookupError:
            startup_log(action, 500, client, service_id=service_id)
            LOG.warning('Sonos SMAPI rejected: operation=%s code=ItemNotFound',
                        action if action in OPERATIONS else 'unknown')
            return 500, fault('ItemNotFound')
        except (ValueError, TypeError, KeyError, E.ParseError, UnicodeError):
            startup_log(action, 500, client, service_id=service_id)
            LOG.warning('Sonos SMAPI rejected: operation=%s code=InvalidRequest',
                        action if action in OPERATIONS else 'unknown')
            return 500, fault('InvalidRequest')
