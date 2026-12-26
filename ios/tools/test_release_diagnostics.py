import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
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
        self.root = Path(self.temp.name).resolve()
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
        with patch.object(retention, 'run', side_effect=self.command), patch.dict(os.environ, BUILD_NUMBER='62'), \
                patch.object(symbolication.subprocess, 'check_output', side_effect=self.symbol_command):
            return retention.package(self.archive, exported, self.receipt, self.root / 'output')

    def symbol_command(self, args, **kwargs):
        if args[1] == 'dwarfdump': return f'UUID: {UUID} (arm64) fixture'
        if args[1] == 'nm': return '0000000100004020 T _main\n0000000100004040 t _other\n'
        if args[1] == 'otool':
            return ('fixture:\nLoad command 0\n      cmd LC_SEGMENT_64\n  cmdsize 72\n'
                    '  segname __PAGEZERO\n   vmaddr 0x0000000000000000\n   vmsize 0x0000000100000000\n'
                    'Load command 1\n      cmd LC_SEGMENT_64\n  cmdsize 232\n  segname __TEXT\n'
                    '   vmaddr 0x0000000100000000\n   vmsize 0x0000000000008000\n'
                    'Section\n  sectname __text\n   segname __TEXT\n')
        if args[1] == 'atos': return 'main (in Arrify) (private/source/path.swift:12)\n'
        self.fail('Unexpected symbolication command')

    def exported_symbols(self):
        bundle, manifest = self.package(self.app)
        symbols = self.root / 'symbols'
        with tarfile.open(bundle) as tar: tar.extractall(symbols, filter='data')
        return symbols, manifest

    def test_failed_execution_retains_only_verified_positive_cases_and_exclusions(self):
        row = {'job': 7, 'name': 'missing-ipad-ui (1)', 'conclusion': 'failure',
               'methods': 1, 'skips': 0, 'selectedCases': ['LaunchTests/testPassed'],
               'excludedFailures': ['LaunchTests/testTimeout'], 'token': 'do-not-export'}
        self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40, 'jobs': [row]}))
        result = retention.qualification(self.receipt, SOURCE)['jobs'][0]
        self.assertEqual(result['conclusion'], 'failure')
        self.assertEqual(result['selectedCases'], row['selectedCases'])
        self.assertEqual(result['excludedFailures'], row['excludedFailures'])
        self.assertNotIn('token', result)

    def test_successful_selected_phone_cases_retain_exact_permitted_skips(self):
        row = {'job': 8, 'conclusion': 'success', 'methods': 2, 'skips': 1,
               'selectedCases': ['LaunchTests/testPassed', 'LaunchTests/testTabletOnly'],
               'skippedMethods': ['LaunchTests/testTabletOnly']}
        self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40, 'jobs': [row]}))
        self.assertEqual(retention.qualification(self.receipt, SOURCE)['jobs'][0]['skippedMethods'], row['skippedMethods'])
        row['skippedMethods'] = ['LaunchTests/testNotSelected']
        self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40, 'jobs': [row]}))
        with self.assertRaises(ValueError): retention.qualification(self.receipt, SOURCE)

    def test_failed_job_without_selected_case_proof_is_rejected(self):
        self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40,
            'jobs': [{'job': 7, 'conclusion': 'failure'}]}))
        with self.assertRaisesRegex(ValueError, 'retained case proof'):
            retention.qualification(self.receipt, SOURCE)

    def test_invalid_partial_case_provenance_is_rejected(self):
        original = {'job': 7, 'conclusion': 'failure', 'methods': 1, 'skips': 0,
                    'selectedCases': ['LaunchTests/testPassed'], 'excludedFailures': ['LaunchTests/testTimeout']}
        for changes in ({'excludedFailures': []}, {'excludedFailures': [{}]}, {'excludedFailures': ['LaunchTests/testPassed']},
                        {'selectedCases': [{}]}, {'methods': 2}, {'skips': 1},
                        {'selectedCases': ['LaunchTests/testPassed', 'LaunchTests/testPassed']},
                        {'selectedCases': ['unsafe/path/testValue']}):
            with self.subTest(changes=changes):
                self.receipt.write_text(json.dumps({'source': SOURCE, 'tree': 'b' * 40, 'jobs': [{**original, **changes}]}))
                with self.assertRaises(ValueError): retention.qualification(self.receipt, SOURCE)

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

    def test_export_retains_synthetic_main_proof_with_exact_offset_and_hash(self):
        symbols, manifest = self.exported_symbols()
        proof_path = symbols / 'synthetic-symbolication-proof.json'
        proof = json.loads(proof_path.read_text())
        self.assertTrue(manifest['syntheticSymbolicationVerified'])
        self.assertEqual(proof['purpose'], 'synthetic-release-symbolication-validation')
        self.assertFalse(proof['realCrash'])
        self.assertEqual(proof['frames'], [{'architecture': 'arm64', 'binaryUUID': UUID, 'offset': 0x4020,
            'expectedSymbol': 'main', 'resolved': True, 'symbolSHA256': hashlib.sha256(b'symbols').hexdigest()}])
        self.assertEqual(manifest['files'][proof_path.name], hashlib.sha256(proof_path.read_bytes()).hexdigest())
        self.assertNotIn('private/source', proof_path.read_text())
        self.assertNotIn('crash', proof_path.read_text().lower().replace('realcrash', ''))
        with patch.object(symbolication.subprocess, 'check_output', side_effect=self.symbol_command) as command:
            symbolication.validate_archived_main(self.app / 'Arrify', symbols)
        atos = [call.args[0] for call in command.call_args_list if call.args[0][1] == 'atos']
        self.assertEqual(len(atos), 1)
        self.assertEqual(atos[0][-4:], ['-arch', 'arm64', '-offset', '0x4020'])

    def test_known_frame_rejects_hex_wrong_function_wrong_image_and_empty_resolution(self):
        symbols, _ = self.exported_symbols()
        for answer in ('0x4020', 'other (in Arrify) + 4', 'main (in Other) + 4', '', 'main_suffix (in Arrify)'):
            def command(args, **kwargs):
                return answer if args[1] == 'atos' else self.symbol_command(args, **kwargs)
            with self.subTest(answer=answer), patch.object(symbolication.subprocess, 'check_output', side_effect=command):
                with self.assertRaisesRegex(ValueError, 'did not resolve'):
                    symbolication.validate_archived_main(self.app / 'Arrify', symbols)

    def test_known_frame_rejects_missing_ambiguous_or_out_of_range_main(self):
        symbols, _ = self.exported_symbols()
        for names in ('0000000100004020 U _main', '0000000100004020 T _other',
                      '0000000100004020 T _main\n0000000100004030 T _main',
                      '0000000100008000 T _main', '00000000fffffff0 T _main'):
            def command(args, **kwargs):
                return names if args[1] == 'nm' else self.symbol_command(args, **kwargs)
            with self.subTest(names=names), patch.object(symbolication.subprocess, 'check_output', side_effect=command) as run:
                with self.assertRaises(ValueError): symbolication.validate_archived_main(self.app / 'Arrify', symbols)
                self.assertFalse(any(c.args[0][1] == 'atos' for c in run.call_args_list))

    def test_known_frame_rejects_missing_or_duplicate_text_segment(self):
        symbols, _ = self.exported_symbols()
        commands = self.symbol_command(['xcrun', 'otool'])
        for output in (commands.replace('segname __TEXT', 'segname __DATA'), commands + commands):
            def command(args, **kwargs):
                return output if args[1] == 'otool' else self.symbol_command(args, **kwargs)
            with self.subTest(output=output), patch.object(symbolication.subprocess, 'check_output', side_effect=command):
                with self.assertRaisesRegex(ValueError, 'text segment'):
                    symbolication.validate_archived_main(self.app / 'Arrify', symbols)

    def test_known_frame_rechecks_archive_uuid_and_symbol_bytes(self):
        symbols, _ = self.exported_symbols()
        def command(args, **kwargs):
            if args[1] == 'dwarfdump' and args[-1] == str(self.app / 'Arrify'):
                return f'UUID: {OTHER} (arm64) fixture'
            return self.symbol_command(args, **kwargs)
        with patch.object(symbolication.subprocess, 'check_output', side_effect=command):
            with self.assertRaisesRegex(ValueError, 'UUID mismatch'):
                symbolication.validate_archived_main(self.app / 'Arrify', symbols)
        def tamper(args, **kwargs):
            if args[1] == 'nm': Path(args[-1]).write_bytes(b'changed-after-first-verification')
            return self.symbol_command(args, **kwargs)
        with patch.object(symbolication.subprocess, 'check_output', side_effect=tamper):
            with self.assertRaisesRegex(ValueError, 'checksum'):
                symbolication.validate_archived_main(self.app / 'Arrify', symbols)

    def test_failed_synthetic_proof_stops_export_before_private_upload(self):
        self.package()  # A previous archive checkpoint remains available.
        with patch.object(retention, 'run', side_effect=self.command), patch.dict(os.environ, BUILD_NUMBER='62'), \
                patch.object(retention, 'validate_archived_main', side_effect=ValueError('synthetic rejection')), \
                patch.object(retention, 'private_upload') as upload, patch('sys.argv', ['release_diagnostics.py',
                    '--archive', str(self.archive), '--exported-app', str(self.app),
                    '--qualification', str(self.receipt), '--output', str(self.root / 'output')]):
            with self.assertRaisesRegex(ValueError, 'synthetic rejection'): retention.main()
        upload.assert_not_called()
        self.assertTrue((self.root / 'output/archive-diagnostics.tar.gz').is_file())
        self.assertFalse((self.root / 'output/export-diagnostics.tar.gz').exists())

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

    def test_export_proof_accepts_system_symlink_in_trusted_temporary_directory(self):
        actual = self.root / 'real-tmp'; actual.mkdir()
        alias = self.root / 'system-tmp'; alias.symlink_to(actual, target_is_directory=True)
        with patch.object(retention.tempfile, 'tempdir', str(alias)):
            bundle, manifest = self.package(self.app)
        self.assertTrue(manifest['syntheticSymbolicationVerified'])
        self.assertTrue(bundle.is_file())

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

    def test_matching_uuid_does_not_mark_unresolved_atos_text_as_a_symbol(self):
        symbols, _ = self.exported_symbols()
        report = self.root / 'unknown-offset.json'
        report.write_text(json.dumps([{'kind': 'crash', 'frames': [{'binaryUUID': UUID, 'offset': 0}]}]))
        for answer in ('0x0', '0x0000000000000000 (in Arrify)', '??? (in Arrify)', ''):
            def command(args, **kwargs):
                return answer if args[1] == 'atos' else self.symbol_command(args, **kwargs)
            with self.subTest(answer=answer), patch.object(symbolication.subprocess, 'check_output', side_effect=command):
                result = symbolication.symbolicate(report, symbols)
            self.assertFalse(result[0]['frames'][0]['resolved'])


@unittest.skipUnless(sys.platform == 'darwin', 'Requires the real macOS symbol tools')
class NativeSymbolicationTests(unittest.TestCase):
    def test_real_macho_main_resolves_through_verified_offset_symbolicator(self):
        # Compile a disposable fixture, never run it or use it as release evidence.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            source = root / 'fixture.c'; source.write_text('int main(void) { return 0; }\n')
            binary = root / 'Arrify'
            subprocess.run(['xcrun', '--sdk', 'macosx', 'clang', '-g', '-O0', str(source), '-o', str(binary)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            symbols = root / 'symbols'; symbols.mkdir()
            bundle = symbols / 'Arrify.app.dSYM'
            subprocess.run(['xcrun', 'dsymutil', str(binary), '-o', str(bundle)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            dwarf = bundle / 'Contents/Resources/DWARF/Arrify'
            relative = str(dwarf.relative_to(symbols))
            rows = retention.uuids(binary)
            manifest = dict(source=SOURCE, build='999', version='0.4.0', exportedUUIDs={'Arrify': rows},
                symbolUUIDs={relative: retention.uuids(dwarf)}, files={relative: hashlib.sha256(dwarf.read_bytes()).hexdigest()})
            (symbols / 'manifest.json').write_text(json.dumps(manifest))
            # Only this generated C fixture is diagnostic output. Never log
            # symbols/addresses from an archive or a user's crash report here.
            for arch, _ in rows:
                names = subprocess.check_output(['xcrun', 'nm', '-arch', arch, '-n', str(dwarf)], text=True, stderr=subprocess.PIPE)
                matches = re.findall(r'^([0-9a-fA-F]+)\s+[Tt]\s+_main\s*$', names, re.M)
                self.assertEqual(len(matches), 1)
                address = int(matches[0], 16)
                commands = subprocess.check_output(['xcrun', 'otool', '-arch', arch, '-l', str(binary)], text=True, stderr=subprocess.PIPE)
                bases = re.findall(r'(?m)^\s*segname __TEXT\s*\n\s*vmaddr (0x[0-9a-fA-F]+)\s*$', commands)
                self.assertEqual(len(bases), 1)
                base = int(bases[0], 16)
                results = {}
                for mode, arguments in [('binary-offset', ['-offset', hex(address - base)]),
                                        ('explicit-load-address', ['-l', hex(base), hex(address)]),
                                        ('old-zero-load-address', ['-l', '0', hex(address - base)])]:
                    result = subprocess.run(['xcrun', 'atos', '-o', str(dwarf), '-arch', arch, *arguments],
                                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    results[mode] = {'exit': result.returncode, 'output': result.stdout.strip().replace(str(root), '<fixture>')[:1000]}
                print(json.dumps({'syntheticToolFixtureOnly': True, 'architecture': arch,
                                  'knownSymbol': 'main', 'offset': address - base, 'results': results}), flush=True)
                self.assertEqual(results['binary-offset']['exit'], 0)
                self.assertEqual(results['explicit-load-address']['exit'], 0)
                self.assertEqual(results['binary-offset']['output'], results['explicit-load-address']['output'])
            proof = symbolication.validate_archived_main(binary, symbols)
            self.assertFalse(proof['realCrash'])
            self.assertEqual(len(proof['frames']), len(rows))
            self.assertTrue(all(row['resolved'] and row['expectedSymbol'] == 'main' for row in proof['frames']))
            # A distant address outside this tiny Mach-O has no matching symbol.
            report = root / 'unknown-offset.json'
            report.write_text(json.dumps([{'kind': 'crash', 'frames': [{'binaryUUID': rows[0][1], 'offset': 0x7fffffffffffffff}]}]))
            unknown = symbolication.symbolicate(report, symbols)
            self.assertFalse(unknown[0]['frames'][0]['resolved'])


if __name__ == '__main__': unittest.main()


class NonTestFailureRetentionTests(unittest.TestCase):
    def test_preserves_failed_metadata_check_and_completed_test_cases(self):
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'qualification.json'
            row=dict(job=9,conclusion='failure',methods=1,skips=0,selectedCases=['LaunchTests/testPassed'],failedChecks=['simulator-siri-metadata-extraction'])
            path.write_text(json.dumps(dict(source=SOURCE,tree='b'*40,jobs=[row])))
            result=retention.qualification(path,SOURCE)['jobs'][0]
            self.assertEqual(result['conclusion'],'failure')
            self.assertEqual(result['selectedCases'],row['selectedCases'])
            self.assertEqual(result['failedChecks'],row['failedChecks'])
            self.assertNotIn('excludedFailures',result)

    def test_unknown_mislabelled_or_unproved_non_test_failure_is_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'qualification.json'
            original=dict(job=9,conclusion='failure',methods=1,skips=0,selectedCases=['LaunchTests/testPassed'],failedChecks=['simulator-siri-metadata-extraction'])
            variants=[dict(original,failedChecks=['signing']),dict(original,conclusion='success'),dict(original,excludedFailures=['LaunchTests/testOther'])]
            missing=dict(original);missing.pop('selectedCases');variants.append(missing)
            for row in variants:
                path.write_text(json.dumps(dict(source=SOURCE,tree='b'*40,jobs=[row])))
                with self.assertRaises(ValueError):retention.qualification(path,SOURCE)
