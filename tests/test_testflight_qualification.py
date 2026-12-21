import copy
import subprocess
import unittest
from unittest.mock import patch

from tools.testflight_qualification import QualificationError, github_api, verify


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
                 for suite, shard in [('app', '0')] + [('ui', str(i)) for i in range(4)]] + ['apple-build']
        self.jobs = [{'id': i, 'name': name, 'status': 'completed', 'conclusion': 'success'}
                     for i, name in enumerate(names + ['server', 'web'], 1)]
        self.data['actions/runs/1/jobs?per_page=100'] = {'jobs': self.jobs[:11]}
        self.data['actions/runs/2/jobs?per_page=100'] = {'jobs': self.jobs[11:]}
        for job in self.jobs:
            name = job['name']
            log = '2026-11-29T00:00:00Z ' + self.checkout + '\n'
            if ', app,' in name:
                log += "Test Suite 'ArrifyCoreTests.xctest' passed at 2026-11-29 00:00:00.000.\n"
                log += '\t Executed 91 tests, with 0 failures (0 unexpected)\n'
                log += "Test Suite 'ArrifyAppTests.xctest' passed at 2026-11-29 00:00:01.000.\n"
                log += 'Executed 190 tests, with 0 failures (0 unexpected)\n** TEST BUILD SUCCEEDED **\n** TEST EXECUTE SUCCEEDED **\n'
            elif ', ui,' in name:
                shard = int(name.rsplit(', ', 1)[1][:-1])
                count = 12 if shard == 0 else 11
                methods = (['testTabletNewSearchLeavesPreviousDetail',
                            'testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation'] if shard == 0
                           else ['testTabletSearchKeepsHeaderAndPlayerVisible'] if shard == 1 else []) if 'iPhone' in name else []
                for method in methods:
                    log += f"2026-12-08T02:14:25.9700000Z Test Case '-[ArrifyUITests.LaunchTests {method}]' started.\n"
                    log += f"2026-12-08T02:14:25.9712330Z Test Case '-[ArrifyUITests.LaunchTests {method}]' skipped (0.001 seconds).\n"
                skips = len(methods)
                skipped = f'{skips} tests skipped and ' if skips else ''
                log += f'Executed {count} tests, with {skipped}0 failures (0 unexpected)\n** TEST BUILD SUCCEEDED **\n** TEST EXECUTE SUCCEEDED **\nUI coverage verified: {count}/45 methods in shard {shard+1}/4\n'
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
        self.assertEqual(len(receipt['jobs']), 12)

    def test_requires_both_prebuilt_test_phases(self):
        original = self.logs[1]
        for phase in ('BUILD', 'EXECUTE'):
            with self.subTest(phase=phase):
                self.logs[1] = original.replace(f'** TEST {phase} SUCCEEDED **', '')
                with self.assertRaises(QualificationError): self.check()

    def test_rejects_legacy_combined_test_banner_alone(self):
        self.logs[1] = self.logs[1].replace('** TEST BUILD SUCCEEDED **', '** TEST SUCCEEDED **').replace('** TEST EXECUTE SUCCEEDED **', '')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_failed_prebuilt_phase_even_with_success_markers(self):
        original = self.logs[1]
        for phase in ('BUILD', 'EXECUTE'):
            with self.subTest(phase=phase):
                self.logs[1] = original + f'** TEST {phase} FAILED **\n'
                with self.assertRaises(QualificationError): self.check()

    def test_accepts_timestamped_crlf_phase_results(self):
        for job in range(1, 11):
            self.logs[job] = self.logs[job].replace('** TEST', '2026-12-21T05:00:00.000Z ** TEST').replace('\n', '\r\n')
        self.assertEqual(self.check()['source'], self.source)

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

    def test_rejects_legacy_two_way_matrix(self):
        legacy = [job for job in self.jobs[:11]
                  if not any(', ui, ' + str(i) + ')' in job['name'] for i in (2, 3))]
        # Otherwise-complete legacy coverage must not satisfy the new matrix.
        for job in legacy:
            if ', ui,' in job['name']:
                before, after = (12, 23) if ', 0)' in job['name'] else (11, 22)
                self.logs[job['id']] = self.logs[job['id']].replace(
                    f'Executed {before} tests', f'Executed {after} tests').replace(
                    f'{before}/45', f'{after}/45').replace('/4\n', '/2\n')
        self.data['actions/runs/1/jobs?per_page=100']['jobs'] = legacy
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_wrong_shard_cardinality_in_audit(self):
        self.logs[4] = self.logs[4].replace('shard 3/4', 'shard 3/2')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_a_missing_fourth_partition(self):
        self.data['actions/runs/1/jobs?per_page=100']['jobs'] = [
            job for job in self.jobs[:11] if job['name'] != 'qualify (iPhone, ui, 3)']
        with self.assertRaises(QualificationError): self.check()

    def test_fourth_partition_counts_toward_complete_coverage(self):
        self.logs[5] = self.logs[5].replace('Executed 11 tests', 'Executed 10 tests').replace('11/45', '10/45')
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
        for job in (1, 6):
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
        self.logs[3] = self.logs[3].replace('11/45', '11/46')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_unexpected_ui_skips(self):
        self.logs[2] = self.logs[2].replace('2 tests skipped', '3 tests skipped')
        with self.assertRaises(QualificationError): self.check()

    def test_allowed_ui_skips_can_move_between_shards(self):
        moved = ''.join(line for line in self.logs[2].splitlines(keepends=True)
                        if 'testTabletNewSearchLeavesPreviousDetail' in line)
        self.logs[2] = self.logs[2].replace(moved, '').replace('2 tests skipped', '1 tests skipped')
        self.logs[3] = moved + self.logs[3].replace('1 tests skipped', '2 tests skipped')
        jobs = [job for job in self.check()['jobs'] if 'iPhone, ui,' in job['name']]
        self.assertEqual([job['skips'] for job in jobs], [1, 2, 0, 0])
        self.assertEqual(sum(len(job['skippedMethods']) for job in jobs), 3)

    def test_rejects_unknown_skipped_method_even_when_total_is_unchanged(self):
        self.logs[2] = self.logs[2].replace('testTabletNewSearchLeavesPreviousDetail',
                                          'testHomeAudiobookPlayAndMenuContinueStartWithoutSecondPlay')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_duplicate_skip_within_or_across_shards(self):
        original = copy.deepcopy(self.logs)
        for job, before in [(2, 'testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation'),
                            (3, 'testTabletSearchKeepsHeaderAndPlayerVisible')]:
            with self.subTest(job=job):
                self.logs = copy.deepcopy(original)
                self.logs[job] = self.logs[job].replace(before, 'testTabletNewSearchLeavesPreviousDetail')
                with self.assertRaises(QualificationError): self.check()

    def test_rejects_missing_expected_skip_even_with_consistent_count(self):
        missing = next(line for line in self.logs[3].splitlines(keepends=True) if "' skipped" in line)
        self.logs[3] = self.logs[3].replace(missing, '').replace('1 tests skipped and ', '')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_skips_without_named_completion_evidence(self):
        self.logs[2] = ''.join(line for line in self.logs[2].splitlines(keepends=True) if "' skipped" not in line)
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_skip_without_a_start_in_the_same_job(self):
        self.logs[2] = ''.join(line for line in self.logs[2].splitlines(keepends=True)
                              if not ('testTabletNewSearchLeavesPreviousDetail' in line and "' started." in line))
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_tablet_skip_even_for_a_permitted_phone_method(self):
        skipped = ''.join(line for line in self.logs[3].splitlines(keepends=True) if 'testTabletSearchKeepsHeaderAndPlayerVisible' in line)
        self.logs[7] = skipped + self.logs[7].replace('0 failures', '1 tests skipped and 0 failures')
        with self.assertRaises(QualificationError): self.check()

    def test_rejects_incomplete_runtime_baseline(self):
        self.logs[12] = self.logs[12].replace('MP3/AAC/FLAC encode, probe, decode passed', '')
        with self.assertRaises(QualificationError): self.check()

    def test_allows_additional_baseline_tests(self):
        self.logs[12] = self.logs[12].replace('802 tests', '814 tests')
        self.logs[13] = self.logs[13].replace('193', '194').replace('5 tests', '6 tests')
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


if __name__ == '__main__':
    unittest.main()
