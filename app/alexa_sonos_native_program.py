"""Validate a real native Sonos account reference without queue mutations.

This module sends no player commands. Its output is not transport permission:
callers still need a durable, one-use fresh user intent and unchanged target
source/topology before selecting a new program.
"""
from dataclasses import asdict, dataclass
import json
import re
import time
from urllib.parse import parse_qs, quote, unquote, urlencode, urlsplit
from xml.etree import ElementTree as E

DIDL = 'urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/'
UPNP = 'urn:schemas-upnp-org:metadata-1-0/upnp/'
DC = 'http://purl.org/dc/elements/1.1/'
RINCON = 'urn:schemas-rinconnetworks-com:metadata-1-0/'
REFERENCE = re.compile(r'SA_RINCON([1-9][0-9]{0,9})_X_#Svc([1-9][0-9]{0,9})-([a-f0-9]{8})-Token')
FRESH_SECONDS = 20


@dataclass(frozen=True)
class NativeProgramBinding:
    user_id: int
    family: str
    household_digest: str
    seeded_household_digest: str
    proof: str
    track: int
    role: str
    service_id: int
    serial: int
    query: tuple
    descriptor: str
    item_prefix: str
    parent_id: str
    restricted: str
    seen: float


def xml(raw):
    if (not isinstance(raw, str) or not 1 <= len(raw) <= 65536 or '\x00' in raw
            or '<!DOCTYPE' in raw.upper() or '<!ENTITY' in raw.upper()):
        raise ValueError('Invalid native program metadata.')
    root = E.fromstring(raw)
    if root.tag != '{' + DIDL + '}DIDL-Lite' or len(root) != 1 or root[0].tag != '{' + DIDL + '}item':
        raise ValueError('Ambiguous native program metadata.')
    return root[0]


def public_artwork(raw, origin):
    if not isinstance(raw, str) or not 1 <= len(raw) <= 1024:
        raise ValueError('Missing public program artwork.')
    uri, expected = urlsplit(raw), urlsplit(origin)
    params = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=2)
    if (uri.scheme != 'https' or uri.username is not None or uri.password is not None or uri.fragment
            or (uri.hostname, uri.port or 443) != (expected.hostname, expected.port or 443)
            or not re.fullmatch(r'/sonos-assets/[A-Za-z0-9_./-]{1,180}\.png', uri.path)
            or '..' in uri.path or not set(params) <= {'v'}
            or any(len(values) != 1 or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', values[0]) for values in params.values())):
        raise ValueError('Unverified public program artwork.')
    return raw


def capture(observer, position, media, base_household, *, expected_user_id, clock=time.time):
    """Bind actual native playback to its account seed and physical household.

    Sonos documents seeded household IDs for additional music accounts. The
    exact base household plus the observed descriptor seed must match the
    authenticated family; authentication never strips or normalizes a seed.
    """
    service = observer.service
    tid, user, proof, role = observer.current(position)
    if user['id'] != expected_user_id or not service.auth.family_valid(user['id'], user['family']):
        raise PermissionError('The native account does not match this user.')
    if (not isinstance(base_household, str) or not 1 <= len(base_household) <= 192
            or any(ord(char) < 32 or ord(char) == 127 for char in base_household)):
        raise ValueError('Invalid physical household.')
    uri = urlsplit(media.get('CurrentURI', ''))
    if uri.scheme != 'x-sonosapi-radio' or uri.netloc or uri.fragment:
        raise ValueError('Not an observed native radio program.')
    params = parse_qs(uri.query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
    if (set(params) != {'sid', 'sn', 'flags'} or any(len(values) != 1
            or not re.fullmatch(r'[0-9]{1,10}', values[0]) or int(values[0]) > 4294967295
            for values in params.values()) or int(params['sid'][0]) == 0):
        raise ValueError('Invalid native account transport reference.')
    object_id = unquote(uri.path)
    kind, key = service.unpack(object_id)
    if kind == 'alexa-program':
        store = getattr(service, 'program_handoffs', None)
        if store is None:
            raise PermissionError('The scoped native program is unavailable.')
        resolved = store.resolve(user, object_id)
        key = service.radio.channel_key(resolved['definition']['slug'])
        kind = 'channel'
    if kind != 'channel' or not re.fullmatch(r'[a-f0-9]{32}', key):
        raise ValueError('Not this server\'s native channel.')
    item = xml(media.get('CurrentURIMetaData', ''))
    if (set(item.attrib) != {'id', 'parentID', 'restricted'} or item.get('restricted') not in ('true', '1')
            or len(item) != 4 or any(len(child) for child in item)
            or {child.tag for child in item} != {'{' + DC + '}title', '{' + UPNP + '}class',
                '{' + DIDL + '}desc', '{' + UPNP + '}albumArtURI'}
            or item.findtext('{' + UPNP + '}class') != 'object.item.audioItem.audioBroadcast'):
        raise ValueError('Invalid native program metadata shape.')
    ident = unquote(item.get('id', ''))
    prefix = ident[:-len(object_id)] if ident.endswith(object_id) else ''
    parent = item.get('parentID', '')
    if not re.fullmatch(r'[a-fA-F0-9]{8}', prefix) or not 1 <= len(parent) <= 256:
        raise ValueError('The native metadata identifies another program.')
    descriptor = item.find('{' + DIDL + '}desc')
    reference = REFERENCE.fullmatch(descriptor.text or '')
    service_id = int(params['sid'][0])
    if (descriptor.attrib != {'id': 'cdudn', 'nameSpace': RINCON} or reference is None
            or int(reference[1]) != int(reference[2]) or int(reference[1]) != service_id * 256 + 7):
        raise ValueError('The native service account reference is unverified.')
    public_artwork(item.findtext('{' + UPNP + '}albumArtURI'), service.auth.origin)
    seeded = service.a.digest(base_household + '_' + reference[3])
    with service.a.lock:
        stored = service.a.db.execute('SELECT household FROM sonos_families WHERE family=?', (user['family'],)).fetchone()
    if stored is None or stored['household'] != seeded:
        raise PermissionError('The native account belongs to another household.')
    return NativeProgramBinding(user['id'], user['family'], service.a.digest(base_household), seeded,
        proof, tid, role, service_id, int(params['sn'][0]),
        tuple((key, values[0]) for key, values in params.items()), descriptor.text,
        prefix, parent, item.get('restricted'), clock())


def validate_reference(observer, binding, base_household, *, user_id, historical=False):
    """Validate an addressing receipt, never infer present receiver ownership."""
    service = observer.service
    if (not isinstance(binding, NativeProgramBinding) or user_id != binding.user_id
            or service.a.digest(base_household) != binding.household_digest
            or not service.auth.family_valid(binding.user_id, binding.family)):
        raise PermissionError('The native program binding is no longer current.')
    with service.a.lock:
        if historical:
            row = service.a.db.execute('''SELECT r.binding FROM sonos_program_accounts r
                JOIN sonos_families f ON f.family=r.family WHERE r.family=? AND r.uid=?
                AND r.household=? AND f.household=?''',
                (binding.family, user_id, binding.household_digest, binding.seeded_household_digest)).fetchone()
            if row is not None and json.loads(row['binding']) != json.loads(json.dumps(asdict(binding))):
                row = None
        else:
            row = service.a.db.execute('''SELECT 1 FROM sonos_media_links m JOIN sonos_families f ON f.family=m.family
                WHERE m.digest=? AND m.family=? AND m.track=? AND m.role=? AND f.household=?''',
                (binding.proof, binding.family, binding.track, binding.role, binding.seeded_household_digest)).fetchone()
    if row is None:
        raise PermissionError('The authenticated native media proof was revoked.')


def target(observer, binding, program, base_household, *, user_id, instance_id=None,
           canonical_base_id=None, account_reference=False, clock=time.time):
    """Build a reference from captured account values; send no transport write."""
    service, now = observer.service, clock()
    if not account_reference and (not isinstance(binding, NativeProgramBinding) or not 0 <= now - binding.seen < FRESH_SECONDS):
        raise PermissionError('The native playback observation is no longer fresh.')
    validate_reference(observer, binding, base_household, user_id=user_id, historical=account_reference)
    kind, key = service.unpack(canonical_base_id or program.get('id'))
    title = program.get('title')
    if (program.get('itemType') != 'program' or kind != 'channel' or not re.fullmatch(r'[a-f0-9]{32}', key)
            or not isinstance(title, str) or not 1 <= len(title) <= 200
            or any(ord(char) < 32 or ord(char) == 127 for char in title)):
        raise ValueError('Invalid selected native program.')
    artwork = public_artwork(program.get('streamMetadata', {}).get('logo'), service.auth.origin)
    if instance_id is not None:
        instance_kind, instance_key = service.unpack(instance_id)
        if (instance_kind != 'alexa-program' or not re.fullmatch(r'[a-f0-9]{32}', instance_key)
                or canonical_base_id is None or program.get('id') != instance_id):
            raise ValueError('Invalid scoped native program instance.')
        store = getattr(service, 'program_handoffs', None)
        if store is None:
            raise PermissionError('The scoped native program is unavailable.')
        resolved = store.resolve({'id': binding.user_id, 'family': binding.family}, instance_id, preparing=True)
        expected_base = service.object_id('channel', service.radio.channel_key(resolved['definition']['slug']))
        from .sonos_program_handoffs import scoped_program_label
        if canonical_base_id != expected_base or title != scoped_program_label(resolved['definition']['name']):
            raise PermissionError('The scoped programme does not match its selected channel.')
    elif canonical_base_id is not None:
        raise ValueError('A scoped base requires its exact program instance.')
    encoded = quote(instance_id or program['id'], safe='')
    root = E.Element('{' + DIDL + '}DIDL-Lite')
    item = E.SubElement(root, '{' + DIDL + '}item', {'id': binding.item_prefix + encoded,
        'parentID': binding.parent_id, 'restricted': binding.restricted})
    E.SubElement(item, '{' + DC + '}title').text = title
    E.SubElement(item, '{' + UPNP + '}class').text = 'object.item.audioItem.audioBroadcast'
    E.SubElement(item, '{' + DIDL + '}desc', {'id': 'cdudn', 'nameSpace': RINCON}).text = binding.descriptor
    E.SubElement(item, '{' + UPNP + '}albumArtURI').text = artwork
    return {'CurrentURI': 'x-sonosapi-radio:' + encoded + '?' + urlencode(binding.query),
            'CurrentURIMetaData': E.tostring(root, encoding='unicode')}
