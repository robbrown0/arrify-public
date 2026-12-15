import os
import unittest
from unittest.mock import patch
from tools import testflight_internal as internal
from tools.testflight_internal import wait_for_internal_testing


class InternalDistributionTests(unittest.TestCase):
    def run_distribution(self, automatic=True, state='IN_BETA_TESTING', audience='INTERNAL_ONLY', requested='INTERNAL_ONLY', external_state='READY_FOR_BETA_SUBMISSION', external_groups=False, individual_testers=False, submissions=False, paginated=False, membership_paginated=False, external_all_builds=False, membership_forbidden=False, internal_paginated=False, external_after_assignment=False):
        writes = []
        def request(url, method='GET', payload=None, token=None):
            path = url.removeprefix(internal.API).split('?')[0]
            if method != 'GET':
                writes.append(path)
                return {}
            if path == '/v1/apps':
                return {'data': [{'id': 'app'}]}
            if path == '/v1/builds':
                return {'data': [{'id': 'build', 'attributes': {'processingState': 'VALID', 'buildAudienceType': audience}, 'relationships': {'preReleaseVersion': {'data': {'id': 'version'}}}}], 'included': [{'id': 'version', 'type': 'preReleaseVersions', 'attributes': {'version': '0.3.0'}}]}
            if path.endswith('/buildBetaDetail'):
                return {'data': {'attributes': {'internalBuildState': state, 'externalBuildState': external_state}}}
            if path == '/v1/betaAppReviewSubmissions':
                return {'data': [{'id': 'review'}] if submissions else []}
            if path == '/v1/builds/build/individualTesters':
                return {'data': [{'id': 'tester'}] if individual_testers else []}
            if path == '/v1/apps/app/betaGroups':
                return {'data': [{'id': 'internal', 'attributes': {'isInternalGroup': True, 'hasAccessToAllBuilds': automatic}}, {'id': 'external', 'attributes': {'isInternalGroup': False, 'hasAccessToAllBuilds': external_all_builds}}], 'links': {'next': 'next-page' if paginated else None}}
            if path == '/v1/betaGroups/internal/relationships/builds':
                return {'data': [], 'links': {'next': 'next-page' if internal_paginated else None}}
            if path == '/v1/betaGroups/external/relationships/builds':
                if membership_forbidden:
                    raise RuntimeError('HTTP 403 FORBIDDEN_ERROR')
                return {'data': [{'id': 'build'}] if external_groups or (external_after_assignment and writes) else [{'id': 'other-build'}], 'links': {'next': 'next-page' if membership_paginated else None}}
            self.fail('Unexpected endpoint: ' + path)
        self.distribution_writes = writes
        with patch.dict(os.environ, BUILD_NUMBER='8', APP_VERSION='0.3.0', BUILD_AUDIENCE_TYPE=requested), patch.object(internal, 'request', side_effect=request), patch.object(internal, 'signing_token', return_value='fixture'):
            internal.main()
        return writes

    def test_automatic_group_needs_no_manual_assignment(self):
        self.assertEqual(self.run_distribution(), [])

    def test_notes_are_published_before_testing_state_is_polled(self):
        order=[]
        with patch.object(internal,'publish_internal_notes',side_effect=lambda *args:order.append('notes')), patch.object(internal,'wait_for_internal_testing',side_effect=lambda *args:order.append('wait')):
            self.run_distribution(audience='APP_STORE_ELIGIBLE',requested='APP_STORE_ELIGIBLE')
        self.assertEqual(order,['notes','wait'])

    def test_manual_assignment_never_touches_external_group(self):
        self.assertEqual(self.run_distribution(automatic=False), ['/v1/betaGroups/internal/relationships/builds'])

    def test_pending_state_does_not_report_success(self):
        with self.assertRaisesRegex(RuntimeError, 'not ready'):
            self.run_distribution(state='PROCESSING')

    def test_promotable_build_requires_explicit_audience_selection(self):
        with self.assertRaisesRegex(RuntimeError, 'requested audience'):
            self.run_distribution(audience='APP_STORE_ELIGIBLE')
        self.assertEqual(self.distribution_writes, [])

    def test_promotable_stage_only_assigns_internal_groups(self):
        self.assertEqual(self.run_distribution(automatic=False, audience='APP_STORE_ELIGIBLE', requested='APP_STORE_ELIGIBLE'), ['/v1/betaGroups/internal/relationships/builds'])

    def test_staged_distribution_refuses_external_access_or_review_before_writing(self):
        for scenario in ({'external_groups': True}, {'individual_testers': True}, {'submissions': True}, {'external_state': 'IN_BETA_TESTING'}, {'paginated': True}, {'membership_paginated': True}, {'external_all_builds': True}, {'membership_forbidden': True}, {'internal_paginated': True}):
            with self.subTest(scenario=scenario), self.assertRaises(RuntimeError):
                self.run_distribution(automatic=False, audience='APP_STORE_ELIGIBLE', requested='APP_STORE_ELIGIBLE', **scenario)
            self.assertEqual(self.distribution_writes, [])

    def test_staged_distribution_rechecks_external_access_after_assignment(self):
        with self.assertRaisesRegex(RuntimeError, 'external group access'):
            self.run_distribution(automatic=False, audience='APP_STORE_ELIGIBLE', requested='APP_STORE_ELIGIBLE', external_after_assignment=True)
        self.assertEqual(self.distribution_writes, ['/v1/betaGroups/internal/relationships/builds'])

    def test_internal_only_assignment_rejects_unexamined_membership(self):
        with self.assertRaisesRegex(RuntimeError, 'fully examined'):
            self.run_distribution(automatic=False, internal_paginated=True)
        self.assertEqual(self.distribution_writes, [])

    def test_unknown_audience_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'Unknown build audience'):
            self.run_distribution(requested='unexpected')
        self.assertEqual(self.distribution_writes, [])


class InternalDistributionPollingTests(unittest.TestCase):
    def test_eventual_assignment_polls_only_the_exact_build(self):
        states = iter(['READY_FOR_BETA_TESTING', 'READY_FOR_BETA_TESTING', 'IN_BETA_TESTING'])
        paths, sleeps = [], []
        def api(path):
            paths.append(path)
            return {'data': {'attributes': {'internalBuildState': next(states)}}}
        wait_for_internal_testing(api, 'build-30', sleep=sleeps.append)
        self.assertEqual(paths, ['/v1/builds/build-30/buildBetaDetail'] * 3)
        self.assertEqual(sleeps, [10, 10])

    def test_timeout_does_not_claim_distribution(self):
        api = lambda _: {'data': {'attributes': {'internalBuildState': 'READY_FOR_BETA_TESTING'}}}
        with self.assertRaisesRegex(RuntimeError, 'still pending'):
            wait_for_internal_testing(api, 'build-30', sleep=lambda _: None, attempts=2)

    def test_unexpected_state_does_not_retry_or_release(self):
        api = lambda _: {'data': {'attributes': {'internalBuildState': 'EXPIRED'}}}
        with self.assertRaisesRegex(RuntimeError, 'not ready'):
            wait_for_internal_testing(api, 'build-30', sleep=lambda _: self.fail('Unexpected retry'))

class InternalNotesTests(unittest.TestCase):
    def test_build80_notes_fit_and_include_all_eight_shortcuts(self):
        value=internal.build_notes('80','0.4.1')
        self.assertLessEqual(len(value),4000)
        for action in ['Play content:', 'Resume music:', 'Resume audiobook:', 'Control playback:', 'Set sleep timer:', 'Cancel sleep timer:', 'Set narration speed:', 'Bookmark audiobook:']:
            self.assertIn(action,value)
        self.assertIn('What to test',value)

    def test_notes_update_only_the_exact_build_and_never_review_or_group_access(self):
        for exists in [False,True]:
            with self.subTest(existing=exists):
                writes=[];rows=[{'id':'notes','attributes':{'locale':'en-US','whatsNew':'old'}}] if exists else []
                def api(path,method='GET',payload=None):
                    if method=='GET':
                        self.assertEqual(path,'/v1/builds/exact-build/betaBuildLocalizations')
                        return {'data':rows}
                    writes.append((path,method))
                    self.assertIn(path,('/v1/betaBuildLocalizations','/v1/betaBuildLocalizations/notes'))
                    value=payload['data']['attributes']['whatsNew']
                    if not exists:self.assertEqual(payload['data']['relationships']['build']['data']['id'],'exact-build')
                    rows[:]=[{'id':'notes','attributes':{'locale':'en-US','whatsNew':value}}]
                    return {}
                internal.publish_internal_notes(api,'exact-build','80','0.4.1')
                self.assertEqual(len(writes),1)
                internal.publish_internal_notes(api,'exact-build','80','0.4.1')
                self.assertEqual(len(writes),1,'Matching notes must not be rewritten')
