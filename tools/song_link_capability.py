#!/usr/bin/env python3
"""Enable Associated Domains on Arrify's exact existing App ID, preserving all other capabilities."""
from urllib.parse import urlencode
from testflight_beta_review import API, request, signing_token

BUNDLE = 'com.robnets.arrify'
TEAM = 'VW3VH2HPTV'


def ensure(api):
    listing = api('/v1/bundleIds?' + urlencode({'filter[identifier]': BUNDLE, 'limit': 200}))
    if listing.get('links', {}).get('next'):
        raise ValueError('Ambiguous paged App ID inventory')
    exact = [row for row in listing['data'] if row['attributes']['identifier'] == BUNDLE]
    if len(exact) != 1 or exact[0]['attributes'].get('seedId') != TEAM or exact[0]['attributes'].get('platform') not in ('IOS','UNIVERSAL'):
        raise ValueError('Expected the existing Arrify iOS App ID and signing prefix')
    bundle = exact[0]['id']
    values = api('/v1/bundleIds/' + bundle + '/bundleIdCapabilities?limit=200')
    if values.get('links', {}).get('next'):
        raise ValueError('Incomplete capability inventory')
    if any(row.get('attributes', {}).get('capabilityType') == 'ASSOCIATED_DOMAINS' for row in values['data']):
        return False
    created = api('/v1/bundleIdCapabilities', 'POST', {'data':{'type':'bundleIdCapabilities',
        'attributes':{'capabilityType':'ASSOCIATED_DOMAINS'},
        'relationships':{'bundleId':{'data':{'type':'bundleIds','id':bundle}}}}})
    if created.get('data', {}).get('attributes', {}).get('capabilityType') != 'ASSOCIATED_DOMAINS':
        raise ValueError('Associated Domains capability was not confirmed')
    return True


if __name__ == '__main__':
    changed = ensure(lambda path, method='GET', payload=None: request(API+path,method,payload,signing_token()))
    print('Verified Arrify Associated Domains capability' + (' (enabled)' if changed else ' (already enabled)'))
