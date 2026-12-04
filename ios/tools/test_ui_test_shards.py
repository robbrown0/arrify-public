import importlib.util
import json
import math
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ui_shards", ROOT / "ios/tools/ui_test_shards.py")
shards = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shards)


class UIShardTests(unittest.TestCase):
    def test_full_partition_includes_reported_regressions_once(self):
        tests = shards.discover(ROOT / "ios/UITests")
        selected = [shards.select(tests, index, 2) for index in range(2)]
        self.assertEqual(sorted(selected[0] + selected[1]), tests)
        self.assertFalse(set(selected[0]) & set(selected[1]))
        for name in ["testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation",
                     "testAudiobookListLoadsPagesRetriesAndKeepsPositionAfterDetails",
                     "testAudiobookActionsUnreadAndFinishedStayConsistentAcrossShelves",
                     "testHomeScrollPositionSurvivesFullScreenPlayerDismissal"]:
            self.assertIn("LaunchTests/" + name, tests)

    def test_unsupported_test_declarations_fail_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "Cases.swift").write_text("final class Cases: XCTestCase {\n private func testHidden() {}\n}")
            with self.assertRaises(ValueError):
                shards.discover(root)

    def test_audit_requires_every_selected_runtime_method(self):
        expected = ["Cases/testOne", "Cases/testTwo"]
        log = "Test Case '-[ArrifyUITests.Cases testOne]' passed.\nExecuted 1 test, with 0 failures"
        with self.assertRaises(ValueError):
            shards.audit(log, expected)
        log += "\nTest Case '-[ArrifyUITests.Cases testTwo]' skipped.\nExecuted 2 tests, with 1 test skipped and 0 failures"
        shards.audit(log, expected)

    def test_audit_rejects_unexpected_tests_or_wrong_count(self):
        log = "Test Case '-[ArrifyUITests.Cases testOne]' passed.\nExecuted 2 tests, with 0 failures"
        with self.assertRaises(ValueError):
            shards.audit(log, ["Cases/testOne"])
        with self.assertRaises(ValueError):
            shards.audit(log, ["Cases/testOther"])
        with self.assertRaises(ValueError):
            shards.audit(log.replace("2 tests, with 0 failures", "1 test, with 1 failure"), ["Cases/testOne"])

    def test_empty_discovery_and_invalid_shards_fail(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(ValueError):
                shards.discover(Path(folder))
        for index, count in [(2, 2), (-1, 2), (0, 3)]:
            with self.assertRaises(ValueError):
                shards.select(["Cases/testOne", "Cases/testTwo"], index, count)

    def test_duration_balancing_covers_every_current_case_once_and_bounds_cardinality(self):
        tests = shards.discover(ROOT / 'ios/UITests')
        weights = shards.load_weights()
        parts = [shards.select(tests, i, 4) for i in range(4)]
        self.assertEqual(sorted(name for part in parts for name in part), tests)
        self.assertTrue(all(0 < len(part) <= math.ceil(len(tests) / 4) for part in parts))
        self.assertEqual(parts, [shards.select(list(reversed(tests)), i, 4) for i in range(4)])
        loads = [sum(weights.get(name, 120) for name in part) for part in parts]
        old = [sum(weights.get(name, 120) for name in shards.select(tests, i, 2)) for i in range(2)]
        self.assertLess(max(loads), max(old) * .65)

    def test_new_tests_use_fallback_and_remain_in_exact_partition_above_48(self):
        old = shards.discover(ROOT / 'ios/UITests')
        for size in (49, 51, 57):
            tests = sorted(old + [f'NewCases/testAdded{i}' for i in range(size - len(old))])
            parts = [shards.select(tests, i, 4) for i in range(4)]
            self.assertEqual(sorted(name for part in parts for name in part), tests)
            self.assertTrue(all(0 < len(part) <= math.ceil(size / 4) for part in parts))
            explicit = {**shards.load_weights(), **{name: 120 for name in tests if name.startswith('NewCases/')}}
            self.assertEqual(parts, [shards.select(tests, i, 4, explicit) for i in range(4)])

    def test_invalid_weight_manifest_fails_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'weights.json'
            for value in ({'Cases/testOne': 0}, {'Cases/testOne': -1}, {'Cases/testOne': True},
                          {'Cases/testOne': float('inf')}, {'bad': 3}, []):
                path.write_text(json.dumps(value))
                with self.assertRaises(ValueError): shards.load_weights(path)

    def strict_log(self, rows):
        skipped = sum(status == 'skipped' for _, status in rows)
        lines = [f"Test Case '-[ArrifyUITests.{name.replace('/', ' ')}]' {status} (1.0 seconds)." for name, status in rows]
        lines += [f'Executed {len(rows)} tests, with {skipped} tests skipped and 0 failures (0 unexpected)', '** TEST SUCCEEDED **']
        return '\n'.join(lines)

    def test_four_shard_audit_requires_terminal_results_and_no_retry_duplicates(self):
        names = ['Cases/testOne', 'Cases/testTwo']
        log = self.strict_log([(name, 'passed') for name in names])
        self.assertEqual(shards.audit_results(log, names, 'iPad'), [])
        for broken in (log.replace("' passed", "' started"),
                       log + "\nTest Case '-[ArrifyUITests.Cases testOne]' failed (1.0 seconds).",
                       log + "\nTest Case '-[ArrifyUITests.Cases testOne]' passed (1.0 seconds).",
                       log.replace('0 unexpected', '1 unexpected'),
                       log.replace('** TEST SUCCEEDED **', '')):
            with self.assertRaises(ValueError): shards.audit_results(broken, names, 'iPad')

    def test_named_skips_cannot_be_swapped_or_used_on_ipad(self):
        tablet = 'LaunchTests/testTabletNewSearchLeavesPreviousDetail'
        names = [tablet, 'Cases/testOther']
        valid = self.strict_log([(tablet, 'skipped'), ('Cases/testOther', 'passed')])
        self.assertEqual(shards.audit_results(valid, names, 'iPhone'), [tablet])
        swapped = self.strict_log([(tablet, 'passed'), ('Cases/testOther', 'skipped')])
        for log, device in [(swapped, 'iPhone'), (valid, 'iPad'), (valid, None)]:
            with self.assertRaises(ValueError): shards.audit_results(log, names, device)

    def test_cli_emits_complete_versioned_source_inventory_and_runtime_selection(self):
        names = shards.discover(ROOT / 'ios/UITests')
        selected = shards.select(names, 0, 4)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'runtime.log'
            receipt_path = Path(folder) / 'receipt.json'
            path.write_text(self.strict_log([(name, 'passed') for name in selected]))
            output = subprocess.check_output(['python3', '-B', str(ROOT / 'ios/tools/ui_test_shards.py'),
                '--count', '4', '--shard', '0', '--device', 'iPad', '--audit-log', str(path),
                '--receipt', str(receipt_path)], text=True)
            saved = json.loads(receipt_path.read_text())
        receipt = json.loads(output.splitlines()[0].removeprefix('UI shard receipt: '))
        self.assertEqual(receipt, dict(version=1,device='iPad',shard=0,count=4,
                                      inventory=names,selected=selected,skipped=[]))
        self.assertEqual(saved, receipt)
        self.assertIn(f'UI coverage verified: {len(selected)}/{len(names)} methods in shard 1/4', output)

    def test_workflow_matrix_and_audit_agree_on_four_shards(self):
        text = (ROOT / '.github/workflows/ios-prototype.yml').read_text()
        matrix = next(line for line in text.splitlines() if line.strip().startswith('shard:'))
        self.assertEqual(json.loads(re.findall(r"'(\[[^']+\])'", matrix)[-1]), ['0', '1', '2', '3'])
        self.assertEqual(re.findall(r"suite: app, shard: '(\d)'", text), ['1', '2', '3'])
        calls = [line for line in text.splitlines() if 'python3 ios/tools/ui_test_shards.py' in line]
        self.assertEqual(len(calls), 2)
        self.assertTrue(all('--count 4 --device "$DEVICE_FAMILY"' in line for line in calls))
        self.assertIn('fail-fast: false', text)
        self.assertIn('-attempt-${{ github.run_attempt }}', text)
        self.assertIn('build/ui-test-receipt.json', text)
