"""Lookup evidence must distinguish waits without leaking between requests."""
import threading
import unittest

from app.catalog_lookup import LOOKUP_STAGES, mark_lookup_stage, observe_lookup
from app.manifest_timings import ManifestTimings


class CatalogLookupTimingTests(unittest.TestCase):
    def test_nested_and_failed_requests_restore_observer(self):
        outer, inner = [], []
        mark_lookup_stage('lookup-lock')
        with observe_lookup(outer.append):
            mark_lookup_stage('lookup-lock')
            with self.assertRaisesRegex(RuntimeError, 'request failed'):
                with observe_lookup(inner.append):
                    mark_lookup_stage('lookup-query')
                    raise RuntimeError('request failed')
            mark_lookup_stage('lookup-stat')
        mark_lookup_stage('lookup-exclusions')
        self.assertEqual(outer, ['lookup-lock', 'lookup-stat'])
        self.assertEqual(inner, ['lookup-query'])

    def test_concurrent_requests_keep_separate_observers(self):
        barrier = threading.Barrier(2)
        seen = [[], []]
        errors = []

        def request(index):
            try:
                with observe_lookup(seen[index].append):
                    mark_lookup_stage('lookup-lock')
                    barrier.wait(timeout=2)
                    mark_lookup_stage('lookup-query' if index == 0 else 'lookup-path')
                    barrier.wait(timeout=2)
            except BaseException as error:
                errors.append(error)

        workers = [threading.Thread(target=request, args=(index,)) for index in range(2)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join(timeout=3)
        self.assertFalse(any(worker.is_alive() for worker in workers))
        self.assertEqual(errors, [])
        self.assertEqual(seen, [['lookup-lock', 'lookup-query'], ['lookup-lock', 'lookup-path']])

    def test_private_timing_distinguishes_lock_and_filesystem_work(self):
        now = [0.0]
        timings = ManifestTimings(clock=lambda: now[0], wall=lambda: 123)
        with timings.request(True) as trace:
            trace.mark('lookup')
            with observe_lookup(trace.mark_lookup):
                mark_lookup_stage('lookup-lock')
                now[0] = 2.0
                mark_lookup_stage('lookup-query')
                now[0] = 2.25
                mark_lookup_stage('lookup-path')
                now[0] = 3.25
                mark_lookup_stage('lookup-stat')
                now[0] = 3.75
            trace.mark('revision')
        result = timings.snapshot()['recent'][0]
        self.assertEqual(result['elapsed_ms'], 3750)
        self.assertEqual(result['stages_ms']['lookup'], 3750)
        self.assertEqual(result['lookup_stages_ms']['lookup-lock'], 2000)
        self.assertEqual(result['lookup_stages_ms']['lookup-query'], 250)
        self.assertEqual(result['lookup_stages_ms']['lookup-path'], 1000)
        self.assertEqual(result['lookup_stages_ms']['lookup-stat'], 500)
        self.assertNotIn('stages_ms', timings.health())
        self.assertNotIn('lookup_stages_ms', timings.health())

    def test_active_failed_and_repeated_lookups_keep_the_legacy_total(self):
        now = [0.0]
        timings = ManifestTimings(clock=lambda: now[0], wall=lambda: 123)
        with self.assertRaises(OSError):
            with timings.request(False) as trace:
                trace.mark('lookup')
                with observe_lookup(trace.mark_lookup):
                    mark_lookup_stage('lookup-lock')
                    now[0] = 1.0
                    active = timings.snapshot()['active'][0]
                    self.assertEqual(active['stage'], 'lookup')
                    self.assertEqual(active['stages_ms']['lookup'], 1000)
                    self.assertEqual(active['lookup_stages_ms']['lookup-lock'], 1000)
                trace.mark('revision')
                now[0] = 1.5
                trace.mark('lookup')
                with observe_lookup(trace.mark_lookup):
                    mark_lookup_stage('lookup-stat')
                    now[0] = 3.0
                    raise OSError('not exported')
        result = timings.snapshot()['recent'][0]
        self.assertEqual(result['outcome'], 'failed')
        self.assertEqual(result['elapsed_ms'], 3000)
        self.assertEqual(result['stages_ms']['lookup'], 2500)
        self.assertEqual(result['stages_ms']['revision'], 500)
        self.assertEqual(result['lookup_stages_ms'], {'lookup-lock': 1000, 'lookup-stat': 1500})

    def test_stage_vocabulary_cannot_include_paths_or_identifiers(self):
        self.assertEqual(len(LOOKUP_STAGES), 6)
        with observe_lookup(lambda _: self.fail('Unknown field reached the observer')):
            for invalid in ('/private/file', 'track-123', 'lookup-url'):
                with self.subTest(stage=invalid), self.assertRaises(ValueError):
                    mark_lookup_stage(invalid)
