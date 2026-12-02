#!/usr/bin/env python3
"""Audit/refresh only Arrify's existing iOS profiles. Never revoke profiles or keys."""
import argparse
import base64
import datetime as dt
import hashlib
import fnmatch
import json
import plistlib
import subprocess
from pathlib import Path
from urllib.parse import urlencode, urlsplit
from testflight_beta_review import API, request, signing_token

BUNDLE = 'com.robnets.arrify'
TEAM = 'VW3VH2HPTV'
ENTITLEMENT = 'com.apple.developer.carplay-audio'
TYPES = ('IOS_APP_DEVELOPMENT', 'IOS_APP_STORE')


def decode_profile(content):
    raw = base64.b64decode(content, validate=True)
    result = subprocess.run(['openssl', 'cms', '-verify', '-inform', 'DER', '-noverify'],
                            input=raw, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise ValueError('Apple profile CMS signature could not be decoded/verified')
    return plistlib.loads(result.stdout), hashlib.sha256(raw).hexdigest()


def facts(profile, decoded, digest):
    ent = decoded.get('Entitlements', {})
    if ent.get('application-identifier') != TEAM + '.' + BUNDLE or TEAM not in decoded.get('TeamIdentifier', []):
        raise ValueError('Unexpected profile application/team identity')
    expires = decoded['ExpirationDate'].replace(tzinfo=dt.timezone.utc)
    return {'profileID': profile['id'], 'type': profile['attributes']['profileType'],
            'state': profile['attributes']['profileState'], 'expires': expires.isoformat(),
            'unexpired': expires > dt.datetime.now(dt.timezone.utc),
            'carPlayAudio': ent.get(ENTITLEMENT) is True,
            'pushEnvironment': ent.get('aps-environment'),
            'development': ent.get('get-task-allow') is True,
            'controlKeychainAllowed': all(any(fnmatch.fnmatchcase(group, pattern) for pattern in ent.get('keychain-access-groups', []))
                for group in (TEAM + '.' + BUNDLE, TEAM + '.' + BUNDLE + '.remote-controls')),
            'sha256': digest}


def replacement_payload(bundle_id, old, certificates, devices, stamp):
    kind = old['attributes']['profileType']
    if kind not in TYPES or not certificates or (kind == TYPES[0] and not devices):
        raise ValueError('No existing compatible signing identity/device scope to preserve')
    relationships = {'bundleId': {'data': {'type': 'bundleIds', 'id': bundle_id}},
                     'certificates': {'data': [{'type': 'certificates', 'id': c['id']} for c in certificates]}}
    if kind == TYPES[0]:
        relationships['devices'] = {'data': [{'type': 'devices', 'id': d['id']} for d in devices]}
    return {'data': {'type': 'profiles', 'attributes': {
        'name': f'Arrify CarPlay {kind} {stamp}', 'profileType': kind}, 'relationships': relationships}}


def usable(value):
    development = value['type'] == TYPES[0]
    return (value['carPlayAudio'] and value['unexpired'] and value['state'] == 'ACTIVE'
            and value['development'] == development and value['controlKeychainAllowed']
            and value['pushEnvironment'] == ('development' if development else 'production'))


def audit(api, refresh=False, decode=decode_profile, checkpoint=lambda report: None):
    def listing(path):
        values = []
        while path:
            result = api(path); values.extend(result['data'])
            next_url = result.get('links', {}).get('next')
            if next_url:
                url = urlsplit(next_url)
                if url.scheme != 'https' or url.netloc != 'api.appstoreconnect.apple.com':
                    raise ValueError('Unexpected Apple pagination destination')
                path = url.path + ('?' + url.query if url.query else '')
            else: path = None
        return values
    candidates = listing('/v1/bundleIds?' + urlencode({'filter[identifier]': BUNDLE, 'limit': 200}))
    apps = [item for item in candidates if item['attributes']['identifier'] == BUNDLE]
    if len(apps) != 1:
        raise ValueError(f'Expected the exact existing Arrify App ID (matches={len(apps)}, returned={len(candidates)})')
    bundle = apps[0]['id']
    report = {'bundleID': BUNDLE, 'checkedAt': dt.datetime.now(dt.timezone.utc).isoformat(),
              'profiles': [], 'createdProfiles': [], 'missingTypes': [], 'complete': False}
    profiles = listing(f'/v1/bundleIds/{bundle}/profiles?' + urlencode({
        'limit': 200, 'fields[profiles]': 'profileType,profileState,profileContent,expirationDate'}))
    report['listedProfiles'] = [{'profileID': p['id'], 'type': p['attributes']['profileType'],
                                'state': p['attributes']['profileState'],
                                'contentAvailable': bool(p['attributes'].get('profileContent'))}
                               for p in profiles if p['attributes']['profileType'] in TYPES]
    checkpoint(report)
    for kind in TYPES:
        matching = [p for p in profiles if p['attributes']['profileType'] == kind]
        qualified = False
        for p in matching:
            # The bundle relationship already supplies Profile resources. Prefer
            # that snapshot; a second detail lookup can race removal or return
            # 404 for a profile still present in Apple's relationship response.
            if not p['attributes'].get('profileContent'):
                p = api(f"/v1/profiles/{p['id']}")['data']
            decoded, digest = decode(p['attributes']['profileContent'])
            value = facts(p, decoded, digest); report['profiles'].append(value)
            qualified = qualified or usable(value)
        if qualified: continue
        if not refresh or not matching:
            report['missingTypes'].append(kind); continue
        # Preserve the most recently expiring profile's exact certificate/device
        # scope. Create a replacement, without deleting the original or creating
        # another signing identity. No retries after an ambiguous POST result.
        old = max(matching, key=lambda p: p['attributes'].get('expirationDate', ''))
        certs = listing(f"/v1/profiles/{old['id']}/relationships/certificates?limit=200")
        devices = listing(f"/v1/profiles/{old['id']}/relationships/devices?limit=200") if kind == TYPES[0] else []
        stamp = dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
        created = api('/v1/profiles', 'POST', replacement_payload(bundle, old, certs, devices, stamp))['data']
        report['createdProfiles'].append({'profileID': created['id'], 'replaces': old['id'], 'type': kind})
        checkpoint(report)
        if not created['attributes'].get('profileContent'):
            created = api(f"/v1/profiles/{created['id']}")['data']
        decoded, digest = decode(created['attributes']['profileContent'])
        value = facts(created, decoded, digest); report['profiles'].append(value)
        if not usable(value):
            report['missingTypes'].append(kind)
    report['complete'] = not report['missingTypes']
    checkpoint(report)
    return report


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--refresh', action='store_true')
    parser.add_argument('--output', default='build/carplay-profiles.json'); args = parser.parse_args()
    def api(path, method='GET', payload=None):
        return request(API + path, method, payload, signing_token())
    path = Path(args.output); path.parent.mkdir(parents=True, exist_ok=True)
    def checkpoint(report):
        temporary=path.with_suffix('.tmp')
        temporary.write_text(json.dumps(report, indent=2) + '\n'); temporary.chmod(0o600)
        temporary.replace(path)
    report = audit(api, args.refresh, checkpoint=checkpoint)
    print(json.dumps(report, indent=2))
    if not report['complete']:
        raise SystemExit('Profile audit incomplete; existing credentials and profiles were not revoked.')

if __name__ == '__main__': main()
