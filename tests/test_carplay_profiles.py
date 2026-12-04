import copy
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
