import copy
import base64
import datetime as dt
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import carplay_profiles as cp

class ProfileTests(unittest.TestCase):
    def fixture(self, capability=True):
        profiles=[]; decoded={}; calls=[]
        for i,kind in enumerate(cp.TYPES):
            p={'id':str(i),'attributes':{'profileType':kind,'profileState':'ACTIVE','profileContent':str(i),'expirationDate':'2099-01-01'}}
            profiles.append(p)
            decoded[str(i)]={'TeamIdentifier':[cp.TEAM],'ExpirationDate':dt.datetime(2099,1,1),
                'Entitlements':{'application-identifier':cp.TEAM+'.'+cp.BUNDLE,cp.ENTITLEMENT:capability,
                 'com.apple.developer.team-identifier':cp.TEAM,
                 **{key:True for key in cp.CAPABILITIES.values() if key != cp.ENTITLEMENT},
                 'aps-environment':'development' if i==0 else 'production','get-task-allow':i==0,
                 'keychain-access-groups':[cp.TEAM+'.*']}}
            if i == 0: decoded[str(i)]['ProvisionedDevices']=['private-device']
        def api(path, method='GET', payload=None):
            calls.append((path,method,payload))
            if path.startswith('/v1/bundleIds?'): return {'data':[{'id':'bundle','attributes':{'identifier':cp.BUNDLE,'platform':'IOS','seedId':cp.TEAM}}]}
            if path.startswith('/v1/bundleIds/bundle/profiles'): return {'data':profiles}
            if 'certificates' in path: return {'data':[{'id':'existing-certificate'}]}
            if 'devices' in path: return {'data':[{'id':'existing-device'}]}
            if method=='POST':
                kind=payload['data']['attributes']['profileType']; i=cp.TYPES.index(kind)
                new=copy.deepcopy(profiles[i]); new['id']='new-'+str(i); new['attributes']['profileContent']=new['id']
                decoded[new['id']]=copy.deepcopy(decoded[str(i)])
                decoded[new['id']]['Entitlements'].update({key:True for key in cp.CAPABILITIES.values()})
                return {'data':new}
            return {'data':next(p for p in profiles if path=='/v1/profiles/'+p['id'])}
        return profiles,decoded,calls,api,lambda data:(decoded[data],'digest')
    def test_healthy_profiles_do_not_mutate(self):
        _,_,calls,api,decode=self.fixture()
        report=cp.audit(api,True,decode)
        self.assertTrue(report['complete']);self.assertFalse(any(x[1]!='GET' for x in calls))
        self.assertFalse(any(c[0].startswith('/v1/profiles/') for c in calls),
                         'Do not reread complete profiles returned by the bundle relationship')
    def test_read_only_reports_missing_without_creating(self):
        _,_,calls,api,decode=self.fixture(False)
        report=cp.audit(api,False,decode)
        self.assertFalse(report['complete']);self.assertEqual(report['missingTypes'],list(cp.TYPES))
        self.assertFalse(any(x[1]!='GET' for x in calls))
    def test_identifier_search_can_include_extension_prefix_matches(self):
        _,_,calls,api,decode=self.fixture()
        def prefix_api(path,method='GET',payload=None):
            result=api(path,method,payload)
            if path.startswith('/v1/bundleIds?'):
                result['data'].append({'id':'extension','attributes':{'identifier':cp.BUNDLE+'.remotemedia'}})
            return result
        self.assertTrue(cp.audit(prefix_api,False,decode)['complete'])
        self.assertFalse(any('/extension/' in c[0] for c in calls))
    def test_refresh_preserves_certificates_devices_and_originals(self):
        _,_,calls,api,decode=self.fixture(False)
        checkpoints=[];report=cp.audit(api,True,decode,lambda r:checkpoints.append(copy.deepcopy(r)))
        self.assertTrue(report['complete']);self.assertEqual(len(report['createdProfiles']),2)
        posts=[c[2]['data'] for c in calls if c[1]=='POST'];self.assertEqual(len(posts),2)
        self.assertEqual(posts[0]['relationships']['devices']['data'],[{'type':'devices','id':'existing-device'}])
        self.assertEqual(posts[0]['relationships']['certificates']['data'],[{'type':'certificates','id':'existing-certificate'}])
        self.assertNotIn('devices',posts[1]['relationships']);self.assertFalse(any(c[1]=='DELETE' for c in calls))
        self.assertEqual(len(checkpoints[0]['createdProfiles']),0)
        self.assertEqual(len(checkpoints[1]['createdProfiles']),1)
    def test_no_profile_does_not_invent_device_scope(self):
        profiles,_,calls,api,decode=self.fixture();profiles.clear()
        report=cp.audit(api,True,decode)
        self.assertEqual(report['missingTypes'],list(cp.TYPES));self.assertFalse(any(c[1]=='POST' for c in calls))
    def test_wrong_identity_is_rejected(self):
        _,decoded,_,api,decode=self.fixture();decoded['0']['Entitlements']['application-identifier']='OTHER.app'
        with self.assertRaises(ValueError): cp.audit(api,True,decode)
    def test_push_or_keychain_regression_is_not_qualified(self):
        for key,value in [('aps-environment','production'),('keychain-access-groups',[])]:
            _,decoded,_,api,decode=self.fixture();decoded['0']['Entitlements'][key]=value
            self.assertIn(cp.TYPES[0],cp.audit(api,False,decode)['missingTypes'])
    def test_report_never_contains_device_ids_or_profile_bytes(self):
        import json
        _,_,_,api,decode=self.fixture();text=json.dumps(cp.audit(api,False,decode))
        self.assertNotIn('private-device',text);self.assertNotIn('ProvisionedDevices',text);self.assertNotIn('profileContent',text)
    def test_empty_development_scope_is_rejected(self):
        profiles,_,_,_,_=self.fixture()
        with self.assertRaises(ValueError): cp.replacement_payload('bundle',profiles[0],[{'id':'cert'}],[],'stamp')

    def test_every_required_capability_must_be_boolean_true_in_each_profile(self):
        for key in cp.CAPABILITIES.values():
            for index, kind in enumerate(cp.TYPES):
                for invalid in (None, False, 1, 'true'):
                    with self.subTest(key=key,kind=kind,invalid=invalid):
                        _,decoded,calls,api,decode=self.fixture()
                        if invalid is None: decoded[str(index)]['Entitlements'].pop(key)
                        else: decoded[str(index)]['Entitlements'][key]=invalid
                        report=cp.audit(api,False,decode)
                        self.assertEqual(report['missingTypes'],[kind])
                        self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_new_network_capability_refresh_preserves_existing_scope(self):
        for key in (cp.CAPABILITIES['multipath'],cp.CAPABILITIES['wirelessInsights']):
            _,decoded,calls,api,decode=self.fixture()
            decoded['1']['Entitlements'].pop(key)
            report=cp.audit(api,True,decode)
            self.assertTrue(report['complete'])
            self.assertEqual([x['type'] for x in report['createdProfiles']],[cp.TYPES[1]])
            posts=[c[2]['data'] for c in calls if c[1]=='POST']
            self.assertEqual(len(posts),1)
            self.assertNotIn('devices',posts[0]['relationships'])
            self.assertFalse(any(c[1] in ('PATCH','DELETE') for c in calls))

    def test_wrong_team_platform_or_signing_prefix_never_refreshes(self):
        for key,value in [('platform','MAC_OS'),('seedId','OTHERTEAM')]:
            _,_,calls,api,decode=self.fixture(False)
            def wrong(path,method='GET',payload=None):
                result=api(path,method,payload)
                if path.startswith('/v1/bundleIds?'): result['data'][0]['attributes'][key]=value
                return result
            with self.assertRaises(ValueError): cp.audit(wrong,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))
        _,decoded,calls,api,decode=self.fixture(False)
        decoded['0']['Entitlements']['com.apple.developer.team-identifier']='OTHERTEAM'
        with self.assertRaises(ValueError): cp.audit(api,True,decode)
        self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_distribution_device_scope_and_empty_development_scope_fail(self):
        for index,key,value in [('1','ProvisionedDevices',['private-device']),('1','ProvisionsAllDevices',True),('0','ProvisionedDevices',[])]:
            _,decoded,_,api,decode=self.fixture()
            decoded[index][key]=value
            self.assertEqual(cp.audit(api,False,decode)['missingTypes'],[cp.TYPES[int(index)]])

    def test_exact_app_match_can_follow_prefix_on_another_page(self):
        _,_,calls,api,decode=self.fixture()
        def paginated(path,method='GET',payload=None):
            if path.startswith('/v1/bundleIds?') and 'cursor' not in path:
                return {'data':[{'id':'extension','attributes':{'identifier':cp.BUNDLE+'.remotemedia'}}],
                        'links':{'next':'https://api.appstoreconnect.apple.com/v1/bundleIds?cursor=page2'}}
            return api(path,method,payload)
        report=cp.audit(paginated,False,decode)
        self.assertTrue(report['complete']);self.assertEqual(report['exactMatches'],1)
        self.assertFalse(any('/extension/' in c[0] for c in calls))

    def test_untrusted_and_repeated_pagination_fail_closed(self):
        for next_url in ('https://outside.invalid/v1/bundleIds?cursor=page2',
                         'https://api.appstoreconnect.apple.com/v1/bundleIds?cursor=page2'):
            calls=[]
            def paginated(path,method='GET',payload=None):
                calls.append(method)
                return {'data':[],'links':{'next':next_url}}
            with self.assertRaises(ValueError): cp.audit(paginated,True)
            self.assertTrue(all(method=='GET' for method in calls))

    def recovery_fixture(self, certificates=(b'original-certificate-one',)):
        profiles,decoded,calls,ordinary,decode=self.fixture()
        profiles[1]['attributes']['profileState']='INVALID'
        decoded['1']['Entitlements'].pop(cp.CAPABILITIES['multipath'])
        decoded['1']['DeveloperCertificates']=list(certificates)
        inventory=[{'id':'existing-'+str(i),'type':'certificates','attributes':{
            'certificateContent':base64.b64encode(content).decode(),
            'certificateType':'DISTRIBUTION','expirationDate':'2099-01-01T00:00:00Z'}}
            for i,content in enumerate(certificates)]
        def api(path,method='GET',payload=None):
            if path.startswith('/v1/profiles/1/relationships/certificates'):
                calls.append((path,method,payload))
                raise RuntimeError('GET /v1/profiles/1/relationships/certificates: HTTP 404 NOT_FOUND')
            if path.startswith('/v1/certificates?'):
                calls.append((path,method,payload));return {'data':inventory}
            result=ordinary(path,method,payload)
            if method=='POST':result['data']['attributes']['profileState']='ACTIVE'
            return result
        return profiles,decoded,calls,inventory,api,decode

    def test_invalid_distribution_relationship_404_recovers_exact_existing_certificate_set(self):
        profiles,decoded,calls,inventory,api,decode=self.recovery_fixture((b'one',b'two'))
        original=copy.deepcopy(profiles);checkpoints=[]
        inventory.append({'id':'unrelated','type':'certificates','attributes':{
            'certificateContent':base64.b64encode(b'unrelated').decode(),
            'certificateType':'DISTRIBUTION','expirationDate':'2099-01-01T00:00:00Z'}})
        report=cp.audit(api,True,decode,lambda r:checkpoints.append(copy.deepcopy(r)))
        posts=[c[2]['data'] for c in calls if c[1]=='POST']
        self.assertEqual(len(posts),1);self.assertEqual(posts[0]['relationships']['certificates']['data'],
            [{'type':'certificates','id':'existing-0'},{'type':'certificates','id':'existing-1'}])
        self.assertNotIn('devices',posts[0]['relationships']);self.assertEqual(profiles,original)
        self.assertTrue(report['complete']);self.assertTrue(report['scopeRecoveries'][0]['createdScopeVerified'])
        self.assertEqual(report['scopeRecoveries'][0]['certificateCount'],2)
        self.assertTrue(any(len(r['profiles'])==2 and not r['createdProfiles'] for r in checkpoints))
        self.assertEqual([c[1] for c in calls if c[1]!='GET'],['POST'])
        self.assertFalse(any('/devices' in c[0] for c in calls))

    def test_recovery_never_runs_for_other_errors_active_profiles_or_development(self):
        for failure in ('HTTP 403 FORBIDDEN','HTTP 500 INTERNAL_ERROR','HTTP 404 OTHER',
                        'HTTP 404 NOT_FOUND,OTHER','connection failed'):
            _,_,calls,_,api,decode=self.recovery_fixture()
            def failed(path,method='GET',payload=None):
                if '/relationships/certificates' in path:
                    calls.append((path,method,payload))
                    raise RuntimeError('GET /v1/profiles/1/relationships/certificates: '+failure)
                return api(path,method,payload)
            with self.subTest(failure=failure),self.assertRaises(RuntimeError):cp.audit(failed,True,decode)
            self.assertFalse(any(c[1]!='GET' or c[0].startswith('/v1/certificates?') for c in calls))
        for index in (0,1):
            profiles,decoded,calls,_,api,decode=self.recovery_fixture()
            if index==1:profiles[1]['attributes']['profileState']='ACTIVE'
            else:decoded['0']['Entitlements'].pop(cp.CAPABILITIES['multipath'])
            def failed(path,method='GET',payload=None):
                if '/relationships/certificates' in path:
                    calls.append((path,method,payload))
                    raise RuntimeError(f'GET /v1/profiles/{index}/relationships/certificates: HTTP 404 NOT_FOUND')
                return api(path,method,payload)
            with self.subTest(index=index),self.assertRaises(RuntimeError):cp.audit(failed,True,decode)
            self.assertFalse(any(c[1]!='GET' or c[0].startswith('/v1/certificates?') for c in calls))

    def test_recovery_missing_duplicate_or_partial_certificate_matches_never_post(self):
        for change in ('missing','duplicate','partial','aliases'):
            _,_,calls,inventory,api,decode=self.recovery_fixture((b'one',b'two'))
            if change=='missing':inventory.clear()
            elif change=='duplicate':inventory.append(copy.deepcopy(inventory[0]))
            elif change=='partial':inventory.pop()
            else:inventory[1]['id']=inventory[0]['id']
            with self.subTest(change=change),self.assertRaises(ValueError):cp.audit(api,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_recovery_rejects_missing_duplicate_or_malformed_profile_certificates(self):
        for value in (None,[],[b'one',b'one'],['not-bytes'],[b'']):
            _,decoded,calls,_,api,decode=self.recovery_fixture()
            decoded['1']['DeveloperCertificates']=value
            with self.subTest(value=value),self.assertRaises(ValueError):cp.audit(api,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_recovery_rejects_malformed_expired_incompatible_or_missing_inventory_identity(self):
        cases=[('certificateContent','not base64'),('certificateContent',''),
               ('expirationDate','2020-01-01T00:00:00Z'),('expirationDate','2099-01-01'),
               ('expirationDate','bad'),('expirationDate',None),('certificateType','IOS_DEVELOPMENT')]
        for key,value in cases:
            _,_,calls,inventory,api,decode=self.recovery_fixture();inventory[0]['attributes'][key]=value
            with self.subTest(key=key,value=value),self.assertRaises(ValueError):cp.audit(api,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))
        for key,value in [('type','wrong'),('id',''),('id',None)]:
            _,_,calls,inventory,api,decode=self.recovery_fixture();inventory[0][key]=value
            with self.subTest(key=key,value=value),self.assertRaises(ValueError):cp.audit(api,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_recovery_refuses_incompatible_old_distribution_device_or_permission_scope(self):
        changes=[('ProvisionedDevices',[]),('ProvisionsAllDevices',True),
                 ('get-task-allow',True),('aps-environment','development'),('keychain-access-groups',[])]
        for key,value in changes:
            _,decoded,calls,_,api,decode=self.recovery_fixture()
            target=decoded['1'] if key in ('ProvisionedDevices','ProvisionsAllDevices') else decoded['1']['Entitlements']
            target[key]=value
            with self.subTest(key=key),self.assertRaises(ValueError):cp.audit(api,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_recovery_inventory_is_paginated_and_untrusted_or_repeated_links_fail(self):
        _,_,calls,inventory,api,decode=self.recovery_fixture((b'one',b'two'))
        def paginated(path,method='GET',payload=None):
            if path.startswith('/v1/certificates?'):
                calls.append((path,method,payload))
                if 'cursor=second' in path:return {'data':inventory[1:]}
                return {'data':inventory[:1],'links':{'next':'https://api.appstoreconnect.apple.com/v1/certificates?cursor=second'}}
            return api(path,method,payload)
        self.assertTrue(cp.audit(paginated,True,decode)['complete'])
        for url in ('https://outside.invalid/v1/certificates?cursor=second',
                    'https://api.appstoreconnect.apple.com/v1/certificates?cursor=second'):
            _,_,calls,_,api,decode=self.recovery_fixture()
            def broken(path,method='GET',payload=None):
                if path.startswith('/v1/certificates?'):
                    calls.append((path,method,payload));return {'data':[],'links':{'next':url}}
                return api(path,method,payload)
            with self.subTest(url=url),self.assertRaises(ValueError):cp.audit(broken,True,decode)
            self.assertFalse(any(c[1]!='GET' for c in calls))

    def test_created_certificate_or_device_scope_drift_fails_after_one_post_without_retry(self):
        for change in ('certificate','extra-certificate','devices','all-devices','type'):
            _,decoded,calls,_,api,decode=self.recovery_fixture();checkpoints=[]
            def changed(path,method='GET',payload=None):
                result=api(path,method,payload)
                if method=='POST':
                    new=decoded[result['data']['id']]
                    if change=='certificate':new['DeveloperCertificates']=[b'different']
                    elif change=='extra-certificate':new['DeveloperCertificates'].append(b'different')
                    elif change=='devices':new['ProvisionedDevices']=[]
                    elif change=='all-devices':new['ProvisionsAllDevices']=True
                    else:result['data']['attributes']['profileType']=cp.TYPES[0]
                return result
            with self.subTest(change=change),self.assertRaises(ValueError):
                cp.audit(changed,True,decode,lambda r:checkpoints.append(copy.deepcopy(r)))
            self.assertEqual([c[1] for c in calls if c[1]!='GET'],['POST'])
            self.assertEqual(len(checkpoints[-1]['createdProfiles']),1)
            self.assertFalse(checkpoints[-1]['scopeRecoveries'][0]['createdScopeVerified'])

    def test_recovery_ambiguous_post_is_never_retried(self):
        _,_,calls,_,api,decode=self.recovery_fixture()
        def failed(path,method='GET',payload=None):
            if method=='POST':
                calls.append((path,method,payload));raise RuntimeError('uncertain create result')
            return api(path,method,payload)
        with self.assertRaisesRegex(RuntimeError,'uncertain'):cp.audit(failed,True,decode)
        self.assertEqual([c[1] for c in calls if c[1]!='GET'],['POST'])

    def test_recovery_report_excludes_certificate_content_ids_and_inventory(self):
        import json
        _,_,_,_,api,decode=self.recovery_fixture()
        text=json.dumps(cp.audit(api,True,decode))
        for private in ('original-certificate-one','existing-0','certificateContent','DeveloperCertificates','private-device'):
            self.assertNotIn(private,text)

    def test_recovered_distribution_keeps_missing_development_limitation(self):
        _,_,calls,_,api,decode=self.recovery_fixture()
        def distribution_only(path,method='GET',payload=None):
            result=api(path,method,payload)
            if path.startswith('/v1/bundleIds/bundle/profiles'):
                result['data']=[p for p in result['data'] if p['attributes']['profileType']==cp.TYPES[1]]
            return result
        report=cp.audit(distribution_only,True,decode)
        self.assertFalse(report['complete']);self.assertEqual(report['missingTypes'],[cp.TYPES[0]])
        self.assertTrue(report['scopeRecoveries'][0]['createdScopeVerified'])
        self.assertEqual([p['type'] for p in report['createdProfiles']],[cp.TYPES[1]])
        self.assertEqual([c[1] for c in calls if c[1]!='GET'],['POST'])

    def test_read_only_audit_never_attempts_relationship_recovery(self):
        _,_,calls,_,api,decode=self.recovery_fixture()
        report=cp.audit(api,False,decode)
        self.assertFalse(report['complete']);self.assertEqual(report['missingTypes'],[cp.TYPES[1]])
        self.assertFalse(any(c[1]!='GET' or '/relationships/' in c[0]
                             or c[0].startswith('/v1/certificates?') for c in calls))
