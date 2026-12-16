#!/usr/bin/env python3
"""Assign an exact build to internal groups; never grants external access."""
import os
import re
import time
import urllib.parse
from pathlib import Path
if __package__:
    from .testflight_beta_review import API, request, signing_token, build_notes, resource, relation
else:
    from testflight_beta_review import API, request, signing_token, build_notes, resource, relation


def wait_for_internal_testing(api, build_id, sleep=time.sleep, attempts=30):
    # Apple can report READY briefly after VALID and automatic group assignment.
    # Poll read-only; never re-upload or fall back to external distribution.
    for attempt in range(attempts):
        detail = api(f"/v1/builds/{build_id}/buildBetaDetail")['data']['attributes']
        state = detail.get('internalBuildState')
        if state == 'IN_BETA_TESTING':
            return
        if state != 'READY_FOR_BETA_TESTING':
            raise RuntimeError('Internal build not ready: ' + str(state))
        if attempt + 1 < attempts:
            print('Waiting for internal distribution state', flush=True)
            sleep(10)
    raise RuntimeError('Internal distribution still pending; retry assignment later')


def require_staged_build(api, build, app):
    """A promotable archive must still be held from external testers and review."""
    if build['attributes'].get('expired'):
        raise RuntimeError('Selected build is expired')
    identifier = build['id']
    detail = api(f'/v1/builds/{identifier}/buildBetaDetail')['data']['attributes']
    if detail.get('externalBuildState') not in ('READY_FOR_BETA_SUBMISSION', 'READY_FOR_BETA_TESTING'):
        raise RuntimeError('External distribution is not held: ' + str(detail.get('externalBuildState')))
    submissions = api('/v1/betaAppReviewSubmissions?' + urllib.parse.urlencode({'filter[build]': identifier}))
    if submissions['data'] or submissions.get('links', {}).get('next'):
        raise RuntimeError('Selected build already has a beta-review submission')
    # Apple exposes build access through beta-group membership, not a GET of
    # /builds/{id}/betaGroups. Inspect every app group before granting access.
    groups = api(f'/v1/apps/{app}/betaGroups?limit=200')
    if groups.get('links', {}).get('next'):
        raise RuntimeError('Selected build has unverified group access')
    for group in groups['data']:
        linked = api(f"/v1/betaGroups/{group['id']}/relationships/builds?limit=200")
        if linked.get('links', {}).get('next'):
            raise RuntimeError('Selected build has unverified group access')
        if not group['attributes']['isInternalGroup'] and (
            group['attributes'].get('hasAccessToAllBuilds')
            or any(item['id'] == identifier for item in linked['data'])
        ):
            raise RuntimeError('Selected build has external group access')
    testers = api(f'/v1/builds/{identifier}/individualTesters?limit=200')
    if testers['data'] or testers.get('links', {}).get('next'):
        raise RuntimeError('Selected build has individually assigned testers')


def publish_internal_notes(api, build, number, version):
    """Publish this exact build's What to Test without submitting beta review."""
    path=Path(__file__).resolve().parents[1]/'docs'/'releases'/(version+'-'+number+'.md')
    if not path.is_file():return
    notes=build_notes(number,version)
    route=f'/v1/builds/{build}/betaBuildLocalizations'
    result=api(route)
    if result.get('links',{}).get('next'):raise RuntimeError('Build notes require complete locale inspection')
    matches=[x for x in result['data'] if x['attributes']['locale']=='en-US']
    if len(matches)>1:raise RuntimeError('Duplicate build notes locale')
    attrs={'whatsNew':notes}
    if matches:
        selected=matches[0]
        if selected['attributes'].get('whatsNew')!=notes:
            api('/v1/betaBuildLocalizations/'+selected['id'],'PATCH',resource('betaBuildLocalizations',attrs,selected['id']))
    else:
        api('/v1/betaBuildLocalizations','POST',resource('betaBuildLocalizations',{**attrs,'locale':'en-US'},relationships={'build':relation('builds',build)}))
    verified=api(route)
    if verified.get('links',{}).get('next') or sum(x['attributes'].get('locale')=='en-US' and x['attributes'].get('whatsNew')==notes for x in verified['data'])!=1:
        raise RuntimeError('Internal What to Test notes were not verified')
    print('Verified build-specific internal What to Test notes.')


def main():
    number, version = os.environ['BUILD_NUMBER'], os.environ['APP_VERSION']
    if not re.fullmatch(r'[1-9][0-9]*', number) or not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise ValueError('Exact version and build required')
    def api(path, method='GET', payload=None):
        return request(API+path, method, payload, signing_token())
    apps = api('/v1/apps?'+urllib.parse.urlencode({'filter[bundleId]':'com.robnets.arrify'}))['data']
    if len(apps) != 1: raise RuntimeError('Expected one app')
    app = apps[0]['id']
    for attempt in range(30):
        result = api('/v1/builds?'+urllib.parse.urlencode({'filter[app]':app,'filter[version]':number,'include':'preReleaseVersion'}))
        versions = {x['id']:x['attributes']['version'] for x in result.get('included',[]) if x['type']=='preReleaseVersions'}
        builds = [x for x in result['data'] if versions.get(x['relationships']['preReleaseVersion']['data']['id']) == version]
        if len(builds) == 1 and builds[0]['attributes']['processingState'] == 'VALID': break
        if any(x['attributes']['processingState'] in ('FAILED','INVALID') for x in builds): raise RuntimeError('Apple processing failed')
        print('Waiting for Apple build processing', flush=True); time.sleep(20)
    else: raise RuntimeError('Apple processing still pending; retry assignment later')
    build = builds[0]
    audience = os.environ.get('BUILD_AUDIENCE_TYPE', 'INTERNAL_ONLY')
    if audience not in ('INTERNAL_ONLY', 'APP_STORE_ELIGIBLE'):
        raise ValueError('Unknown build audience')
    if build['attributes'].get('buildAudienceType') != audience:
        raise RuntimeError('Selected build does not match the requested audience')
    if audience == 'APP_STORE_ELIGIBLE':
        require_staged_build(api, build, app)
    # Complete build metadata before waiting for Apple's testing state. The
    # internal setup flow asks for What to Test before a build is added.
    publish_internal_notes(api,build['id'],number,version)
    detail = api(f"/v1/builds/{build['id']}/buildBetaDetail")['data']['attributes']
    print('Internal build state:', detail.get('internalBuildState'), flush=True)
    groups = api(f'/v1/apps/{app}/betaGroups?limit=200')
    if groups.get('links', {}).get('next'):
        raise RuntimeError('Internal groups are not fully examined')
    internal = [g for g in groups['data'] if g['attributes']['isInternalGroup']]
    if not internal: raise RuntimeError('No internal test groups')
    for group in internal:
        print('Internal group automatic access:', bool(group['attributes'].get('hasAccessToAllBuilds')), flush=True)
        if group['attributes'].get('hasAccessToAllBuilds'):
            continue
        path = f"/v1/betaGroups/{group['id']}/relationships/builds"
        linked = api(path+'?limit=200')
        if linked.get('links', {}).get('next'):
            raise RuntimeError('Internal group builds are not fully examined')
        if not any(x['id']==build['id'] for x in linked['data']):
            api(path,'POST',{'data':[{'type':'builds','id':build['id']}]})
    wait_for_internal_testing(api, build["id"])
    if audience == 'APP_STORE_ELIGIBLE':
        require_staged_build(api, build, app)
    print(f'Arrify {version} ({number}) assigned to internal groups only. No beta-review submission.')

if __name__ == '__main__':
    try: main()
    except Exception as exc: raise SystemExit(f'Internal distribution stopped: {type(exc).__name__}: {exc}')
