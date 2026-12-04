import hashlib
import json
import os
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import release_diagnostics as retention
import symbolicate_diagnostics as symbolication

UUID = '00000000-0000-0000-0000-000000000062'
OTHER = '00000000-0000-0000-0000-000000000061'
SOURCE = 'a' * 40


class RetentionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.archive = self.root / 'Arrify.xcarchive'
        self.app = self.archive / 'Products/Applications/Arrify.app'
        self.app.mkdir(parents=True)
        self.info = dict(CFBundleIdentifier='com.robnets.arrify', CFBundleVersion='62',
                         CFBundleShortVersionString='0.3.0', CFBundleExecutable='Arrify')
        (self.app / 'Info.plist').write_bytes(plistlib.dumps(self.info))
        (self.app / 'Arrify').write_bytes(b'executable')
        self.symbol = self.archive / 'dSYMs/Arrify.app.dSYM/Contents/Resources/DWARF/Arrify'
        self.symbol.parent.mkdir(parents=True)
        self.symbol.write_bytes(b'symbols')
        (self.symbol.parents[2] / 'Info.plist').write_bytes(plistlib.dumps({'CFBundlePackageType': 'dSYM'}))
        (self.archive / '.env').write_text('PRIVATE_KEY=do-not-export')
        (self.symbol.parents[2] / 'private-key.txt').write_text('do-not-export')
        self.receipt = self.root / 'qualification.json'
        self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40,
            'jobs': [{'job': 1, 'name': 'qualify (iPhone, app, all)', 'conclusion': 'success', 'token': 'do-not-export'}]}))

    def command(self, *args):
        if args == ('git', 'rev-parse', 'HEAD^{tree}'): return 'b' * 40
        if args[:2] == ('git', 'rev-parse'): return SOURCE
        if args[0] == 'xcodebuild': return 'Xcode 27.1\nBuild version fixture'
        if args[:2] == ('xcrun', 'dwarfdump'): return f'UUID: {UUID} (arm64) fixture'
        return '27.1'

    def package(self, exported=None):
        with patch.object(retention, 'run', side_effect=self.command), patch.dict(os.environ, BUILD_NUMBER='62'):
            return retention.package(self.archive, exported, self.receipt, self.root / 'output')

    def test_archive_checkpoint_contains_only_symbols_and_sanitized_metadata(self):
        bundle, manifest = self.package()
        self.assertEqual(manifest['stage'], 'archive')
        self.assertEqual(manifest['testerAvailability'], 'not-established')
        self.assertEqual(manifest['archiveUUIDs'], {'Arrify': [('arm64', UUID)]})
        with tarfile.open(bundle) as tar:
            files = [x.name for x in tar.getmembers() if x.isfile()]
            self.assertEqual(set(files), {'manifest.json', 'dSYMs/Arrify.app.dSYM/Contents/Info.plist',
                'dSYMs/Arrify.app.dSYM/Contents/Resources/DWARF/Arrify'})
            self.assertNotIn(b'do-not-export', tar.extractfile('manifest.json').read())
        self.assertEqual(bundle.stat().st_mode & 0o777, 0o600)

    def test_export_must_match_archive_and_symbols(self):
        bundle, manifest = self.package(self.app)
        self.assertEqual(manifest['exportedUUIDs'], manifest['archiveUUIDs'])
        self.assertEqual(bundle.name, 'export-diagnostics.tar.gz')
        with self.assertRaisesRegex(ValueError, 'dSYM'):
            retention.verify_matches({'Arrify': [('arm64', OTHER)]}, {'Arrify': [('arm64', UUID)]})

    def test_export_thinning_keeps_exact_identity_per_executable(self):
        archived = {'Arrify': [('arm64', UUID), ('arm64e', OTHER)]}
        retention.verify_export(archived, {'Arrify': [('arm64', UUID)]})
        with self.assertRaisesRegex(ValueError, 'Exported UUIDs'):
            retention.verify_export(archived, {'Arrify': [('arm64', OTHER)]})
        with self.assertRaisesRegex(ValueError, 'Exported UUIDs'):
            retention.verify_export(archived, {'WrongApp': [('arm64', UUID)]})

    def test_wrong_build_and_qualification_source_stop_retention(self):
        self.info['CFBundleVersion'] = '61'
        (self.app / 'Info.plist').write_bytes(plistlib.dumps(self.info))
        with self.assertRaisesRegex(ValueError, 'Unexpected'):
            self.package()
        with self.assertRaisesRegex(ValueError, 'source'):
            retention.qualification(self.receipt, 'c' * 40)

    def test_symbol_symlink_is_rejected(self):
        self.symbol.unlink()
        self.symbol.symlink_to(self.archive / '.env')
        with self.assertRaisesRegex(ValueError, 'symlinks'):
            self.package()

    def test_public_destination_rejected_before_upload(self):
        class Response:
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def read(self): return b'{"private": false}'
        class Opener:
            def open(self, *args, **kwargs): return Response()
        bundle, manifest = self.package()
        with patch.dict(os.environ, RELEASE_DIAGNOSTICS_REPOSITORY='fixture/private', RELEASE_DIAGNOSTICS_TOKEN='fixture'), \
                patch.object(retention.urllib.request, 'build_opener', return_value=Opener()):
            with self.assertRaisesRegex(ValueError, 'non-private'):
                retention.private_upload(bundle, manifest)

    def test_qualification_and_both_checkpoints_precede_upload(self):
        script = (Path(__file__).parent / 'testflight.sh').read_text()
        archive_checkpoint = script.index('python3 ios/tools/release_diagnostics.py')
        export_checkpoint = script.index('--exported-app')
        self.assertLess(archive_checkpoint, script.index('-exportArchive'))
        self.assertLess(export_checkpoint, script.index('--upload-app'))

    def test_symbolication_matches_uuid_and_leaves_unknown_frames_unresolved(self):
        bundle, _ = self.package(self.app)
        symbols = self.root / 'symbols'
        with tarfile.open(bundle) as tar: tar.extractall(symbols, filter='data')
        report = self.root / 'report.json'
        report.write_text(json.dumps([{'kind': 'crash', 'frames': [
            {'binaryUUID': UUID, 'offset': 42, 'thread': 0, 'depth': 1, 'parent': 0},
            {'binaryUUID': OTHER, 'offset': 100}]}]))
        def run(args, **kwargs):
            return f'UUID: {UUID} (arm64) fixture' if args[1] == 'dwarfdump' else 'Playback.foo() + 42'
        with patch.object(symbolication.subprocess, 'check_output', side_effect=run):
            result = symbolication.symbolicate(report, symbols)
        self.assertTrue(result[0]['frames'][0]['resolved'])
        self.assertEqual(result[0]['frames'][0]['thread'], 0)
        self.assertFalse(result[0]['frames'][1]['resolved'])
        (symbols / 'dSYMs/Arrify.app.dSYM/Contents/Resources/DWARF/Arrify').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'checksum'):
            symbolication.symbolicate(report, symbols)

    def test_manifest_cannot_escape_symbol_directory(self):
        root = self.root / 'symbols'; root.mkdir()
        (root / 'manifest.json').write_text(json.dumps({'symbolUUIDs': {'../qualification.json': [['arm64', UUID]]}, 'files': {}}))
        with self.assertRaisesRegex(ValueError, 'path'):
            symbolication.symbolicate(self.receipt, root)


if __name__ == '__main__': unittest.main()
