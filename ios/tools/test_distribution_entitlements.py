"""Exercise the actual pre-upload verification against sanitized signed fixtures.

These fixtures check audit decisions, not Apple's signing or portal state. The
protected macOS workflow still inspects the real exported app before upload.
"""
import copy
import datetime as dt
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
CAPABILITIES = (
    'com.apple.developer.carplay-audio',
    'com.apple.developer.siri',
    'com.apple.developer.networking.multipath',
    'com.apple.developer.wireless-insights.service-predictions',
)


class DistributionCapabilityTests(unittest.TestCase):
    def setUp(self):
        script = Path(__file__).with_name('testflight.sh').read_text()
        source = script.split("<<'PYVERIFY'\n",1)[1].split('\nPYVERIFY',1)[0]
        self.audit = compile(source, 'testflight.sh:PYVERIFY', 'exec')
        self.app = {
            'application-identifier':'VW3VH2HPTV.com.robnets.arrify',
            'com.apple.developer.team-identifier':'VW3VH2HPTV',
            'aps-environment':'production',
            **{key:True for key in CAPABILITIES},
            'com.apple.developer.associated-domains':['applinks:arrify.robnets.com'],
        }
        self.profile = {
            'Entitlements':copy.deepcopy(self.app),
            'TeamIdentifier':['VW3VH2HPTV'],
            'ExpirationDate':dt.datetime(2099,1,1),
            'DeveloperCertificates':[b'fixture-signing-certificate'],
        }

    def verify(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            app=root/'verify/Payload/Arrify.app';app.mkdir(parents=True)
            for path,value in [(root/'app-entitlements.plist',self.app),
                               (root/'profile.plist',self.profile),
                               (app/'Info.plist',{'CFBundleIdentifier':'com.robnets.arrify','CFBundleVersion':'123'})]:
                path.write_bytes(plistlib.dumps(value))
            (root/'distribution-cert-0').write_bytes(b'fixture-signing-certificate')
            with patch.dict(os.environ,{'SIGNING_DIR':temp,'BUILD_NUMBER':'123'}), patch('builtins.print'):
                exec(self.audit,{'__name__':'__main__'})

    def test_complete_distribution_fixture_passes(self):
        self.verify()

    def test_missing_or_nonboolean_capability_in_either_app_or_profile_blocks_upload(self):
        for target in ('app','profile'):
            for key in CAPABILITIES:
                for invalid in (None,False,1,'true'):
                    with self.subTest(target=target,key=key,value=invalid):
                        self.setUp()
                        ent=self.app if target=='app' else self.profile['Entitlements']
                        if invalid is None: ent.pop(key)
                        else: ent[key]=invalid
                        with self.assertRaises(AssertionError): self.verify()

    def test_other_distribution_guards_remain_required(self):
        for target,key,value in [
            ('app','aps-environment','development'),
            ('profile','aps-environment','development'),
            ('app','get-task-allow',True),
            ('profile','get-task-allow',True),
            ('app','application-identifier','VW3VH2HPTV.com.robnets.arrify.remotemedia'),
            ('profile','com.apple.developer.team-identifier','WRONGTEAM'),
        ]:
            with self.subTest(target=target,key=key):
                self.setUp()
                ent=self.app if target=='app' else self.profile['Entitlements']
                ent[key]=value
                with self.assertRaises(AssertionError): self.verify()
        self.setUp();self.profile['DeveloperCertificates']=[b'different-certificate']
        with self.assertRaises(AssertionError): self.verify()
        self.setUp();self.profile['ProvisionedDevices']=['private-device']
        with self.assertRaises(AssertionError): self.verify()

    def test_song_link_domain_must_be_signed_and_authorized_by_profile(self):
        self.profile['Entitlements']['com.apple.developer.associated-domains']=['*'];self.verify()
        self.app['com.apple.developer.associated-domains']=['applinks:unrelated.invalid']
        with self.assertRaises(AssertionError):self.verify()
        self.setUp();self.profile['Entitlements'].pop('com.apple.developer.associated-domains')
        with self.assertRaises(AssertionError):self.verify()

    def test_requested_network_capabilities_are_app_only(self):
        app=plistlib.loads((ROOT/'App/Arrify.entitlements').read_bytes())
        for key in CAPABILITIES: self.assertIs(app[key],True)
        for path in (ROOT/'RemoteMedia/ArrifyRemoteMedia.entitlements',):
            extension=plistlib.loads(path.read_bytes())
            for key in CAPABILITIES: self.assertNotIn(key,extension)


if __name__ == '__main__': unittest.main()
