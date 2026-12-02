"""Exercise the release script's certificate extraction with real macOS tools."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == 'darwin', 'Requires real macOS codesign')
class CertificateExtractionTests(unittest.TestCase):
    def test_release_command_extracts_leaf_and_rejects_missing_code(self):
        script = Path(__file__).with_name('testflight.sh').read_text()
        commands = [line for line in script.splitlines()
                    if line.startswith('codesign ') and '--extract-certificates' in line]
        self.assertEqual(len(commands), 1)
        with tempfile.TemporaryDirectory(prefix='Arrify signing check ') as directory:
            root = Path(directory)
            app = root / 'verify/Payload/Arrify.app'
            app.parent.mkdir(parents=True)
            # An Apple-signed executable supplies a real certificate chain without
            # access to any developer certificate, private key, or signing account.
            app.symlink_to('/bin/ls')
            env = dict(os.environ, SIGNING_DIR=str(root), VERIFY_DIR=str(root / 'verify'))
            result = subprocess.run(['bash', '-eu', '-c', commands[0]], env=env,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            leaf = root / 'distribution-cert-0'
            self.assertTrue(leaf.is_file(), 'Release command did not produce the leaf certificate')
            subprocess.run(['openssl', 'x509', '-inform', 'DER', '-in', str(leaf), '-noout'],
                           check=True, capture_output=True)
            for certificate in root.glob('distribution-cert-*'):
                certificate.unlink()
            app.unlink()
            missing = subprocess.run(['bash', '-eu', '-c', commands[0]], env=env,
                                     capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0)
            self.assertFalse(leaf.exists(), 'Missing code must not yield signing evidence')


if __name__ == '__main__':
    unittest.main()
