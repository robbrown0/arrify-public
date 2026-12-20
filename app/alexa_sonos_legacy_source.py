"""Structural fences for a signed Alexa item, direct or cloud-queue wrapped.

These checks grant no authority by themselves. The controller must still verify
the current signed Arrify item, linked family, fresh user intent, unique receiver
and live topology. A cloud descriptor identifies an external source; it never
makes that source an Arrify-owned queue or authorizes editing it.
"""
import hashlib
import json
import re
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree as ET

DIDL = 'urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/'
UPNP = 'urn:schemas-upnp-org:metadata-1-0/upnp/'
RINCON = 'urn:schemas-rinconnetworks-com:metadata-1-0/'
COORDINATOR = re.compile(r'RINCON_[A-Fa-f0-9]{12,24}')
SHA256 = re.compile(r'[a-f0-9]{64}')
XML_LIMIT = 131072


def cloud_source(source, metadata, coordinator):
    """Return a bounded, credential-free identity for the observed wrapper."""
    try:
        if (not isinstance(coordinator, str) or not COORDINATOR.fullmatch(coordinator)
                or not isinstance(source, str) or not isinstance(metadata, str)
                or not 1 <= len(metadata) <= XML_LIMIT or '\x00' in metadata
                or '<!DOCTYPE' in metadata.upper() or '<!ENTITY' in metadata.upper()):
            return None
        selected = re.fullmatch(re.escape('x-rincon-queue:' + coordinator) + r'#([1-9][0-9]{0,9})', source)
        if not selected or int(selected[1]) > 4294967295:
            return None
        tree = ET.fromstring(metadata)
        if tree.tag != '{' + DIDL + '}DIDL-Lite' or len(tree) != 1:
            return None
        item = tree[0]
        if (item.tag != '{' + DIDL + '}item'
                or item.attrib != {'id': '-1', 'parentID': '-1', 'restricted': 'true'}
                or len(item) != 2):
            return None
        classes, descriptors = item.findall('{' + UPNP + '}class'), item.findall('{' + DIDL + '}desc')
        if (len(classes) != 1 or len(descriptors) != 1 or len(classes[0]) or classes[0].attrib
                or classes[0].text != 'object.container' or len(descriptors[0])
                or descriptors[0].attrib != {'id': 'cdudn', 'nameSpace': RINCON}):
            return None
        context = descriptors[0].text or ''
        if len(context) > 1024 or any(ord(char) < 32 for char in context):
            return None
        uri = urlsplit(context)
        if (uri.scheme != 'https' or uri.username is not None or uri.password is not None
                or uri.port not in (None, 443) or uri.query or uri.fragment
                or not re.fullmatch(r'ab-[a-z0-9-]{2,24}\.ws\.sonos\.com', uri.hostname or '')):
            return None
        path = re.fullmatch(r'/cloudqueue/householdId/[A-Za-z0-9_.-]{1,192}/groupId/'
            + re.escape(coordinator) + r':([1-9][0-9]{0,9})/v2\.[123]/', uri.path)
        if not path or int(path[1]) > 4294967295:
            return None
        return {'coordinator': coordinator, 'native': int(selected[1]),
                'context_sha256': hashlib.sha256(context.encode()).hexdigest()}
    except (ValueError, TypeError, UnicodeError, ET.ParseError):
        return None


def legacy_source(route, proof):
    """Recognize a current legacy item without claiming its external queue."""
    if not isinstance(route, dict) or not isinstance(proof, dict):
        return False
    try:
        uri = urlsplit(proof.get('uri', ''))
        claims = route.get('legacy_claims')
        query = parse_qs(uri.query, keep_blank_values=True)
        if (uri.scheme != 'https' or uri.username is not None or uri.password is not None
                or uri.fragment or not uri.hostname
                or not re.fullmatch(r'/api/v1/alexa/audio/[1-9][0-9]*\.mp3', uri.path)
                or set(query) != {'grant'} or len(query['grant']) != 1 or not query['grant'][0]
                or not isinstance(claims, dict) or claims.get('u') != route['uid']
                or claims.get('f') != route['family'] or claims.get('d') != route['device']):
            return False
        cloud = proof.get('cloud_source')
        if proof.get('source') == proof.get('uri'):
            return cloud is None
        return (isinstance(cloud, dict) and set(cloud) == {'coordinator', 'native', 'context_sha256'}
            and cloud['coordinator'] == route.get('coordinator')
            and isinstance(cloud['coordinator'], str) and bool(COORDINATOR.fullmatch(cloud['coordinator']))
            and type(cloud['native']) is int and 0 < cloud['native'] <= 4294967295
            and isinstance(cloud['context_sha256'], str) and bool(SHA256.fullmatch(cloud['context_sha256']))
            and type(proof.get('track')) is int and 0 < proof['track'] <= 4294967295
            and proof.get('source') == 'x-rincon-queue:' + cloud['coordinator'] + '#' + str(cloud['native']))
    except (ValueError, TypeError, KeyError):
        return False


def source_fingerprint(proof):
    """Keep old direct fingerprints stable; bind wrapper context and ordinal."""
    result = [hashlib.sha256(str(proof.get(key, '')).encode()).hexdigest()
              for key in ('source', 'uri', 'state')]
    if proof.get('cloud_source') is not None:
        result.append(hashlib.sha256(json.dumps({'cloud_source': proof['cloud_source'],
            'track': proof.get('track')}, sort_keys=True, separators=(',', ':')).encode()).hexdigest())
    return result
