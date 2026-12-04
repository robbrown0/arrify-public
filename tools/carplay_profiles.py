#!/usr/bin/env python3
"""Audit/refresh Arrify's existing iOS capability profiles; never revoke assets.

The historical filename remains the operator entry point. CarPlay, Multipath,
Wireless Insights, production/development push and scoped Keychain permissions
must all survive a refresh of the existing App ID.
"""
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
CAPABILITIES = {
    'carPlayAudio': ENTITLEMENT,
    'multipath': 'com.apple.developer.networking.multipath',
    'wirelessInsights': 'com.apple.developer.wireless-insights.service-predictions',
}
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
    if (ent.get('application-identifier') != TEAM + '.' + BUNDLE
            or ent.get('com.apple.developer.team-identifier') != TEAM
            or TEAM not in decoded.get('TeamIdentifier', [])):
        raise ValueError('Unexpected profile application/team identity')
    expires = decoded['ExpirationDate'].replace(tzinfo=dt.timezone.utc)
    return {'profileID': profile['id'], 'type': profile['attributes']['profileType'],
            'state': profile['attributes']['profileState'], 'expires': expires.isoformat(),
            'unexpired': expires > dt.datetime.now(dt.timezone.utc),
            **{label: ent.get(key) is True for label, key in CAPABILITIES.items()},
            'pushEnvironment': ent.get('aps-environment'),
            'development': ent.get('get-task-allow') is True,
            'deviceScopeValid': (bool(decoded.get('ProvisionedDevices'))
                if profile['attributes']['profileType'] == TYPES[0]
                else 'ProvisionedDevices' not in decoded and decoded.get('ProvisionsAllDevices') is not True),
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
        'name': f'Arrify Capabilities {kind} {stamp}', 'profileType': kind}, 'relationships': relationships}}


def usable(value):
    development = value['type'] == TYPES[0]
    return (all(value[label] for label in CAPABILITIES) and value['unexpired'] and value['state'] == 'ACTIVE'
            and value['development'] == development and value['controlKeychainAllowed']
            and value['deviceScopeValid']
            and value['pushEnvironment'] == ('development' if development else 'production'))


def profile_certificates(decoded):
    certificates = decoded.get('DeveloperCertificates')
    if (not isinstance(certificates, list) or not certificates
            or any(not isinstance(value, bytes) or not value for value in certificates)
            or len(set(certificates)) != len(certificates)):
        raise ValueError('Existing profile has no unambiguous certificate scope')
    return certificates


def distribution_certificate_scope(decoded, listing):
    """Recover resource IDs only through exact signed-profile certificate bytes."""
    expected = profile_certificates(decoded)
    inventory = listing('/v1/certificates?' + urlencode({
        'filter[certificateType]': 'IOS_DISTRIBUTION,DISTRIBUTION',
        'fields[certificates]': 'certificateContent,certificateType,expirationDate', 'limit': 200}))
    by_content = {}
    for certificate in inventory:
        attributes = certificate.get('attributes', {})
        try:
            content = base64.b64decode(attributes.get('certificateContent', ''), validate=True)
        except (ValueError, TypeError):
            raise ValueError('Certificate inventory contains malformed content') from None
        if not content:
            raise ValueError('Certificate inventory contains no certificate content')
        by_content.setdefault(content, []).append(certificate)
    selected = []
    for content in expected:
        matches = by_content.get(content, [])
        if len(matches) != 1:
            raise ValueError('Existing profile certificate does not have exactly one inventory match')
        certificate = matches[0]; attributes = certificate['attributes']
        try:
            expires = dt.datetime.fromisoformat(attributes['expirationDate'].replace('Z', '+00:00'))
        except (KeyError, ValueError, TypeError, AttributeError):
            raise ValueError('Matched certificate has no valid expiration evidence') from None
        if (certificate.get('type') != 'certificates'
                or not isinstance(certificate.get('id'), str) or not certificate['id']
                or attributes.get('certificateType') not in ('IOS_DISTRIBUTION', 'DISTRIBUTION')
                or expires.tzinfo is None or expires <= dt.datetime.now(dt.timezone.utc)):
            raise ValueError('Matched certificate is not an existing unexpired distribution identity')
        selected.append({'id': certificate['id']})
    if len({certificate['id'] for certificate in selected}) != len(selected):
        raise ValueError('Certificate inventory aliases distinct existing certificates')
    return selected


def audit(api, refresh=False, decode=decode_profile, checkpoint=lambda report: None):
    def listing(path):
        values = []
        seen = set()
        while path:
            if path in seen:
                raise ValueError('Repeated Apple pagination page')
            seen.add(path)
            result = api(path); values.extend(result['data'])
            next_url = result.get('links', {}).get('next')
            if next_url:
                url = urlsplit(next_url)
                if url.scheme != 'https' or url.netloc != 'api.appstoreconnect.apple.com':
                    raise ValueError('Unexpected Apple pagination destination')
                path = url.path + ('?' + url.query if url.query else '')
            else: path = None
        return values
    candidates = listing('/v1/bundleIds?' + urlencode({
        'filter[identifier]': BUNDLE, 'fields[bundleIds]': 'identifier,platform,seedId', 'limit': 200}))
    apps = [item for item in candidates if item['attributes']['identifier'] == BUNDLE]
    if len(apps) != 1:
        raise ValueError(f'Expected the exact existing Arrify App ID (matches={len(apps)}, returned={len(candidates)})')
    attributes = apps[0]['attributes']
    if attributes.get('platform') not in ('IOS', 'UNIVERSAL') or attributes.get('seedId') != TEAM:
        raise ValueError('Unexpected existing Arrify App ID platform/signing prefix')
    bundle = apps[0]['id']
    report = {'bundleID': BUNDLE, 'checkedAt': dt.datetime.now(dt.timezone.utc).isoformat(),
              'platform': attributes['platform'], 'exactMatches': len(apps),
              'requiredEntitlements': list(CAPABILITIES.values()),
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
        qualified = False; decoded_profiles = {}
        for p in matching:
            # The bundle relationship already supplies Profile resources. Prefer
            # that snapshot; a second detail lookup can race removal or return
            # 404 for a profile still present in Apple's relationship response.
            if not p['attributes'].get('profileContent'):
                p = api(f"/v1/profiles/{p['id']}")['data']
            decoded, digest = decode(p['attributes']['profileContent'])
            decoded_profiles[p['id']] = decoded
            value = facts(p, decoded, digest); report['profiles'].append(value)
            qualified = qualified or usable(value)
        if qualified: continue
        if not refresh or not matching:
            report['missingTypes'].append(kind); continue
        # Preserve the most recently expiring profile's exact certificate/device
        # scope. Create a replacement, without deleting the original or creating
        # another signing identity. No retries after an ambiguous POST result.
        old = max(matching, key=lambda p: p['attributes'].get('expirationDate', ''))
        relationship = f"/v1/profiles/{old['id']}/relationships/certificates"
        recovered_scope = None
        try:
            certs = listing(relationship + '?limit=200')
        except RuntimeError as error:
            # Apple's invalid-profile snapshot can remain available while its
            # certificate relationship returns this exact sanitized GET error.
            # Never reinterpret authorization/network errors or development scope.
            if (kind != TYPES[1] or old['attributes']['profileState'] != 'INVALID'
                    or str(error) != f'GET {relationship}: HTTP 404 NOT_FOUND'):
                raise
            checkpoint(report)
            old_decoded = decoded_profiles[old['id']]
            old_value = next(value for value in report['profiles'] if value['profileID'] == old['id'])
            if (not old_value['deviceScopeValid'] or old_value['development']
                    or old_value['pushEnvironment'] != 'production' or not old_value['controlKeychainAllowed']):
                raise ValueError('Invalid distribution profile has incompatible existing scope')
            certs = distribution_certificate_scope(old_decoded, listing)
            recovered_scope = {'type': kind, 'certificateCount': len(certs),
                               'exactCertificateInventoryMatches': True, 'deviceScope': 'none',
                               'createdScopeVerified': False}
            report.setdefault('scopeRecoveries', []).append(recovered_scope)
            checkpoint(report)
        devices = listing(f"/v1/profiles/{old['id']}/relationships/devices?limit=200") if kind == TYPES[0] else []
        stamp = dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
        created = api('/v1/profiles', 'POST', replacement_payload(bundle, old, certs, devices, stamp))['data']
        report['createdProfiles'].append({'profileID': created['id'], 'replaces': old['id'], 'type': kind})
        checkpoint(report)
        if not created['attributes'].get('profileContent'):
            created = api(f"/v1/profiles/{created['id']}")['data']
        decoded, digest = decode(created['attributes']['profileContent'])
        if recovered_scope is not None:
            if (created['attributes']['profileType'] != kind
                    or set(profile_certificates(decoded)) != set(profile_certificates(old_decoded))
                    or 'ProvisionedDevices' in decoded or decoded.get('ProvisionsAllDevices') is True):
                raise ValueError('Replacement profile changed the recovered certificate/device scope')
            recovered_scope['createdScopeVerified'] = True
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
