import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from tools.testflight_qualification import QualificationError, github_api, verify
from tools.ui_test_results import IPHONE_SKIPS


class TestFlightQualificationTests(unittest.TestCase):
    def setUp(self):
        self.repo = 'fixture/arrify'
        self.source, self.checkout, self.tree = 'a' * 40, 'b' * 40, 'c' * 40
        self.trees = {self.source: self.tree, self.checkout: self.tree}
        self.data, self.logs = {}, {}
        for run, path in [(1, 'ios-prototype.yml'), (2, 'release-baseline.yml')]:
            self.data[f'actions/runs/{run}'] = {
                'status': 'completed', 'conclusion': 'success', 'path': '.github/workflows/' + path,
                'repository': {'full_name': self.repo}, 'head_repository': {'full_name': self.repo},
            }
        names = [f'qualify ({device}, {suite}, {shard})' for device in ('iPhone', 'iPad')
                 for suite, shard in [('app', '0'), ('ui', '0'), ('ui', '1')]] + ['apple-build']
        self.jobs = [{'id': i, 'name': name, 'status': 'completed', 'conclusion': 'success'}
                     for i, name in enumerate(names + ['server', 'web'], 1)]
        self.data['actions/runs/1/jobs?per_page=100'] = {'jobs': self.jobs[:7]}
        self.data['actions/runs/2/jobs?per_page=100'] = {'jobs': self.jobs[7:]}
        for job in self.jobs:
            name = job['name']
            log = '2026-11-29T00:00:00Z ' + self.checkout + '\n'
            if ', app,' in name:
                log += "Test Suite 'ArrifyCoreTests.xctest' passed at 2026-11-29 00:00:00.000.\n"
                log += '\t Executed 91 tests, with 0 failures (0 unexpected)\n'
                log += "Test Suite 'ArrifyAppTests.xctest' passed at 2026-11-29 00:00:01.000.\n"
                log += 'Executed 190 tests, with 0 failures (0 unexpected)\n** TEST SUCCEEDED **\n'
            elif ', ui,' in name:
                shard = 0 if ', 0)' in name else 1
                count = 23 if shard == 0 else 22
                skips = (1 if shard == 0 else 2) if 'iPhone' in name else 0
                skipped = f'{skips} tests skipped and ' if skips else ''
                log += f'Executed {count} tests, with {skipped}0 failures (0 unexpected)\n** TEST SUCCEEDED **\nUI coverage verified: {count}/45 methods in shard {shard+1}/2\n'
            elif name == 'server':
                log += 'Ran 802 tests\nMP3/AAC/FLAC encode, probe, decode passed\n503/401/200/404/429 and rotation/revocation passed\n'
            elif name == 'web':
                log += '# tests 193\n# fail 0\nRan 5 tests\n'
            self.logs[job['id']] = log

    def get(self, path):
        if path.startswith('git/commits/'):
            return {'tree': {'sha': self.trees[path.split('/')[-1]]}}
        return copy.deepcopy(self.data[path])

    def check(self):
        return verify(self.repo, self.source, 1, 2, self.get, self.logs.__getitem__)

    def test_identical_tree_allows_a_qualified_squash_merge(self):
        receipt = self.check()
        self.assertEqual(receipt['source'], self.source)
        self.assertEqual(receipt['tree'], self.tree)
        self.assertEqual(len(receipt['jobs']), 8)

    def test_rejects_different_tested_source(self):
        self.trees[self.checkout] = 'd' * 40
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_missing_checkout_proof(self):
        self.logs[1] = self.logs[1].split('\n', 1)[1]
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_incomplete_or_failed_workflow(self):
        for field, value in [('status', 'in_progress'), ('conclusion', 'failure')]:
            with self.subTest(field=field):
                original = self.data['actions/runs/1'][field]
                self.data['actions/runs/1'][field] = value
                with self.assertRaises(QualificationError): self.check()
                self.data['actions/runs/1'][field] = original

    def test_rejects_partial_or_duplicate_job_sets(self):
        original = self.data['actions/runs/1/jobs?per_page=100']['jobs']
        for jobs in [original[:1], original[:-1] + [original[0]]]:
            self.data['actions/runs/1/jobs?per_page=100']['jobs'] = jobs
            with self.assertRaises(QualificationError): self.check()

    def test_rejects_wrong_workflow_and_fork(self):
        self.data['actions/runs/1']['path'] = '.github/workflows/other.yml'
        with self.assertRaises(QualificationError): self.check()
        self.data['actions/runs/1']['path'] = '.github/workflows/ios-prototype.yml'
        self.data['actions/runs/1']['head_repository']['full_name'] = 'other/repo'
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_failed_job_even_if_run_says_success(self):
        self.jobs[0]['conclusion'] = 'failure'
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_failed_or_reduced_app_results(self):
        original = self.logs[1]
        for text in [original.replace('190 tests', '189 tests'), original.replace('91 tests', '90 tests'), original.replace('0 failures', '1 failures')]:
            self.logs[1] = text
            with self.assertRaises(QualificationError): self.check()

    def test_allows_growing_core_suite_with_actual_timestamped_summary_format(self):
        for job in (1, 4):
            self.logs[job] = self.logs[job].replace(
                "Test Suite 'ArrifyCoreTests.xctest' passed at 2026-11-29 00:00:00.000.\n\t Executed 91 tests, with 0 failures (0 unexpected)",
                "2026-12-03T01:33:01.2647990Z Test Suite 'ArrifyCoreTests.xctest' passed at 2026-12-03 01:33:00.723.\n"
                "2026-12-03T01:33:01.2649180Z \t Executed 93 tests, with 0 failures (0 unexpected) in 6.562 (6.595) seconds"
            ).replace('190 tests', '211 tests')
        receipt = self.check()
        apps = [job for job in receipt['jobs'] if ', app,' in job['name']]
        self.assertEqual([(job['coreMethods'], job['methods']) for job in apps], [(93, 211), (93, 211)])
        self.assertEqual(receipt['source'], self.source)
        self.assertEqual(receipt['tree'], self.tree)
        self.assertEqual({job['checkout'] for job in receipt['jobs']}, {self.checkout})

    def test_core_summary_accepts_zero_skips_and_crlf(self):
        self.logs[1] = self.logs[1].replace('91 tests, with 0 failures', '93 tests, with 0 tests skipped and 0 failures').replace('\n', '\r\n')
        self.assertEqual(self.check()['jobs'][0]['coreMethods'], 93)

    def test_rejects_missing_or_unrelated_core_summary(self):
        original = self.logs[1]
        for text in [original.replace("Test Suite 'ArrifyCoreTests.xctest' passed at 2026-11-29 00:00:00.000.\n", ''),
                     original.replace('ArrifyCoreTests.xctest', 'UnrelatedTests.xctest'),
                     original.replace('\t Executed 91 tests, with 0 failures (0 unexpected)\n', ''),
                     original.replace('\t Executed', 'unrelated output\n\t Executed')]:
            with self.subTest(log=text):
                self.logs[1] = text
                with self.assertRaises(QualificationError): self.check()

    def test_rejects_core_failure_skip_unexpected_and_insufficient_count(self):
        original = self.logs[1]
        for before, after in [('91 tests', '90 tests'),
                              ('91 tests, with 0 failures', '93 tests, with 1 test skipped and 0 failures'),
                              ('91 tests, with 0 failures', '93 tests, with 1 failures'),
                              ('91 tests, with 0 failures (0 unexpected)', '93 tests, with 0 failures (1 unexpected)'),
                              (".xctest' passed", ".xctest' failed")]:
            with self.subTest(change=after):
                self.logs[1] = original.replace(before, after)
                with self.assertRaises(QualificationError): self.check()

    def test_rejects_failed_core_attempt_followed_by_passing_attempt(self):
        failed = "Test Suite 'ArrifyCoreTests.xctest' failed at 2026-11-29 00:00:00.000.\n\t Executed 93 tests, with 1 failures (0 unexpected)\n"
        self.logs[1] = failed + self.logs[1]
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_failed_core_completion_without_summary_before_passing_attempt(self):
        self.logs[1] = "Test Suite 'ArrifyCoreTests.xctest' failed at 2026-11-29 00:00:00.000.\nmissing summary\n" + self.logs[1]
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_missing_ui_audit(self):
        self.logs[2] = self.logs[2].split('UI coverage verified:')[0]
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_inconsistent_ui_partition_totals(self):
        self.logs[3] = self.logs[3].replace('22/45', '22/46')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_unexpected_ui_skips(self):
        self.logs[2] = self.logs[2].replace('1 tests skipped', '2 tests skipped')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_incomplete_runtime_baseline(self):
        self.logs[8] = self.logs[8].replace('MP3/AAC/FLAC encode, probe, decode passed', '')
        with self.assertRaises(QualificationError): self.check()

    def test_allows_additional_baseline_tests(self):
        self.logs[8] = self.logs[8].replace('802 tests', '814 tests')
        self.logs[9] = self.logs[9].replace('193', '194').replace('5 tests', '6 tests')
        self.assertEqual(self.check()['source'], self.source)

    def test_captures_logs_with_older_cli_without_new_flags(self):
        with patch('tools.testflight_qualification.subprocess.check_output', return_value='raw log') as command:
            self.assertEqual(github_api(self.repo, 'actions/jobs/1/logs'), 'raw log')
        self.assertEqual(command.call_count, 1)
        self.assertNotIn('--allow-escape-sequences', command.call_args.args[0])

    def test_handles_recorded_new_cli_ansi_rejection(self):
        rejection = subprocess.CalledProcessError(1, ['gh'], stderr='the response contains terminal escape sequences; pass --allow-escape-sequences to output it anyway')
        with patch('tools.testflight_qualification.subprocess.check_output', side_effect=[rejection, 'raw log']) as command:
            self.assertEqual(github_api(self.repo, 'actions/jobs/1/logs'), 'raw log')
        self.assertEqual(command.call_count, 2)
        self.assertEqual(command.call_args.args[0][-1], '--allow-escape-sequences')

    def test_does_not_retry_auth_or_network_errors(self):
        rejection = subprocess.CalledProcessError(1, ['gh'], stderr='HTTP 403')
        with patch('tools.testflight_qualification.subprocess.check_output', side_effect=rejection) as command:
            with self.assertRaises(subprocess.CalledProcessError): github_api(self.repo, 'actions/jobs/1/logs')
        self.assertEqual(command.call_count, 1)

    def test_does_not_enable_raw_terminal_output_for_other_endpoints(self):
        rejection = subprocess.CalledProcessError(1, ['gh'], stderr='--allow-escape-sequences')
        with patch('tools.testflight_qualification.subprocess.check_output', side_effect=rejection) as command:
            with self.assertRaises(subprocess.CalledProcessError): github_api(self.repo, 'actions/runs/1')
        self.assertEqual(command.call_count, 1)

    def four_shards(self):
        self.inventory = sorted([f'Cases/testCase{i:02d}' for i in range(45)] + list(IPHONE_SKIPS))
        native = [self.jobs[index] for index in (0, 3, 6)]  # Original app jobs and aggregate gate.
        self.ui_jobs = {}
        for device in ('iPhone', 'iPad'):
            for shard in range(4):
                job = dict(id=100 + len(self.ui_jobs), name=f'qualify ({device}, ui, {shard})',
                           status='completed', conclusion='success')
                self.ui_jobs[(device, shard)] = job
                native.append(job)
                self.write_four_shard_log(device, shard, self.inventory[shard::4])
        self.data['actions/runs/1/jobs?per_page=100'] = {'jobs': native}

    def write_four_shard_log(self, device, shard, selected, inventory=None):
        selected = sorted(selected)
        inventory = self.inventory if inventory is None else sorted(inventory)
        skipped = sorted(IPHONE_SKIPS.intersection(selected)) if device == 'iPhone' else []
        log = '2026-11-29T00:00:00Z ' + self.checkout + '\n'
        for name in selected:
            status = 'skipped' if name in skipped else 'passed'
            log += f"Test Case '-[ArrifyUITests.{name.replace('/', ' ')}]' {status} (1.0 seconds).\n"
        log += f'Executed {len(selected)} tests, with {len(skipped)} tests skipped and 0 failures (0 unexpected)\n** TEST SUCCEEDED **\n'
        value = dict(version=1,device=device,shard=shard,count=4,inventory=inventory,selected=selected,skipped=skipped)
        log += 'UI shard receipt: ' + json.dumps(value, sort_keys=True) + '\n'
        log += f'UI coverage verified: {len(selected)}/{len(inventory)} methods in shard {shard+1}/4\n'
        self.logs[self.ui_jobs[(device, shard)]['id']] = log

    def test_four_shards_qualify_complete_runtime_corpus_on_both_devices(self):
        self.four_shards()
        result = self.check()
        self.assertEqual(len(result['jobs']), 12)
        self.assertEqual(len([j for j in result['jobs'] if ', ui,' in j['name']]), 8)

    def test_worker_absolute_file_import_from_unrelated_directory_in_isolated_python(self):
        # The worker uses spec_from_file_location, not a tools package import,
        # and its private cwd does not contain this checkout or sibling modules.
        verifier = Path(__file__).resolve().parents[1] / 'tools/testflight_qualification.py'
        program = '''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location('qualification', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
fixture = json.load(sys.stdin)
def get(path):
    if path.startswith('git/commits/'):
        return {'tree': {'sha': fixture['trees'][path.split('/')[-1]]}}
    return fixture['data'][path]
result = module.verify(fixture['repo'], fixture['source'], 1, 2, get,
                       lambda job: fixture['logs'][str(job)])
print(len(result['jobs']))
'''
        for count in (2, 4):
            if count == 4:
                self.four_shards()
            payload = dict(repo=self.repo, source=self.source, data=self.data,
                           logs=self.logs, trees=self.trees)
            with self.subTest(shards=count), tempfile.TemporaryDirectory() as unrelated:
                result = subprocess.run([sys.executable, '-I', '-B', '-c', program, str(verifier)],
                    cwd=unrelated, input=json.dumps(payload), text=True, capture_output=True, check=True)
                self.assertEqual(result.stdout.strip(), '8' if count == 2 else '12')

    def test_four_shard_partial_layout_cannot_fall_back_to_legacy(self):
        self.four_shards()
        original = self.data['actions/runs/1/jobs?per_page=100']['jobs']
        for jobs in (original[:-1], original[:-1] + [original[0]],
                     [j for j in original if not any(j['name'].endswith(f'ui, {i})') for i in (2, 3))]):
            self.data['actions/runs/1/jobs?per_page=100']['jobs'] = jobs
            with self.assertRaises(QualificationError): self.check()

    def test_four_shard_receipt_is_mandatory_and_identity_is_exact(self):
        self.four_shards()
        job = self.ui_jobs[('iPad', 0)]['id']
        original = self.logs[job]
        receipt_line = next(line for line in original.splitlines() if line.startswith('UI shard receipt: '))
        for bad in ('', receipt_line + '\n' + receipt_line,
                    receipt_line.replace('"count": 4', '"count": 2'),
                    receipt_line.replace('"shard": 0', '"shard": 1'),
                    receipt_line.replace('"device": "iPad"', '"device": "iPhone"'),
                    receipt_line.replace('"version": 1', '"version": true')):
            with self.subTest(receipt=bad):
                self.logs[job] = original.replace(receipt_line, bad)
                with self.assertRaises(QualificationError): self.check()

    def test_four_shard_rejects_duplicate_and_omitted_runtime_identities_even_with_correct_counts(self):
        self.four_shards()
        second = self.inventory[1::4]
        second[0] = self.inventory[0]
        self.write_four_shard_log('iPad', 1, second)
        with self.assertRaisesRegex(QualificationError, 'omit or duplicate'): self.check()

    def test_four_shard_rejects_inconsistent_corpus_between_devices(self):
        self.four_shards()
        other = [name.replace('Cases/testCase00', 'Cases/testChanged') for name in self.inventory]
        for shard in range(4):
            self.write_four_shard_log('iPad', shard, other[shard::4], inventory=other)
        with self.assertRaisesRegex(QualificationError, 'disagree'): self.check()

    def test_four_shard_rejects_started_only_and_failed_then_passed_evidence(self):
        self.four_shards()
        job = self.ui_jobs[('iPad', 0)]['id']
        original = self.logs[job]
        method = self.inventory[0].replace('/', ' ')
        for log in (original.replace("' passed", "' started"),
                    original + f"Test Case '-[ArrifyUITests.{method}]' failed (1.0 seconds).\n"):
            self.logs[job] = log
            with self.assertRaises(QualificationError): self.check()

    def test_four_shard_rejects_wrong_skip_name_even_when_summary_count_matches(self):
        self.four_shards()
        shard = next(i for i in range(4) if set(self.inventory[i::4]) & IPHONE_SKIPS)
        job = self.ui_jobs[('iPhone', shard)]['id']
        original = self.logs[job]
        skipped = next(name for name in self.inventory[shard::4] if name in IPHONE_SKIPS)
        passed = next(name for name in self.inventory[shard::4] if name not in IPHONE_SKIPS)
        self.logs[job] = original.replace(f"{skipped.replace('/', ' ')}]' skipped", f"{skipped.replace('/', ' ')}]' passed").replace(
            f"{passed.replace('/', ' ')}]' passed", f"{passed.replace('/', ' ')}]' skipped")
        with self.assertRaises(QualificationError): self.check()

    def test_four_shard_still_rejects_failed_job_wrong_tree_and_missing_baseline(self):
        self.four_shards()
        self.ui_jobs[('iPhone', 3)]['conclusion'] = 'failure'
        with self.assertRaises(QualificationError): self.check()
        self.ui_jobs[('iPhone', 3)]['conclusion'] = 'success'
        self.trees[self.checkout] = 'd' * 40
        with self.assertRaises(QualificationError): self.check()
        self.trees[self.checkout] = self.tree
        self.data['actions/runs/2/jobs?per_page=100']['jobs'] = self.jobs[7:8]
        with self.assertRaises(QualificationError): self.check()


if __name__ == '__main__':
    unittest.main()
