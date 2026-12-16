import sys
from pathlib import Path
import unittest
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools'))
import song_link_capability as links


class SongLinkCapabilityTests(unittest.TestCase):
    def fixture(self, enabled=False, team=links.TEAM):
        calls=[]
        def api(path,method='GET',payload=None):
            calls.append((path,method,payload))
            if path.startswith('/v1/bundleIds?'):
                return {'data':[{'id':'existing','attributes':{'identifier':links.BUNDLE,'seedId':team,'platform':'IOS'}},
                    {'id':'extension','attributes':{'identifier':links.BUNDLE+'.remotemedia'}}]}
            if path.endswith('/bundleIdCapabilities') and method == 'GET':
                return {'data':[{'attributes':{'capabilityType':value}} for value in
                    (['SIRIKIT','PUSH_NOTIFICATIONS','ASSOCIATED_DOMAINS'] if enabled else ['SIRIKIT','PUSH_NOTIFICATIONS'])]}
            return {'data':payload['data']}
        return calls,api
    def test_existing_capability_requires_no_mutations(self):
        calls,api=self.fixture(True);self.assertFalse(links.ensure(api))
        self.assertTrue(all(call[1]=='GET' for call in calls))
    def test_only_required_capability_is_enabled_on_exact_existing_app(self):
        calls,api=self.fixture();self.assertTrue(links.ensure(api))
        writes=[call for call in calls if call[1]!='GET'];self.assertEqual(len(writes),1)
        path,method,payload=writes[0];self.assertEqual((path,method),('/v1/bundleIdCapabilities','POST'))
        self.assertEqual(payload['data']['attributes'],{'capabilityType':'ASSOCIATED_DOMAINS'})
        self.assertEqual(payload['data']['relationships']['bundleId']['data']['id'],'existing')
    def test_wrong_signing_prefix_never_mutates(self):
        calls,api=self.fixture(team='UNEXPECTED')
        with self.assertRaises(ValueError):links.ensure(api)
        self.assertTrue(all(call[1]=='GET' for call in calls))

    def test_partial_default_capability_inventory_cannot_enable_a_duplicate(self):
        calls,base_api=self.fixture()
        def api(path,method='GET',payload=None):
            result=base_api(path,method,payload)
            if path.endswith('/bundleIdCapabilities'):
                result['links']={'next':'https://api.appstoreconnect.apple.com/next-capabilities'}
            return result
        with self.assertRaisesRegex(ValueError,'Incomplete capability inventory'):
            links.ensure(api)
        self.assertTrue(all(call[1]=='GET' for call in calls))


if __name__=='__main__':unittest.main()
