"""Exercise real archive/export metadata guards without Apple credentials."""
import contextlib
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'tools/testflight_archive.sh'
spec = importlib.util.spec_from_file_location('distribution_fixture', ROOT / 'ios/tools/test_distribution_entitlements.py')
fixture = importlib.util.module_from_spec(spec); spec.loader.exec_module(fixture)


class VersionedExportTests(fixture.DistributionCapabilityTests):
    def setUp(self):
        super().setUp()
        text = SCRIPT.read_text().split("<<'PYVERIFY'\n", 1)[1].split('\nPYVERIFY', 1)[0]
        self.audit = compile(text, 'testflight_archive.sh:PYVERIFY', 'exec')
        self.versions = ['0.4.1'] * 3
        self.builds = ['75'] * 3

    def verify(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); app = root/'verify/Payload/Arrify.app'; app.mkdir(parents=True)
            for path, value in [(root/'app-entitlements.plist', self.app), (root/'profile.plist', self.profile)]:
                path.write_bytes(plistlib.dumps(value))
            bundles = [app, app/'Extensions/Remote.appex', app/'Extensions/Live.appex']
            for index, bundle in enumerate(bundles):
                bundle.mkdir(parents=True, exist_ok=True)
                (bundle/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.robnets.arrify',
                    'CFBundleVersion':self.builds[index], 'CFBundleShortVersionString':self.versions[index]}))
            (root/'distribution-cert-0').write_bytes(b'fixture-signing-certificate')
            with patch.dict(os.environ, SIGNING_DIR=temp, BUILD_NUMBER='75', APP_VERSION='0.4.1'), patch('builtins.print'):
                exec(self.audit, {'__name__':'__main__'})

    def test_wrong_version_in_any_exported_bundle_blocks_upload(self):
        for index in range(3):
            self.versions = ['0.4.1'] * 3; self.versions[index] = '0.4.0'
            with self.subTest(bundle=index), self.assertRaises(AssertionError): self.verify()

    def test_wrong_build_in_any_exported_bundle_blocks_upload(self):
        for index in range(3):
            self.builds = ['75'] * 3; self.builds[index] = '74'
            with self.subTest(bundle=index), self.assertRaises(AssertionError): self.verify()


class ArchiveVersionTests(unittest.TestCase):
    def test_preflight_uses_release_tooling_instead_of_the_pinned_app_helper(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            checkout = root/'qualified-app'; stale = checkout/'tools/song_link_capability.py'
            current = root/'release-tooling/tools/song_link_capability.py'
            for helper, code in [(stale, 38), (current, 37)]:
                helper.parent.mkdir(parents=True, exist_ok=True)
                helper.write_text("from pathlib import Path\nPath(__file__).with_suffix('.called').write_text('called')\nraise SystemExit(" + str(code) + ")\n")
            script = current.with_name('testflight_archive.sh')
            script.write_bytes(SCRIPT.read_bytes())
            env = {**os.environ, 'ASC_KEY_ID':'fixture', 'ASC_ISSUER_ID':'fixture', 'ASC_PRIVATE_KEY':'fixture',
                   'RUNNER_TEMP':temp, 'BUILD_NUMBER':'86', 'APP_VERSION':'0.4.1',
                   'RELEASE_DIAGNOSTICS_REPOSITORY':'fixture/private', 'RELEASE_DIAGNOSTICS_TOKEN':'fixture'}
            result = subprocess.run(['bash',str(script)], cwd=checkout, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 37, result.stderr)
            self.assertTrue(current.with_suffix('.called').is_file())
            self.assertFalse(stale.with_suffix('.called').exists())

    def test_archive_checks_app_and_both_extensions_before_export(self):
        text = SCRIPT.read_text().split("<<'PYARCHIVEVERSION'\n", 1)[1].split('\nPYARCHIVEVERSION', 1)[0]
        audit = compile(text, 'testflight_archive.sh:PYARCHIVEVERSION', 'exec')
        with tempfile.TemporaryDirectory() as temp, contextlib.chdir(temp), patch.dict(os.environ, BUILD_NUMBER='75', APP_VERSION='0.4.1'), patch('builtins.print'):
            app = Path('build/Arrify.xcarchive/Products/Applications/Arrify.app')
            bundles = [app, app/'Extensions/Remote.appex', app/'Extensions/Live.appex']
            for bundle in bundles:
                bundle.mkdir(parents=True, exist_ok=True)
                (bundle/'Info.plist').write_bytes(plistlib.dumps({'CFBundleVersion':'75','CFBundleShortVersionString':'0.4.1'}))
            exec(audit, {})
            for bundle in bundles:
                plist = bundle/'Info.plist'; original = plist.read_bytes()
                plist.write_bytes(plistlib.dumps({'CFBundleVersion':'75','CFBundleShortVersionString':'0.4.0'}))
                with self.subTest(bundle=str(bundle)), self.assertRaises(AssertionError): exec(audit, {})
                plist.write_bytes(original)

    def test_invalid_version_cannot_inject_build_settings(self):
        env = {**os.environ, 'ASC_KEY_ID':'fixture','ASC_ISSUER_ID':'fixture','ASC_PRIVATE_KEY':'fixture',
               'RUNNER_TEMP':'/tmp','BUILD_NUMBER':'75','APP_VERSION':'0.4.1\nCODE_SIGNING_ALLOWED=YES'}
        result = subprocess.run(['bash',str(SCRIPT)], env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Invalid app version', result.stderr)

    def test_existing_signing_source_and_symbol_guards_are_preserved(self):
        # Compare all existing release logic, not selected security keywords.
        text = SCRIPT.read_text()
        text = text.replace('# Release tooling for an independently pinned, fully qualified app checkout.\n# Keep signing/retention guards aligned with ios/tools/testflight.sh.', '# Called only by the protected, manually dispatched TestFlight workflow.')
        text = text.replace('python3 "$(dirname -- "${BASH_SOURCE[0]}")/song_link_capability.py"', 'python3 tools/song_link_capability.py')
        start = text.index(': "${APP_VERSION:')
        end = text.index(': "${RELEASE_DIAGNOSTICS_REPOSITORY:', start)
        text = text[:start] + text[end:]
        text = text.replace(' MARKETING_VERSION="$APP_VERSION"', '')
        start = text.index('# Check the actual archive before export or upload, including both extensions.')
        end = text.index('# Preserve symbols immediately:', start)
        text = text[:start] + text[end:]
        start = text.index("assert info.get('CFBundleShortVersionString')")
        end = text.index("assert profile.get('application-identifier')", start)
        text = text[:start] + text[end:]
        self.assertEqual(text, (ROOT/'ios/tools/testflight.sh').read_text())


if __name__ == '__main__': unittest.main()
