import base64
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch
import zipfile


spec = importlib.util.spec_from_file_location('reuse', Path(__file__).resolve().parents[1] / 'tools/testflight_evidence_reuse.py')
reuse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reuse)
TARGET, TESTED, DRIVER = 'a' * 40, 'b' * 40, 'c' * 40
REPO = 'owner/project'


class Repository:
    def __init__(self):
        ui = ['testOne', 'testTwo', 'testThree'] + [p.split('/')[1] for p in reuse.PHONE_SKIPS]
        files = {
            'ios/App/main.swift': b'let production = 1',
            'ios/Package.swift': b'package inputs',
            'ios/Sources/Core.swift': b'core inputs',
            'ios/AppTests/Tests.swift': b'class Tests: XCTestCase { func testA() {} func testB() {} }',
            'ios/Tests/CoreTests.swift': b'class CoreTests: XCTestCase { func testCore() {} }',
            'ios/UITests/Cases.swift': ('class LaunchTests: XCTestCase { ' + ' '.join('func ' + m + '() {}' for m in ui) + ' }').encode(),
            '.github/workflows/release-baseline.yml': b'baseline workflow',
            'server.py': b'server inputs', 'web.js': b'web inputs',
        }
        self.files = {TARGET: copy.deepcopy(files), TESTED: copy.deepcopy(files)}

    def snapshot(self, source):
        return {p: ('100644', 'blob', hashlib.sha1(v).hexdigest()) for p, v in self.files[source].items()}

    def tree(self, source):
        return hashlib.sha1(json.dumps(self.snapshot(source), sort_keys=True).encode()).hexdigest()

    def read(self, source, path):
        return self.files[source][path]


class ReuseGuards(unittest.TestCase):
    def setUp(self):
        self.repository = Repository()
        self.runs, self.jobs, self.logs, self.artifacts, self.downloads = {}, {}, {}, {}, {}
        self.cases = reuse.inventory(self.repository, TARGET, 'ios/UITests', qualified=True)
        entries = []
        roles = [('iPhone', 'app', None), ('iPad', 'app', None)] + [(d, 'ui', p) for d in ('iPhone', 'iPad') for p in (0, 1)]
        for index, (device, kind, part) in enumerate(roles):
            run_id, job_id = (100 if device == 'iPad' and kind == 'ui' else index + 1), index + 11
            run = {'id': run_id, 'head_sha': DRIVER, 'path': '.github/workflows/ios-prototype.yml', 'status': 'completed',
                   'conclusion': 'success', 'repository': {'full_name': REPO}, 'head_repository': {'full_name': REPO}}
            self.runs[run_id] = run
            name = f'qualify ({device}, {kind}, {0 if part is None else part})'
            self.jobs[job_id] = {'id': job_id, 'run_id': run_id, 'name': name, 'status': 'completed', 'conclusion': 'success',
                                 'steps': [{'conclusion': 'success'}]}
            header = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n'
            if kind == 'app':
                log = '** TEST BUILD SUCCEEDED **\n** TEST EXECUTE SUCCEEDED **\n' + self.summary(2)
                if device == 'iPhone':
                    log = "Test Suite 'ArrifyCoreTests.xctest' passed at NOW\n" + self.summary(1) + log
            else:
                selected = self.cases[part::2]
                skipped = reuse.PHONE_SKIPS & set(selected) if device == 'iPhone' else set()
                log = '** TEST BUILD SUCCEEDED **\n** TEST EXECUTE SUCCEEDED **\n'
                for case in selected:
                    suite, method = case.split('/')
                    status = 'skipped' if case in skipped else 'passed'
                    log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\n"
                    log += f"Test Case '-[ArrifyUITests.{suite} {method}]' {status} (1.000 seconds).\n"
                log += self.summary(len(selected), len(skipped))
                log += f'UI coverage verified: {len(selected)}/{len(self.cases)} methods in shard {part + 1}/2\n'
            self.logs[job_id] = header + log
            entry = {'device': device, 'kind': kind, 'source': TESTED, 'run': run_id, 'job': job_id, 'jobName': name,
                     'workflowHead': DRIVER, 'workflow': '.github/workflows/ios-prototype.yml',
                     'workflowSha256': reuse.digest(b'native workflow'), 'jobLogSha256': reuse.digest(self.logs[job_id].encode())}
            if part is not None:
                entry['part'] = part
            entries.append(entry)
        self.manifest = {'schema': 1, 'version': '0.4.1', 'build': 88, 'missingNativeRun': 100, 'native': entries,
                         'baseline': {'source': TESTED, 'run': 500, 'jobLogs': {}}}
        self.runs[500] = {'head_sha': TESTED, 'path': '.github/workflows/release-baseline.yml', 'status': 'completed',
                          'conclusion': 'success', 'repository': {'full_name': REPO}, 'head_repository': {'full_name': REPO}}
        for job_id, name in [(501, 'server'), (502, 'web')]:
            self.jobs[job_id] = {'id': job_id, 'name': name, 'status': 'completed', 'conclusion': 'success'}
            body = ('Ran 1301 tests\nMP3/AAC/FLAC encode, probe, decode passed\n503/401/200/404/429 and rotation/revocation passed'
                    if name == 'server' else '# tests 194\n# fail 0')
            self.logs[job_id] = '2026-12-21T01:00:00Z ' + TESTED + '\n' + body
            self.manifest['baseline']['jobLogs'][str(job_id)] = reuse.digest(self.logs[job_id].encode())

    @staticmethod
    def summary(count, skipped=0):
        return f' Executed {count} tests, with ' + (f'{skipped} tests skipped and ' if skipped else '') + '0 failures (0 unexpected)\n'

    def get(self, path):
        if path.startswith('git/commits/'):
            return {'tree': {'sha': self.repository.tree(path.rsplit('/', 1)[1])}}
        if path.startswith('contents/'):
            return {'encoding': 'base64', 'content': base64.b64encode(b'native workflow').decode()}
        if path == 'actions/runs/500/jobs?per_page=100':
            return {'jobs': [self.jobs[501], self.jobs[502]]}
        if path.startswith('actions/runs/'):
            return self.runs[int(path.rsplit('/', 1)[1])]
        if path.startswith('actions/jobs/'):
            return self.jobs[int(path.rsplit('/', 1)[1])]
        if path.startswith('actions/artifacts/'):
            return self.artifacts[int(path.rsplit('/', 1)[1])]
        raise AssertionError(path)

    def verify(self):
        return reuse.verify(REPO, TARGET, self.manifest, self.get, self.logs.__getitem__, self.downloads.__getitem__, self.repository)

    def rehash(self, entry):
        entry['jobLogSha256'] = reuse.digest(self.logs[entry['job']].encode())

    def test_reuses_complete_unchanged_results_with_actual_job_provenance(self):
        receipt = self.verify()
        self.assertEqual(receipt['source'], TARGET)
        self.assertEqual(receipt['uiMethodsPerDevice'], 6)
        self.assertEqual(receipt['appMethodsPerDevice'], 2)
        self.assertEqual(len(receipt['jobs']), 8)
        self.assertTrue(all(row['checkout'] == TESTED for row in receipt['jobs']))

    def test_ci_and_release_tooling_changes_do_not_invalidate_product_tests(self):
        self.repository.files[TARGET]['.github/workflows/ios-prototype.yml'] = b'changed scheduling'
        self.repository.files[TARGET]['tools/testflight_evidence_reuse.py'] = b'changed guard'
        self.repository.files[TARGET]['ios/README.md'] = b'changed documentation'
        self.repository.files[TARGET]['ios/tools/wait_for_host.py'] = b'changed CI admission'
        self.repository.files[TARGET]['ios/tools/release_diagnostics.py'] = b'changed proof serialization'
        self.repository.files[TARGET]['ios/tools/test_release_diagnostics.py'] = b'changed metadata guards'
        self.verify()

    def test_changed_native_build_tool_is_a_changed_product_input(self):
        self.repository.files[TARGET]['ios/tools/package.py'] = b'changed production packaging'
        with self.assertRaisesRegex(reuse.EvidenceError, 'inputs changed'):
            self.verify()

    def test_changed_app_code_cannot_reuse_old_passes(self):
        self.repository.files[TARGET]['ios/App/main.swift'] = b'changed production code'
        with self.assertRaisesRegex(reuse.EvidenceError, 'inputs changed'):
            self.verify()

    def test_changed_app_tests_cannot_reuse_old_app_result(self):
        self.repository.files[TARGET]['ios/AppTests/Tests.swift'] += b'\nfunc testAdded() {}'
        with self.assertRaisesRegex(reuse.EvidenceError, 'inputs changed'):
            self.verify()

    def test_changed_ui_test_or_fixture_cannot_reuse_old_ui_result(self):
        self.repository.files[TARGET]['ios/UITests/Cases.swift'] += b'\n// changed fixture'
        with self.assertRaisesRegex(reuse.EvidenceError, 'inputs changed'):
            self.verify()

    def test_changed_server_or_baseline_recipe_invalidates_baseline(self):
        for path in ('server.py', '.github/workflows/release-baseline.yml'):
            with self.subTest(path=path):
                self.repository.files[TARGET][path] += b'changed'
                with self.assertRaisesRegex(reuse.EvidenceError, 'baseline inputs changed'):
                    self.verify()
                self.repository.files[TARGET][path] = self.repository.files[TESTED][path]

    def test_protected_branch_check_can_verify_only_retained_server_coverage(self):
        rows = reuse.verify_baseline(REPO, TARGET, self.manifest['baseline'], self.get, self.logs.__getitem__, self.repository, 'server')
        self.assertEqual([row['name'] for row in rows], ['server'])

    def test_selected_baseline_check_still_requires_complete_passing_baseline(self):
        self.jobs[502]['conclusion'] = 'failure'
        with self.assertRaisesRegex(reuse.EvidenceError, 'Baseline job failed'):
            reuse.verify_baseline(REPO, TARGET, self.manifest['baseline'], self.get, self.logs.__getitem__, self.repository, 'server')

    def test_failed_selected_job_is_rejected_even_if_log_looks_good(self):
        self.jobs[11]['conclusion'] = 'failure'
        with self.assertRaisesRegex(reuse.EvidenceError, 'did not pass'):
            self.verify()

    def test_other_job_failure_does_not_erase_this_successful_job(self):
        self.runs[1]['conclusion'] = 'failure'
        receipt = self.verify()
        self.assertEqual(receipt['jobs'][0]['containerConclusion'], 'failure')

    def test_failed_phase_cannot_be_hidden_by_later_success(self):
        entry = self.manifest['native'][0]
        self.logs[entry['job']] += '** TEST EXECUTE FAILED **\n'
        self.rehash(entry)
        with self.assertRaisesRegex(reuse.EvidenceError, 'failed XCTest phases'):
            self.verify()

    def test_genuine_combined_test_success_is_accepted_after_successful_prebuild(self):
        entry = self.manifest['native'][2]
        self.logs[entry['job']] = self.logs[entry['job']].replace('** TEST EXECUTE SUCCEEDED **', '** TEST SUCCEEDED **')
        self.rehash(entry)
        self.verify()

    def test_partial_app_suite_and_missing_core_tests_are_rejected(self):
        entry = self.manifest['native'][0]
        original = self.logs[entry['job']]
        for changed in (original.replace('Executed 2 tests', 'Executed 1 tests'), original.replace('ArrifyCoreTests.xctest', 'OtherTests.xctest')):
            self.logs[entry['job']] = changed
            self.rehash(entry)
            with self.assertRaises(reuse.EvidenceError):
                self.verify()

    def test_omitted_or_duplicated_ui_method_is_rejected(self):
        entry = self.manifest['native'][2]
        case_line = next(line for line in self.logs[entry['job']].splitlines(True) if line.startswith('Test Case') and 'started.' not in line)
        self.logs[entry['job']] += case_line
        self.rehash(entry)
        with self.assertRaisesRegex(reuse.EvidenceError, 'omitted, duplicated'):
            self.verify()

    def test_ui_completion_without_a_real_start_is_rejected(self):
        entry = self.manifest['native'][2]
        lines = self.logs[entry['job']].splitlines(True)
        first = next(i for i, line in enumerate(lines) if 'started.' in line)
        self.logs[entry['job']] = ''.join(lines[:first] + lines[first + 1:])
        self.rehash(entry)
        with self.assertRaisesRegex(reuse.EvidenceError, 'UI start evidence'):
            self.verify()

    def test_phone_job_cannot_be_relabelled_as_ipad(self):
        self.manifest['native'][1]['jobName'] = 'qualify (iPhone, app, 0)'
        self.jobs[12]['name'] = 'qualify (iPhone, app, 0)'
        with self.assertRaisesRegex(reuse.EvidenceError, 'device or suite differs'):
            self.verify()

    def test_actual_assertion_is_not_hidden_by_a_passing_final_summary(self):
        entry = self.manifest['native'][0]
        self.logs[entry['job']] += "Tests.swift:42: error: actual assertion failure\n"
        self.rehash(entry)
        with self.assertRaisesRegex(reuse.EvidenceError, 'Actual test or build failure'):
            self.verify()

    def test_missing_device_role_or_wrong_missing_run_is_rejected(self):
        self.manifest['missingNativeRun'] = 101
        with self.assertRaisesRegex(reuse.EvidenceError, 'iPad run differs'):
            self.verify()
        self.manifest['missingNativeRun'] = 100
        self.manifest['native'].pop()
        with self.assertRaisesRegex(reuse.EvidenceError, 'native evidence roles'):
            self.verify()

    def test_job_log_or_workflow_digest_change_is_rejected(self):
        entry = self.manifest['native'][0]
        self.logs[entry['job']] += 'new bytes'
        with self.assertRaisesRegex(reuse.EvidenceError, 'log digest differs'):
            self.verify()
        self.rehash(entry)
        entry['workflowSha256'] = '0' * 64
        with self.assertRaisesRegex(reuse.EvidenceError, 'workflow changed'):
            self.verify()

    def test_unexpected_repository_or_workflow_is_rejected(self):
        self.runs[1]['head_repository']['full_name'] = 'outside/fork'
        with self.assertRaisesRegex(reuse.EvidenceError, 'repository'):
            self.verify()

    def fragmented_manifest(self):
        part0, old = self.manifest['native'][-2:]
        workflow = '.github/workflows/apple-missing-ipad-ui.yml'
        self.runs[100].update(path=workflow, conclusion='failure')
        for entry in (part0, old):
            entry.update(workflow=workflow, jobName=f"missing-ipad-ui ({entry['part']})")
            self.jobs[entry['job']]['name'] = entry['jobName']
        cases = self.cases[1::2]
        positive, excluded = cases[:1], cases[1:]
        self.jobs[old['job']].update(conclusion='failure', steps=[
            {'name': 'Build', 'conclusion': 'success'},
            {'name': 'Run only missing iPad UI coverage', 'conclusion': 'failure'}])
        old.update(jobConclusion='failure', selectedCases=positive, excludedFailures=excluded)
        log = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
        for index, case in enumerate(cases):
            suite, method = case.split('/')
            log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\n"
            if index == 1:
                log += f"Test Case '-[ArrifyUITests.{suite} {method}]' exceeded execution time allowance of 300 seconds\n"
            else:
                result = 'passed' if index == 0 else 'failed'
                log += f"Test Case '-[ArrifyUITests.{suite} {method}]' {result} (1.0 seconds).\n"
        self.logs[old['job']] = log + '** TEST EXECUTE FAILED **\n'
        self.rehash(old)
        focused = {**old, 'job': 20, 'run': 200, 'workflow': '.github/workflows/apple-focused-ipad-ui.yml',
                   'jobName': 'focused-ipad-ui', 'selectedCases': excluded}
        focused.pop('jobConclusion'); focused.pop('excludedFailures')
        self.runs[200] = {**self.runs[100], 'id': 200, 'path': focused['workflow'], 'conclusion': 'success'}
        self.jobs[20] = {'id': 20, 'run_id': 200, 'name': 'focused-ipad-ui', 'status': 'completed',
                         'conclusion': 'success', 'steps': [{'conclusion': 'success'}]}
        self.logs[20] = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
        for case in excluded:
            suite, method = case.split('/')
            self.logs[20] += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\nTest Case '-[ArrifyUITests.{suite} {method}]' passed (1.0 seconds).\n"
        self.logs[20] += '** TEST EXECUTE SUCCEEDED **\n' + self.summary(2)
        self.logs[20] += 'Focused original iPad UI coverage verified: 2/2 methods, zero skips/failures\n'
        self.rehash(focused)
        self.manifest.update(schema=2, initialPadUiRun=100, missingNativeRun=200)
        self.manifest['native'][-1] = {'device': 'iPad', 'kind': 'ui', 'part': 1, 'fragments': [old, focused]}
        self.case_patch = patch.object(reuse, 'FOCUSED_CASES', frozenset(excluded))
        self.case_patch.start(); self.addCleanup(self.case_patch.stop)
        return old, focused

    def test_complete_fragmented_coverage_preserves_actual_failed_job(self):
        old, focused = self.fragmented_manifest()
        result = self.verify()
        rows = {row['job']: row for row in result['jobs']}
        self.assertEqual(rows[old['job']]['conclusion'], 'failure')
        self.assertEqual(rows[old['job']]['selectedCases'], old['selectedCases'])
        self.assertEqual(rows[focused['job']]['conclusion'], 'success')
        self.assertEqual(rows[old['job']]['excludedFailures'], rows[focused['job']]['selectedCases'])

    def test_focused_failure_cannot_complete_retained_case_coverage(self):
        self.fragmented_manifest()
        self.jobs[20]['conclusion'] = 'failure'
        with self.assertRaisesRegex(reuse.EvidenceError, 'did not pass'): self.verify()

    def test_other_failed_job_stage_invalidates_partial_evidence(self):
        old, _ = self.fragmented_manifest()
        self.jobs[old['job']]['steps'].append({'name': 'Build', 'conclusion': 'failure'})
        with self.assertRaisesRegex(reuse.EvidenceError, 'another failed stage'): self.verify()

    def test_fragment_run_binding_and_complete_case_accounting_required(self):
        old, focused = self.fragmented_manifest()
        self.manifest['missingNativeRun'] = 201
        with self.assertRaisesRegex(reuse.EvidenceError, 'Focused run differs'): self.verify()
        self.manifest['missingNativeRun'] = 200
        focused['selectedCases'] = old['selectedCases']
        with self.assertRaises(reuse.EvidenceError): self.verify()

    def corrected_case_manifest(self):
        old_pad, original_focused = self.fragmented_manifest()
        corrected = original_focused['selectedCases'][-1]
        self.corrected_patch = patch.object(reuse, 'CORRECTED_CASE', corrected)
        self.corrected_patch.start(); self.addCleanup(self.corrected_patch.stop)
        original_focused.update(jobConclusion='failure', excludedFailures=[corrected],
                                selectedCases=[c for c in original_focused['selectedCases'] if c != corrected])
        self.runs[200]['conclusion'] = 'failure'
        self.jobs[20].update(conclusion='failure', steps=[{'name': 'Run only the two unmodified failing cases', 'conclusion': 'failure'}])
        suite, method = corrected.split('/')
        self.logs[20] = self.logs[20].replace(f"Test Case '-[ArrifyUITests.{suite} {method}]' passed", f"Test Case '-[ArrifyUITests.{suite} {method}]' failed")
        self.logs[20] = self.logs[20].replace('EXECUTE SUCCEEDED', 'EXECUTE FAILED').replace('0 failures', '1 failures')
        self.rehash(original_focused)
        phone = self.manifest['native'][3]
        phone.update(workflow='.github/workflows/apple-ui1-progress.yml', jobName='ui1',
                     selectedCases=[c for c in self.cases[1::2] if c != corrected])
        self.runs[phone['run']]['path'] = phone['workflow']; self.jobs[phone['job']]['name'] = 'ui1'
        fresh = []
        for device, job in [('iPhone', 30), ('iPad', 31)]:
            entry = {**phone, 'device': device, 'run': 300, 'job': job, 'workflow': '.github/workflows/apple-tagged-navigation-check.yml',
                     'jobName': f'tagged-navigation ({device})', 'selectedCases': [corrected]}
            self.jobs[job] = {'id': job, 'run_id': 300, 'name': entry['jobName'], 'status': 'completed', 'conclusion': 'success', 'steps': []}
            self.logs[job] = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
            self.logs[job] += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\nTest Case '-[ArrifyUITests.{suite} {method}]' passed (1.0 seconds).\n"
            self.logs[job] += '** TEST EXECUTE SUCCEEDED **\n' + self.summary(1) + 'Corrected navigation UI coverage verified: 1/1 method, zero skips/failures\n'
            self.rehash(entry);fresh.append(entry)
        self.runs[300] = {**self.runs[200], 'id': 300, 'conclusion': 'success', 'path': fresh[0]['workflow']}
        self.manifest['native'][3] = {'device': 'iPhone', 'kind': 'ui', 'part': 1, 'fragments': [phone, fresh[0]]}
        self.manifest['native'][-1]['fragments'].append(fresh[1])
        self.manifest.update(schema=3, originalFocusedRun=200, missingNativeRun=300)
        return old_pad, original_focused, fresh

    def test_corrected_method_requires_fresh_pass_on_each_device_and_retains_all_others(self):
        old, focused, fresh = self.corrected_case_manifest()
        result = self.verify()
        self.assertEqual(len(result['jobs']), 11)
        jobs = {row['job']: row for row in result['jobs']}
        self.assertEqual(jobs[old['job']]['conclusion'], 'failure')
        self.assertEqual(jobs[focused['job']]['conclusion'], 'failure')
        self.assertEqual(jobs[fresh[0]['job']]['methods'], 1)
        self.assertEqual(jobs[fresh[1]['job']]['methods'], 1)
        self.assertEqual(sum(row.get('skips', 0) for row in result['jobs']), 3)

    def test_retained_phone_subset_uses_actual_artifact_and_job_runtime_audit(self):
        self.corrected_case_manifest()
        entry = self.manifest['native'][3]['fragments'][0]
        original = self.logs[entry['job']]
        audit = next(line for line in original.splitlines() if 'UI coverage verified' in line)
        members = {'build.log': b'** TEST BUILD SUCCEEDED **\n',
                   'test.log': original.replace('** TEST BUILD SUCCEEDED **\n', '').replace(audit + '\n', '').encode()}
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as z:
            for name, data in members.items(): z.writestr(name, data)
        data = output.getvalue();self.downloads[1001] = data
        self.artifacts[1001] = {'expired': False, 'workflow_run': {'id': entry['run'], 'head_sha': DRIVER}, 'digest': 'sha256:' + reuse.digest(data)}
        entry['artifact'] = {'id': 1001, 'sha256': reuse.digest(data), 'members': {n: reuse.digest(v) for n, v in members.items()}}
        self.logs[entry['job']] = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n' + audit + '\n'
        self.rehash(entry)
        self.verify()

    def test_one_device_corrected_case_failure_blocks_release(self):
        self.corrected_case_manifest()
        self.jobs[31]['conclusion'] = 'failure'
        with self.assertRaisesRegex(reuse.EvidenceError, 'did not pass'): self.verify()

    def test_old_pass_cannot_substitute_for_fresh_corrected_case(self):
        _, _, fresh = self.corrected_case_manifest()
        fresh[0]['run'] = 4
        with self.assertRaisesRegex(reuse.EvidenceError, 'Corrected case run differs'): self.verify()

    def test_artifact_has_real_build_and_test_logs_bound_to_digest(self):
        entry = self.manifest['native'][3]
        test_log = self.logs[entry['job']].replace('** TEST BUILD SUCCEEDED **\n', '')
        members = {'build.log': b'** TEST BUILD SUCCEEDED **\n', 'test.log': test_log.encode()}
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as archive:
            for name, value in members.items():
                archive.writestr(name, value)
        data = output.getvalue()
        self.downloads[1000] = data
        self.artifacts[1000] = {'expired': False, 'workflow_run': {'id': entry['run'], 'head_sha': DRIVER}, 'digest': 'sha256:' + reuse.digest(data)}
        entry['artifact'] = {'id': 1000, 'sha256': reuse.digest(data), 'members': {n: reuse.digest(v) for n, v in members.items()}}
        self.logs[entry['job']] = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n'
        self.rehash(entry)
        self.verify()
        self.downloads[1000] += b'corrupt'
        with self.assertRaisesRegex(reuse.EvidenceError, 'Artifact bytes differ'):
            self.verify()


class PartialCaseGuards(unittest.TestCase):
    def setUp(self):
        self.cases = ['LaunchTests/testPassed', 'LaunchTests/testTimeout', 'SongIdentificationUITests/testFailed']
        self.log = '** TEST BUILD SUCCEEDED **\n'
        for case in self.cases:
            suite, method = case.split('/')
            self.log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\n"
        self.log += "Test Case '-[ArrifyUITests.LaunchTests testPassed]' passed (1.0 seconds).\n"
        self.log += "Test Case '-[ArrifyUITests.LaunchTests testTimeout]' exceeded execution time allowance of 300 seconds\n"
        self.log += "Tests.swift:186: error: -[ArrifyUITests.SongIdentificationUITests testFailed] : XCTAssertTrue failed\n"
        self.log += "Test Case '-[ArrifyUITests.SongIdentificationUITests testFailed]' failed (1.0 seconds).\n"
        self.log += '** TEST EXECUTE FAILED **\n'

    def check(self, log=None, selected=None, excluded=None):
        return reuse.passed_ui_fragment(self.log if log is None else log, self.cases,
            self.cases[:1] if selected is None else selected, self.cases[1:] if excluded is None else excluded)

    def test_preserves_failed_phase_and_only_positive_case_results(self):
        self.assertEqual(self.check(), [('BUILD', 'SUCCEEDED'), ('EXECUTE', 'FAILED')])

    def test_cannot_claim_failed_or_unresolved_cases_as_passed(self):
        for selected, excluded in ((self.cases[:2], self.cases[2:]), (self.cases[:1], self.cases[1:2]),
                                   (self.cases, []), ([], self.cases[1:])):
            with self.subTest(selected=selected), self.assertRaises(reuse.EvidenceError):
                self.check(selected=selected, excluded=excluded)

    def test_duplicate_missing_or_skipped_case_evidence_rejected(self):
        lines = self.log.splitlines(True)
        changes = [self.log + lines[1], self.log.replace(lines[1], ''),
                   self.log.replace('passed (1.0', 'skipped (1.0'), self.log + lines[4]]
        for log in changes:
            with self.subTest(log=log), self.assertRaises(reuse.EvidenceError): self.check(log)

    def test_unclassified_compiler_error_or_forged_success_rejected(self):
        for log in (self.log + 'main.swift:9: error: compiler failed\n',
                    self.log.replace('EXECUTE FAILED', 'EXECUTE SUCCEEDED'),
                    self.log + '** TEST EXECUTE SUCCEEDED **\n'):
            with self.subTest(log=log), self.assertRaises(reuse.EvidenceError): self.check(log)


class MethodIdentityGuards(unittest.TestCase):
    def setUp(self):
        self.repo = Repository()
        self.old = "    @MainActor func testIdentificationKeepsControlsReachableWithLargeText() {\n        originalTap()\n    }"
        self.new = self.old.replace('originalTap()', 'fullyVisibleTap()')
        self.repo.files[TESTED][reuse.CORRECTED_FILE] = ('prefix\n' + self.old + '\nhelper()').encode()
        self.repo.files[TARGET][reuse.CORRECTED_FILE] = ('prefix\n' + self.new + '\nhelper()').encode()
        self.patcher = patch.object(reuse, 'REVIEWED_CASE_BODIES', {reuse.digest(self.old.encode()), reuse.digest(self.new.encode())})
        self.patcher.start(); self.addCleanup(self.patcher.stop)

    def identity(self, source, selected):
        return reuse.selected_input_fingerprint(self.repo, source, 'ui', selected)

    def test_other_unchanged_cases_can_retain_proof_but_changed_method_cannot(self):
        other = ['LaunchTests/testOne']
        self.assertEqual(self.identity(TARGET, other), self.identity(TESTED, other))
        self.assertNotEqual(self.identity(TARGET, [reuse.CORRECTED_CASE]), self.identity(TESTED, [reuse.CORRECTED_CASE]))

    def test_changed_helper_or_other_test_remains_a_different_input(self):
        other = ['LaunchTests/testOne']
        self.repo.files[TARGET][reuse.CORRECTED_FILE] += b'\nchangedHelper()'
        self.assertNotEqual(self.identity(TARGET, other), self.identity(TESTED, other))

    def test_unreviewed_method_edit_is_rejected_even_for_other_cases(self):
        self.repo.files[TARGET][reuse.CORRECTED_FILE] = self.repo.files[TARGET][reuse.CORRECTED_FILE].replace(b'fullyVisibleTap()', b'removedAssertions()')
        with self.assertRaisesRegex(reuse.EvidenceError, 'Unreviewed changed UI method'):
            self.identity(TARGET, ['LaunchTests/testOne'])


if __name__ == '__main__':
    unittest.main()


class PartitionedReuseGuards(unittest.TestCase):
    """Release 89 retains whole all-app jobs and adds all eight current UI jobs."""
    summary = staticmethod(ReuseGuards.summary)
    get = ReuseGuards.get
    verify = ReuseGuards.verify
    rehash = ReuseGuards.rehash

    def setUp(self):
        ReuseGuards.setUp(self)
        apps = self.manifest['native'][:2]
        required = ['Record Apple toolchain', 'Test API contracts',
                    'Compile simulator tests before booting the runtime', 'Warm the selected simulator',
                    'Require sustained stable host load before XCTest', 'Qualify app and UI regressions',
                    'Verify packaged Siri shortcuts and voice assets', 'Preserve simulator build and test results']
        for e in apps:
            e['appExecution'] = 'all-app-with-recovery-ui'
            e['jobName'] = f"qualify ({e['device']}, targeted, all)"
            job = self.jobs[e['job']]
            job['name'] = e['jobName']
            names = list(required)
            if e['device'] == 'iPhone':
                names += ['Build for physical devices without signing', 'Verify archive capability preservation']
            job['steps'] = [{'name': name, 'conclusion': 'success'} for name in names]
            log = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n'
            log += "Test Suite 'ArrifyCoreTests.xctest' passed at NOW\n" + self.summary(1)
            log += '** TEST BUILD SUCCEEDED **\n'
            log += "Test Suite 'ArrifyUITests.xctest' passed at NOW\n" + self.summary(4)
            log += "Test Suite 'ArrifyAppTests.xctest' passed at NOW\n" + self.summary(2)
            log += '** TEST EXECUTE SUCCEEDED **\n'
            self.logs[e['job']] = log
            self.rehash(e)
        entries = list(apps)
        for index, (device, part) in enumerate((d, p) for d in ('iPhone', 'iPad') for p in range(4)):
            jid = 1000 + index
            chosen = self.cases[part::4]
            skipped = reuse.PHONE_SKIPS & set(chosen) if device == 'iPhone' else set()
            name = f'qualify ({device}, ui, {part})'
            self.jobs[jid] = {'id': jid, 'run_id': 100, 'name': name, 'status': 'completed', 'conclusion': 'success',
                              'steps': [{'name': 'Qualify app and UI regressions', 'conclusion': 'success'}]}
            log = '2026-12-21T01:00:00Z ' + TESTED + '\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
            for case in chosen:
                suite, method = case.split('/')
                state = 'skipped' if case in skipped else 'passed'
                log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\n"
                log += f"Test Case '-[ArrifyUITests.{suite} {method}]' {state} (1.000 seconds).\n"
            log += self.summary(len(chosen), len(skipped))
            log += '** TEST EXECUTE SUCCEEDED **\n'
            log += f'UI coverage verified: {len(chosen)}/{len(self.cases)} methods in shard {part + 1}/4\n'
            self.logs[jid] = log
            entries.append({'device': device, 'kind': 'ui', 'part': part, 'source': TESTED,
                            'run': 100, 'job': jid, 'jobName': name, 'workflowHead': DRIVER,
                            'workflow': '.github/workflows/ios-prototype.yml',
                            'workflowSha256': reuse.digest(b'native workflow'), 'jobLogSha256': reuse.digest(log.encode())})
        self.manifest.update(schema=4, build=89, native=entries)

    def test_retains_real_complete_app_jobs_and_requires_all_four_ui_partitions(self):
        receipt = self.verify()
        self.assertEqual(len(receipt['jobs']), 12)
        self.assertEqual(receipt['appMethodsPerDevice'], 2)
        self.assertEqual(receipt['uiMethodsPerDevice'], 6)
        self.assertEqual([j['coreMethods'] for j in receipt['jobs'][:2]], [1, 1])
        self.assertEqual([j['methods'] for j in receipt['jobs'][:2]], [2, 2])

    def test_missing_or_repeated_ui_partition_cannot_qualify(self):
        original = copy.deepcopy(self.manifest)
        for entries in (original['native'][:-1], original['native'][:-1] + [original['native'][-2]]):
            self.manifest['native'] = entries
            with self.assertRaisesRegex(reuse.EvidenceError, 'four-way native evidence roles'):
                self.verify()

    def test_four_targeted_ui_cases_never_replace_a_release_partition(self):
        e = self.manifest['native'][2]
        e.update(selectedCases=self.cases[:1])
        with self.assertRaisesRegex(reuse.EvidenceError, 'whole successful'):
            self.verify()

    def test_failed_fragment_cannot_be_relabelled_successful(self):
        self.manifest['native'][2]['jobConclusion'] = 'failure'
        with self.assertRaisesRegex(reuse.EvidenceError, 'whole successful'):
            self.verify()

    def test_later_small_suite_cannot_hide_missing_complete_app_suite(self):
        e = self.manifest['native'][0]
        self.logs[e['job']] = self.logs[e['job']].replace('ArrifyAppTests.xctest', 'Unrelated.xctest')
        self.rehash(e)
        with self.assertRaisesRegex(reuse.EvidenceError, 'named app suite'):
            self.verify()

    def test_ipad_requires_its_own_successful_core_suite(self):
        e = self.manifest['native'][1]
        self.logs[e['job']] = self.logs[e['job']].replace('ArrifyCoreTests.xctest', 'Unrelated.xctest')
        self.rehash(e)
        with self.assertRaisesRegex(reuse.EvidenceError, 'Core tests'):
            self.verify()

    def test_skipped_app_execution_or_phone_device_build_is_rejected(self):
        job = self.jobs[self.manifest['native'][0]['job']]
        for name in ('Qualify app and UI regressions', 'Build for physical devices without signing'):
            stage = next(s for s in job['steps'] if s['name'] == name)
            stage['conclusion'] = 'skipped'
            with self.assertRaisesRegex(reuse.EvidenceError, 'qualification stages'):
                self.verify()
            stage['conclusion'] = 'success'

    def test_workflow_label_without_reviewed_app_execution_is_rejected(self):
        self.manifest['native'][0].pop('appExecution')
        with self.assertRaisesRegex(reuse.EvidenceError, 'app execution'):
            self.verify()

    def test_any_product_or_test_change_rejects_retained_results(self):
        for path in ('ios/App/main.swift', 'ios/AppTests/Tests.swift', 'ios/Tests/CoreTests.swift', 'ios/UITests/Cases.swift'):
            old = self.repository.files[TARGET][path]
            self.repository.files[TARGET][path] += b'\n// changed input'
            with self.assertRaisesRegex(reuse.EvidenceError, 'inputs changed'):
                self.verify()
            self.repository.files[TARGET][path] = old

    def test_missing_case_or_unapproved_skip_is_rejected(self):
        e = self.manifest['native'][-1]
        self.logs[e['job']] = self.logs[e['job']].replace(' passed (1.000 seconds)', ' skipped (1.000 seconds)')
        self.rehash(e)
        with self.assertRaises(reuse.EvidenceError):
            self.verify()

    def test_job_logs_and_actual_checkout_remain_bound(self):
        e = self.manifest['native'][0]
        self.logs[e['job']] += '\nchanged'
        with self.assertRaisesRegex(reuse.EvidenceError, 'log digest'):
            self.verify()

    def test_other_baseline_changes_remain_disallowed(self):
        self.repository.files[TARGET]['web.js'] += b'changed'
        with self.assertRaisesRegex(reuse.EvidenceError, 'baseline inputs changed'):
            self.verify()

    def test_ci_only_edits_and_reviewed_notes_preserve_input_equivalence(self):
        self.repository.files[TARGET]['.github/workflows/ios-prototype.yml'] = b'ui scheduling only'
        self.repository.files[TARGET]['docs/playback-release-year.md'] = b'cache evidence documentation'
        self.repository.files[TARGET]['docs/releases/0.4.1-89.md'] = b'Release 89 notes'
        self.verify()

    def test_wrong_build_and_legacy_two_way_audits_are_rejected(self):
        self.manifest['build'] = 88
        with self.assertRaisesRegex(reuse.EvidenceError, 'partitioned release manifest'):
            self.verify()
        self.manifest['build'] = 89
        e = self.manifest['native'][2]
        self.logs[e['job']] = self.logs[e['job']].replace('shard 1/4', 'shard 1/2')
        self.rehash(e)
        with self.assertRaisesRegex(reuse.EvidenceError, 'runtime audit'):
            self.verify()


OLD_SIGN_IN_BODY = '    @MainActor func testSignInIsAccessibleAndDoesNotAutoplay() {\n        let app = XCUIApplication()\n        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"\n        app.launch()\n        XCTAssertTrue(app.textFields["serverAddress"].waitForExistence(timeout: 10))\n        XCTAssertTrue(app.textFields["username"].exists)\n        XCTAssertTrue(app.secureTextFields["password"].exists)\n        XCTAssertFalse(app.buttons["signIn"].isEnabled)\n        XCTAssertFalse(app.buttons["Pause"].exists)\n        let attachment = XCTAttachment(screenshot: app.screenshot())\n        attachment.name = "Arrify sign-in"; attachment.lifetime = .keepAlways\n        add(attachment)\n    }'
NEW_SIGN_IN_BODY = '    @MainActor func testSignInIsAccessibleAndDoesNotAutoplay() {\n        let app = XCUIApplication()\n        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"\n        app.launch()\n        XCTAssertTrue(app.textFields["serverAddress"].waitForExistence(timeout: 10))\n        XCTAssertTrue(app.textFields["username"].exists)\n        XCTAssertTrue(app.secureTextFields["password"].exists)\n        let signIn = app.buttons["signIn"]\n        // Form materializes rows as they enter view. Reveal the disabled control\n        // on smaller screens and with larger text before checking its state.\n        for _ in 0..<3 where !signIn.exists { app.collectionViews.firstMatch.swipeUp() }\n        XCTAssertTrue(signIn.waitForExistence(timeout: 5))\n        XCTAssertFalse(signIn.isEnabled)\n        XCTAssertFalse(app.buttons["Pause"].exists)\n        let attachment = XCTAttachment(screenshot: app.screenshot())\n        attachment.name = "Arrify sign-in"; attachment.lifetime = .keepAlways\n        add(attachment)\n    }'


class ReviewedSignInCaseGuards(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('case_proof', Path(__file__).resolve().parents[1] / 'tools/testflight_case_evidence.py')
        self.proof = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.proof)
        self.repository = Repository()
        for revision, body in ((TESTED, OLD_SIGN_IN_BODY), (TARGET, NEW_SIGN_IN_BODY)):
            self.repository.files[revision][self.proof.FILE] = ('class LaunchTests: XCTestCase {\n' + body + '\n}\n').encode()
        self.m = __import__('types').SimpleNamespace(**reuse.__dict__)

    def test_only_reviewed_method_can_differ_for_other_retained_cases(self):
        selected = ['LaunchTests/testOne']
        self.assertEqual(self.proof.ui_inputs(self.m, self.repository, TESTED, selected),
                         self.proof.ui_inputs(self.m, self.repository, TARGET, selected))
        self.repository.files[TARGET]['ios/UITests/Cases.swift'] += b'\n// changed shared helper'
        self.assertNotEqual(self.proof.ui_inputs(self.m, self.repository, TESTED, selected),
                            self.proof.ui_inputs(self.m, self.repository, TARGET, selected))

    def test_corrected_case_requires_actual_fresh_corrected_method(self):
        with self.assertRaisesRegex(reuse.EvidenceError, 'fresh corrected source'):
            self.proof.ui_inputs(self.m, self.repository, TESTED, [self.proof.CASE])
        self.proof.ui_inputs(self.m, self.repository, TARGET, [self.proof.CASE])

    def test_arbitrary_method_edit_is_not_an_unchanged_input(self):
        self.repository.files[TARGET][self.proof.FILE] = self.repository.files[TARGET][self.proof.FILE].replace(b'XCTAssertFalse(signIn.isEnabled)', b'XCTAssertTrue(true)')
        with self.assertRaisesRegex(reuse.EvidenceError, 'Unreviewed sign-in'):
            self.proof.ui_inputs(self.m, self.repository, TARGET, ['LaunchTests/testOne'])

    def test_changes_outside_reviewed_method_still_change_fingerprint(self):
        selected = ['LaunchTests/testOne']
        before = self.proof.ui_inputs(self.m, self.repository, TARGET, selected)
        self.repository.files[TARGET][self.proof.FILE] += b'\nlet changedFixture = 1'
        self.assertNotEqual(before, self.proof.ui_inputs(self.m, self.repository, TARGET, selected))

    def fragment(self):
        full = [self.proof.CASE, 'LaunchTests/testOne', 'LaunchTests/testTabletSearchKeepsHeaderAndPlayerVisible']
        kept, skips = set(full) - {self.proof.CASE}, {full[-1]}
        log = '** TEST BUILD SUCCEEDED **\n'
        for case in full:
            suite, method = case.split('/')
            state = 'failed' if case == self.proof.CASE else 'skipped' if case in skips else 'passed'
            log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\n"
            log += f"Test Case '-[ArrifyUITests.{suite} {method}]' {state} (1.000 seconds).\n"
        log += 'Executed 3 tests, with 1 test skipped and 1 failure (0 unexpected)\n** TEST EXECUTE FAILED **\n'
        return log, full, kept, skips

    def test_failed_job_preserves_actual_failure_and_legitimate_phone_skip(self):
        log, full, kept, skips = self.fragment()
        self.assertEqual(self.proof.failed_case_fragment(self.m, log, full, kept, skips), skips)

    def test_additional_failure_or_unapproved_skip_cannot_be_retained(self):
        log, full, kept, skips = self.fragment()
        for changed in (log.replace('testOne]\' passed', 'testOne]\' failed'),
                        log.replace('testOne]\' passed', 'testOne]\' skipped')):
            with self.assertRaises(reuse.EvidenceError):
                self.proof.failed_case_fragment(self.m, changed, full, kept, skips)

    def test_missing_start_or_terminal_case_cannot_contribute_coverage(self):
        log, full, kept, skips = self.fragment()
        for changed in (log.replace("Test Case '-[ArrifyUITests.LaunchTests testOne]' started.\n", ''),
                        log.replace("Test Case '-[ArrifyUITests.LaunchTests testOne]' passed (1.000 seconds).\n", '')):
            with self.assertRaises(reuse.EvidenceError):
                self.proof.failed_case_fragment(self.m, changed, full, kept, skips)

    def test_compiler_error_or_forged_successful_phase_is_rejected(self):
        log, full, kept, skips = self.fragment()
        for changed in (log + '\nApp.swift:12: error: compiler failure\n',
                        log.replace('TEST EXECUTE FAILED', 'TEST EXECUTE SUCCEEDED'),
                        log.replace('1 failure (0 unexpected)', '0 failures (0 unexpected)')):
            with self.assertRaises(reuse.EvidenceError):
                self.proof.failed_case_fragment(self.m, changed, full, kept, skips)

    def focused_fixture(self):
        source, jid, run_id = TARGET, 900, 901
        log = '2026-12-24T00:00:00Z ' + source + '\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
        suite, method = self.proof.CASE.split('/')
        log += f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\nTest Case '-[ArrifyUITests.{suite} {method}]' passed (1.000 seconds).\n"
        log += 'Executed 1 test, with 0 failures (0 unexpected)\n** TEST EXECUTE SUCCEEDED **\n'
        e = dict(device='iPhone', kind='ui', part='sign-in', source=source, run=run_id, job=jid,
                 jobName='qualify (iPhone, ui, all)', workflowHead=source, workflow='.github/workflows/ios-prototype.yml',
                 workflowSha256=reuse.digest(b'focused workflow'), jobLogSha256=reuse.digest(log.encode()))
        job = dict(id=jid, run_id=run_id, name=e['jobName'], status='completed', conclusion='success', steps=[{'name': name, 'conclusion':'success'} for name in ('Verify Siri metadata before simulator tests', 'Verify packaged Siri shortcuts and voice assets')])
        run = dict(head_sha=source, path=e['workflow'], status='completed', conclusion='success',
                   repository={'full_name':REPO}, head_repository={'full_name':REPO})
        def get(path):
            if path.startswith('git/commits/'):
                return {'tree':{'sha':self.repository.tree(path.rsplit('/',1)[1])}}
            if path.startswith('contents/'):
                return {'encoding':'base64','content':base64.b64encode(b'focused workflow').decode()}
            if path == 'actions/jobs/900':return job
            if path == 'actions/runs/901':return run
            raise AssertionError(path)
        return e, job, run, log, get

    def test_fresh_focused_job_requires_real_case_and_source_provenance(self):
        e, job, run, log, get = self.focused_fixture()
        item, cases = self.proof.inspect_ui(self.m, REPO, TARGET, e, self.repository, get, lambda _:log, [self.proof.CASE])
        self.assertEqual(cases, {self.proof.CASE});self.assertEqual(item['methods'],1)
        job['conclusion'] = 'failure'
        with self.assertRaises(reuse.EvidenceError):
            self.proof.inspect_ui(self.m, REPO, TARGET, e, self.repository, get, lambda _:log, [self.proof.CASE])

    def test_focused_job_cannot_change_device_or_omit_real_execution(self):
        e, job, run, log, get = self.focused_fixture()
        e['device']='iPad'
        with self.assertRaises(reuse.EvidenceError):
            self.proof.inspect_ui(self.m, REPO, TARGET, e, self.repository, get, lambda _:log, [self.proof.CASE])
        e['device']='iPhone';log=log.replace('TEST EXECUTE SUCCEEDED','TEST EXECUTE FAILED');e['jobLogSha256']=reuse.digest(log.encode())
        with self.assertRaises(reuse.EvidenceError):
            self.proof.inspect_ui(self.m, REPO, TARGET, e, self.repository, get, lambda _:log, [self.proof.CASE])

    def test_complete_corrected_coverage_requires_fresh_case_on_both_devices(self):
        cases=reuse.inventory(self.repository,TARGET,'ios/UITests',qualified=True);part=cases.index(self.proof.CASE)%4
        entries=[]
        for device in ('iPhone','iPad'):
            entries.append(dict(device=device,kind='app',workflow='.github/workflows/ios-prototype.yml',appExecution='all-app-with-recovery-ui',job=len(entries)+1))
            for index in range(4):
                row=dict(device=device,kind='ui',part=index,run=100,workflow='.github/workflows/ios-prototype.yml',job=len(entries)+1)
                if index==part:row['selectedCases']=sorted(set(cases[index::4])-{self.proof.CASE})
                entries.append(row)
            entries.append(dict(device=device,kind='ui',part='sign-in',run=200,workflow='.github/workflows/ios-prototype.yml',job=len(entries)+1))
        manifest=dict(schema=5,version='0.4.1',build=89,native=entries,missingNativeRun=100,focusedNativeRun=200,baseline={'run':500})
        def inspect(*args):
            e=args[3];kept=e.get('selectedCases',[self.proof.CASE] if e.get('part')=='sign-in' else cases[e['part']::4]);return {'job':e['job']},set(kept)
        def get(path):return {'tree':{'sha':self.repository.tree(path.rsplit('/',1)[1])}}
        with patch.object(reuse,'inspect_job',return_value=({'job':0},set())),patch.object(reuse,'verify_baseline',return_value=[]),patch.object(self.proof,'inspect_ui',inspect):
            receipt=self.proof.verify(reuse.__dict__,REPO,TARGET,manifest,get,lambda _:None,lambda _:None,self.repository)
            self.assertEqual(receipt['uiMethodsPerDevice'],len(cases))
            manifest['native']=entries[:-1]
            with self.assertRaisesRegex(reuse.EvidenceError,'evidence roles'):
                self.proof.verify(reuse.__dict__,REPO,TARGET,manifest,get,lambda _:None,lambda _:None,self.repository)


class SimulatorMetadataFailureEvidenceGuards(unittest.TestCase):
    setUp = ReviewedSignInCaseGuards.setUp
    focused_fixture = ReviewedSignInCaseGuards.focused_fixture
    def metadata_fixture(self):
        e,job,run,_,base_get=self.focused_fixture()
        old='0d5349cb7f40d64d65d91a68fc7e0e83a5a979e9'
        self.repository.files[old]=copy.deepcopy(self.repository.files[TESTED])
        cases=reuse.inventory(self.repository,TARGET,'ios/UITests',qualified=True);part=3;full=cases[part::4]
        skips=reuse.PHONE_SKIPS&set(full)
        log='2026-12-24T00:00:00Z '+old+'\nXcode_27.1.app\n** TEST BUILD SUCCEEDED **\n'
        for case in full:
            suite,method=case.split('/');state='skipped' if case in skips else 'passed'
            log+=f"Test Case '-[ArrifyUITests.{suite} {method}]' started.\nTest Case '-[ArrifyUITests.{suite} {method}]' {state} (1.000 seconds).\n"
        log+=ReuseGuards.summary(len(full),len(skips))+'** TEST EXECUTE SUCCEEDED **\n'
        log+=f'UI coverage verified: {len(full)}/{len(cases)} methods in shard {part+1}/4\n'
        log+='warning: Metadata extraction skipped, no AppIntents.framework dependency found\n'
        log+="FileNotFoundError: [Errno 2] No such file: 'build/simulator/Arrify.app/Metadata.appintents/extract.actionsdata'\n"
        e.update(source=old,workflowHead=old,part=part,jobName='qualify (iPhone, ui, 3)',jobConclusion='failure',nonTestFailure='missing-simulator-siri-metadata',selectedCases=full,jobLogSha256=reuse.digest(log.encode()))
        job.update(name=e['jobName'],conclusion='failure',steps=[{'name':'Qualify app and UI regressions','conclusion':'success'},{'name':'Verify packaged Siri shortcuts and voice assets','conclusion':'failure'}]);run['head_sha']=old
        def get(path):
            if path.startswith('git/commits/'):return {'tree':{'sha':self.repository.tree(path.rsplit('/',1)[1])}}
            return base_get(path)
        return e,job,run,log,get,cases

    def test_only_completed_ui_cases_can_survive_the_known_metadata_check_failure(self):
        e,job,run,log,get,cases=self.metadata_fixture()
        item,methods=self.proof.inspect_ui(self.m,REPO,TARGET,e,self.repository,get,lambda _:log,cases)
        self.assertEqual(item['conclusion'],'failure')
        self.assertEqual(item['failedChecks'],['simulator-siri-metadata-extraction'])
        self.assertEqual(methods,set(e['selectedCases']))
        self.assertNotIn('excludedFailures',item)

    def test_another_failed_step_or_missing_extraction_signature_is_rejected(self):
        e,job,run,log,get,cases=self.metadata_fixture()
        job['steps'].append({'name':'Other guard','conclusion':'failure'})
        with self.assertRaises(reuse.EvidenceError):self.proof.inspect_ui(self.m,REPO,TARGET,e,self.repository,get,lambda _:log,cases)
        job['steps'].pop();log=log.replace('FileNotFoundError','ValueError');e['jobLogSha256']=reuse.digest(log.encode())
        with self.assertRaises(reuse.EvidenceError):self.proof.inspect_ui(self.m,REPO,TARGET,e,self.repository,get,lambda _:log,cases)


class IndependentMissingPhoneEvidenceGuards(unittest.TestCase):
    def setUp(self):
        spec=importlib.util.spec_from_file_location('case_proof',Path(__file__).resolve().parents[1]/'tools/testflight_case_evidence.py')
        self.proof=importlib.util.module_from_spec(spec);spec.loader.exec_module(self.proof)
        self.m=__import__('types').SimpleNamespace(**reuse.__dict__)
        self.manifest=dict(missingNativeRun=100,focusedNativeRun=200,replacementPhoneRun=300)
        self.job=dict(run_id=100,name='qualify (iPhone, ui, 0)',status='completed',conclusion='cancelled',runner_name='',steps=[])
        self.notes=[{'message':'The job was not acquired by Runner of type hosted even after multiple attempts'}]
    def get(self,path):return self.notes if path.startswith('check-runs/') else self.job
    def test_independent_phone_job_is_bound_to_the_original_unexecuted_role(self):
        self.assertEqual(self.proof.replacement_phone_admission(self.m,self.manifest,self.get),300)
        for change in (dict(runner_name='Mac'),dict(steps=[{'name':'Test'}]),dict(conclusion='failure'),dict(name='qualify (iPad, ui, 0)'),dict(run_id=999)):
            old=dict(self.job);self.job.update(change)
            with self.assertRaises(reuse.EvidenceError):self.proof.replacement_phone_admission(self.m,self.manifest,self.get)
            self.job=old
    def test_unknown_cancellation_or_relabelled_run_cannot_replace_tests(self):
        self.notes=[{'message':'User cancelled'}]
        with self.assertRaises(reuse.EvidenceError):self.proof.replacement_phone_admission(self.m,self.manifest,self.get)
        self.manifest['replacementPhoneRun']=200
        with self.assertRaises(reuse.EvidenceError):self.proof.replacement_phone_admission(self.m,self.manifest,self.get)


class IndependentCorrectedPhoneEvidenceGuards(unittest.TestCase):
    def setUp(self):
        spec=importlib.util.spec_from_file_location('case_proof',Path(__file__).resolve().parents[1]/'tools/testflight_case_evidence.py')
        self.proof=importlib.util.module_from_spec(spec);spec.loader.exec_module(self.proof)
        self.m=__import__('types').SimpleNamespace(**reuse.__dict__)
        self.manifest=dict(missingNativeRun=100,focusedNativeRun=200,replacementPhoneRun=300,replacementFocusedPhoneRun=400)
        self.job=dict(run_id=200,name='qualify (iPhone, ui, all)',status='completed',conclusion='failure',steps=[{'name':'Require sustained stable host load before XCTest','conclusion':'failure'},{'name':'Qualify app and UI regressions','conclusion':'skipped'}])
        self.log='Simulator host load did not settle before the bounded XCTest admission deadline'
    def verify(self):return self.proof.replacement_focused_phone_admission(self.m,self.manifest,lambda _:self.job,lambda _:self.log)
    def test_fresh_case_requires_the_original_unexecuted_host_failure(self):
        self.assertEqual(self.verify(),400)
        for change in (dict(run_id=999),dict(name='qualify (iPad, ui, all)'),dict(status='in_progress'),dict(conclusion='success')):
            old=dict(self.job);self.job.update(change)
            with self.assertRaises(reuse.EvidenceError):self.verify()
            self.job=old
    def test_executed_unknown_or_another_failed_stage_cannot_be_replaced(self):
        original=self.log
        for log in ('Unknown failure',original+'\n** TEST EXECUTE FAILED **',original+"\nTest Case '-[ArrifyUITests.X testOne]' started."):
            self.log=log
            with self.assertRaises(reuse.EvidenceError):self.verify()
        self.log=original;self.job['steps'].append({'name':'Other check','conclusion':'failure'})
        with self.assertRaises(reuse.EvidenceError):self.verify()
    def test_replacement_cannot_relabel_an_existing_evidence_run(self):
        for value in (100,200,300,'400',0):
            self.manifest['replacementFocusedPhoneRun']=value
            with self.assertRaises(reuse.EvidenceError):self.verify()
