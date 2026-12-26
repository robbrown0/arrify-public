#!/usr/bin/env python3
"""Verify saved native results against identical product and test inputs.

This is an explicit alternative to the complete-single-run verifier. It does not
turn a failed workflow into a successful one. Whole jobs must pass; a narrowly
reviewed failed UI execution may contribute its independently completed passing
cases only after separate unchanged cases resolve every recorded failure.
Receipts retain actual conclusions, selections, checkouts and log digests.
"""
import argparse
import base64
import hashlib
import io
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import zipfile


MANIFEST_PATH = 'ios/qualification/build88-evidence.json'
BASELINE_MANIFEST_PATH = 'ios/qualification/build88-baseline.json'
PARTITIONED_MANIFEST_PATH = 'ios/qualification/build89-evidence.json'
PARTITIONED_BASELINE_PATH = 'ios/qualification/build89-baseline.json'
PHONE_SKIPS = frozenset({
    'LaunchTests/testTabletNewSearchLeavesPreviousDetail',
    'LaunchTests/testTabletSearchKeepsHeaderAndPlayerVisible',
    'LaunchTests/testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation',
})
FOCUSED_CASES = frozenset({
    'LaunchTests/testLongTitlePlayerDismissalRestoresSearchResponsiveness',
    'SongIdentificationUITests/testIdentificationKeepsControlsReachableWithLargeText',
})
CORRECTED_CASE = 'SongIdentificationUITests/testIdentificationKeepsControlsReachableWithLargeText'
CORRECTED_FILE = 'ios/UITests/SongIdentificationUITests.swift'
REVIEWED_CASE_BODIES = frozenset({
    '38eabcf2a6017bbf63880a43cb7d3ba90b5d595be5ed8e4934f0e9fd41eaf552',
    'd5225366b315b14eceb917b2af9ecd715f8b9b185ea525da29bce389357fcc86',
})
BASELINE_TOOLING = frozenset({
    'tools/testflight_case_evidence.py',
    'tools/testflight_qualification.py', 'tools/testflight_evidence_reuse.py',
    'tests/test_testflight_qualification.py', 'tests/test_testflight_evidence_reuse.py',
    # Presentation documentation is not copied into the runtime/test image.
    'docs/playback-release-year.md',
    # Build-specific notes are validated separately by the release guard suite.
    'docs/releases/0.4.1-89.md',
})
CI_ONLY_TOOLS = frozenset('ios/tools/' + name for name in (
    'ci_simulator.py', 'wait_for_host.py', 'ui_test_shards.py',
    'test_ci_simulator.py', 'test_wait_for_host.py', 'test_ui_test_shards.py',
))
# Private proof serialization does not build or change the native app. Its
# rejection tests run separately before distribution, and UUID/export guards
# still validate the actual archive and exported binary.
RELEASE_METADATA_TOOLS = frozenset({
    'ios/tools/release_diagnostics.py', 'ios/tools/test_release_diagnostics.py',
})


class EvidenceError(RuntimeError):
    pass


def require(value, message):
    if not value:
        raise EvidenceError(message)


def digest(value):
    return hashlib.sha256(value).hexdigest()


def canonical(log):
    return log.replace('\r\n', '\n')


class GitRepository:
    def __init__(self, root=None):
        self.root = Path(root) if root is not None else Path(__file__).resolve().parents[1]
        self.snapshots = {}
        self.available_sources = set()

    def ensure(self, source):
        require(re.fullmatch('[0-9a-f]{40}', source or ''), 'Expected full source SHA')
        if source in self.available_sources:
            return
        result = subprocess.run(['git', 'cat-file', '-e', source + '^{commit}'], cwd=self.root,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if result.returncode:
            # Squash merges or branch cleanup can leave an evidence commit
            # outside the checkout's fetched refs. Fetch that exact object only.
            subprocess.run(['git', 'fetch', '--no-tags', 'origin', source], cwd=self.root, check=True)
        self.available_sources.add(source)

    def tree(self, source):
        self.ensure(source)
        return subprocess.check_output(['git', 'rev-parse', source + '^{tree}'], cwd=self.root, text=True).strip()

    def snapshot(self, source):
        self.ensure(source)
        if source not in self.snapshots:
            rows = subprocess.check_output(['git', 'ls-tree', '-rz', source], cwd=self.root)
            result = {}
            for row in rows.split(b'\0'):
                if not row:
                    continue
                header, path = row.split(b'\t', 1)
                mode, kind, sha = header.decode().split()
                require(kind in ('blob', 'commit'), 'Unexpected Git object')
                result[path.decode()] = (mode, kind, sha)
            self.snapshots[source] = result
        return self.snapshots[source]

    def read(self, source, path):
        self.ensure(source)
        return subprocess.check_output(['git', 'show', source + ':' + path], cwd=self.root)


def projection(rows, kind):
    def included(path):
        if kind == 'baseline':
            return (not path.startswith(('ios/', '.github/')) and path not in BASELINE_TOOLING
                    or path == '.github/workflows/release-baseline.yml')
        if kind in ('app', 'ui'):
            product = path.startswith('ios/') and not path.startswith((
                'ios/AppTests/', 'ios/UITests/', 'ios/Tests/', 'ios/qualification/'))
            product = product and path != 'ios/README.md' and path not in CI_ONLY_TOOLS | RELEASE_METADATA_TOOLS
            tests = path.startswith(('ios/AppTests/', 'ios/Tests/')) if kind == 'app' else path.startswith('ios/UITests/')
            return product or tests
        raise EvidenceError('Unknown evidence type')
    selected = {path: value for path, value in rows.items() if included(path)}
    require(selected, 'Empty source identity')
    return selected


def fingerprint(rows, kind):
    return digest(json.dumps(projection(rows, kind), sort_keys=True, separators=(',', ':')).encode())


def selected_input_fingerprint(repository, source, kind, selected=None):
    rows = dict(repository.snapshot(source))
    if kind == 'ui' and selected is not None and CORRECTED_CASE not in selected and CORRECTED_FILE in rows:
        # The only reviewed UI edit is inside this one method. A saved result
        # cannot cover that changed method, but its other methods remain valid
        # when every helper, fixture, other test and production byte still match.
        text = repository.read(source, CORRECTED_FILE).decode()
        pattern = r'^    @MainActor func testIdentificationKeepsControlsReachableWithLargeText\(\) \{\n.*?^    \}'
        matches = list(re.finditer(pattern, text, re.M | re.S))
        require(len(matches) == 1 and digest(matches[0][0].encode()) in REVIEWED_CASE_BODIES,
                'Unreviewed changed UI method')
        match = matches[0]
        normalized = text[:match.start()] + '<separately-qualified-navigation-method>' + text[match.end():]
        mode, kind_name, _ = rows[CORRECTED_FILE]
        rows[CORRECTED_FILE] = (mode, kind_name, digest(normalized.encode()))
    return fingerprint(rows, kind)


def inventory(repository, source, root, *, qualified=False):
    result = []
    for path in sorted(repository.snapshot(source)):
        if not path.startswith(root + '/') or not path.endswith('.swift'):
            continue
        text = repository.read(source, path).decode()
        methods = re.findall(r'\bfunc\s+(test\w+)\s*\(', text)
        if qualified and methods:
            classes = re.findall(r'\bclass\s+(\w+)\s*:\s*XCTestCase\b', text)
            require(len(classes) == 1, 'Ambiguous UI test discovery')
            result.extend(classes[0] + '/' + method for method in methods)
        else:
            result.extend(methods)
    require(result and (not qualified or len(result) == len(set(result))), 'Invalid test inventory')
    return sorted(result)


def blob(get, source, path):
    value = get(f'contents/{path}?ref={source}')
    require(value.get('encoding') == 'base64', 'Missing GitHub source contents')
    return base64.b64decode(value['content'])


def assert_source(repository, get, source):
    require(re.fullmatch('[0-9a-f]{40}', source or ''), 'Expected full source SHA')
    tree = get('git/commits/' + source)['tree']['sha']
    require(repository.tree(source) == tree, 'Local and GitHub source trees differ')
    return tree


def test_result(log, expected, skipped, *, cases=None):
    log = re.sub(r'\x1b\[[0-9;]*m', '', log)
    phases = re.findall(r'(?m)^(?:\S+Z\s+)?\s*\*\* TEST(?:( BUILD| EXECUTE))? (SUCCEEDED|FAILED) \*\*\s*$', log)
    require(phases and all(status == 'SUCCEEDED' for _, status in phases), 'Missing or failed XCTest phases')
    names = {name.strip() for name, _ in phases}
    require('BUILD' in names and ('EXECUTE' in names or '' in names), 'Missing genuine build and test success')
    counts = re.findall(r'Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures \((\d+) unexpected\)', log)
    require(counts, 'Missing complete XCTest summary')
    actual = tuple(int(v or 0) for v in counts[-1])
    require(actual == (expected, skipped, 0, 0), 'Incomplete or failed XCTest coverage')
    require(not re.search(r"Test Case .* failed \(|:\d+(?::\d+)?: error:", log), 'Actual test or build failure remains')
    if cases is None:
        return set()
    rows = re.findall(r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' (passed|skipped|failed) \(", log)
    observed = [suite + '/' + method for suite, method, _ in rows]
    require(len(observed) == len(set(observed)) == expected and set(observed) == set(cases), 'UI methods omitted, duplicated or unexpected')
    started = [suite + '/' + method for suite, method in re.findall(
        r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' started\.", log)]
    require(len(started) == len(set(started)) == expected and set(started) == set(cases), 'Incomplete UI start evidence')
    skipped_methods = {suite + '/' + method for suite, method, result in rows if result == 'skipped'}
    require(len(skipped_methods) == skipped, 'Incomplete UI skip evidence')
    return skipped_methods


def assert_role(entry):
    role = (entry['device'], entry['kind'], entry.get('part'))
    if entry['workflow'] == '.github/workflows/ios-prototype.yml':
        shard = 0 if entry['kind'] == 'app' else entry['part']
        expected = f"qualify ({entry['device']}, {entry['kind']}, {shard})"
        if entry.get('appExecution') == 'all-app-with-recovery-ui':
            require(role in {('iPhone', 'app', None), ('iPad', 'app', None)}, 'Invalid complete app role')
            expected = f"qualify ({entry['device']}, targeted, all)"
    elif entry['workflow'] == '.github/workflows/apple-ui1-progress.yml':
        require(role == ('iPhone', 'ui', 1), 'Diagnostic device or suite differs')
        expected = 'ui1'
    elif entry['workflow'] == '.github/workflows/apple-host-readiness-check.yml':
        require(role == ('iPad', 'app', None), 'Diagnostic device or suite differs')
        expected = 'runtime-workaround (iPad, app)'
    elif entry['workflow'] == '.github/workflows/apple-missing-ipad-ui.yml':
        require(role[:2] == ('iPad', 'ui'), 'Diagnostic device or suite differs')
        expected = f"missing-ipad-ui ({entry['part']})"
    elif entry['workflow'] == '.github/workflows/apple-focused-ipad-ui.yml':
        chosen = set(entry.get('selectedCases', []))
        require(role == ('iPad', 'ui', 1) and (chosen == FOCUSED_CASES or
                chosen == FOCUSED_CASES - {CORRECTED_CASE} and entry.get('jobConclusion') == 'failure'),
                'Unexpected focused case selection')
        expected = 'focused-ipad-ui'
    elif entry['workflow'] == '.github/workflows/apple-tagged-navigation-check.yml':
        require(role in {('iPhone', 'ui', 1), ('iPad', 'ui', 1)} and
                entry.get('selectedCases') == [CORRECTED_CASE], 'Unexpected corrected case selection')
        expected = f"tagged-navigation ({entry['device']})"
    else:
        raise EvidenceError('Unreviewed evidence workflow')
    require(entry['jobName'] == expected, 'Job device or suite differs')


def passed_ui_fragment(log, run_cases, selected, excluded):
    """Retain complete passing cases without relabelling the failed execution."""
    log = re.sub(r'\x1b\[[0-9;]*m', '', log)
    phases = re.findall(r'(?m)^(?:\S+Z\s+)?\s*\*\* TEST (BUILD|EXECUTE) (SUCCEEDED|FAILED) \*\*\s*$', log)
    require(phases == [('BUILD', 'SUCCEEDED'), ('EXECUTE', 'FAILED')], 'Unexpected partial execution phases')
    started = [a + '/' + b for a, b in re.findall(r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' started\.", log)]
    rows = [(a + '/' + b, status) for a, b, status in re.findall(
        r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' (passed|skipped|failed) \(", log)]
    timeouts = {a + '/' + b for a, b in re.findall(
        r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' exceeded execution time allowance", log)}
    require(len(started) == len(set(started)) == len(run_cases) and set(started) == set(run_cases), 'Incomplete partial-run start evidence')
    require(len(rows) == len({name for name, _ in rows}), 'Repeated partial-run terminal result')
    passed = {name for name, status in rows if status == 'passed'}
    failures = {name for name, status in rows if status == 'failed'} | timeouts
    require(not any(status == 'skipped' for _, status in rows), 'Unexpected partial-run skip')
    require(passed == set(selected) and failures == set(excluded) and failures
            and not passed & failures and passed | failures == set(run_cases), 'Unresolved, omitted or incorrectly selected case result')
    for line in log.splitlines():
        if re.search(r':\d+(?::\d+)?: error:', line):
            match = re.search(r"error: -\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]", line)
            require(match and match[1] + '/' + match[2] in failures, 'Unclassified build or test error')
    return phases


def inspect_job(repo, archive, entry, repository, get, logs, download, expected_cases, app_count, core_count,
                ui_parts=2, strict_app=False):
    assert_role(entry)
    source = entry['source']
    assert_source(repository, get, source)
    kind = entry['kind']
    chosen_inputs = entry.get('selectedCases', expected_cases[entry['part']::ui_parts]) if kind == 'ui' else None
    inputs = (lambda revision: fingerprint(repository.snapshot(revision), kind)) if strict_app else (
        lambda revision: selected_input_fingerprint(repository, revision, kind, chosen_inputs))
    source_fingerprint = inputs(source)
    require(source_fingerprint == inputs(archive),
            'Product or selected test inputs changed')
    run = get(f"actions/runs/{entry['run']}")
    require(run['repository']['full_name'] == run['head_repository']['full_name'] == repo, 'Unexpected evidence repository')
    require(run['status'] == 'completed' and run['head_sha'] == entry['workflowHead']
            and run['path'].split('@')[0] == entry['workflow'], 'Unexpected or unfinished evidence workflow')
    require(re.fullmatch(r'\.github/workflows/[A-Za-z0-9_-]+\.yml', entry['workflow']), 'Invalid workflow path')
    require(digest(blob(get, entry['workflowHead'], entry['workflow'])) == entry['workflowSha256'], 'Evidence workflow changed')
    job = get(f"actions/jobs/{entry['job']}")
    conclusion = entry.get('jobConclusion', 'success')
    partial = conclusion == 'failure'
    require(conclusion in ('success', 'failure'), 'Unexpected evidence conclusion')
    if partial:
        require(entry['kind'] == 'ui' and entry['device'] == 'iPad' and entry['part'] == 1
                and entry['workflow'] in ('.github/workflows/apple-missing-ipad-ui.yml', '.github/workflows/apple-focused-ipad-ui.yml')
                and entry.get('selectedCases') and entry.get('excludedFailures'), 'Unreviewed failed-job reuse')
    require(job['run_id'] == entry['run'] and job['name'] == entry['jobName']
            and job['status'] == 'completed' and job['conclusion'] == conclusion, 'Selected evidence job did not pass')
    if partial:
        failed_step = ('Run only missing iPad UI coverage' if entry['workflow'].endswith('apple-missing-ipad-ui.yml')
                       else 'Run only the two unmodified failing cases')
        require([s['name'] for s in job['steps'] if s['conclusion'] == 'failure'] == [failed_step],
                'Failed job has another failed stage')
        require(all(s['conclusion'] in ('success', 'skipped', 'failure') for s in job['steps']), 'Unfinished failed-job stage')
    else:
        require(all(step.get('conclusion') in ('success', 'skipped') for step in job['steps']), 'Failed job step remains')
    job_log = canonical(logs(entry['job']))
    require(digest(job_log.encode()) == entry['jobLogSha256'], 'Job log digest differs')
    checkouts = re.findall(r'(?m)^\S+Z ([0-9a-f]{40})\s*$', job_log)
    require(checkouts and get('git/commits/' + checkouts[0])['tree']['sha'] == get('git/commits/' + source)['tree']['sha'],
            'Logged checkout differs from declared evidence source')
    require('Xcode_27.1.app' in job_log, 'Missing expected Xcode selection')
    combined = job_log
    if 'artifact' in entry:
        spec = entry['artifact']
        artifact = get(f"actions/artifacts/{spec['id']}")
        require(not artifact['expired'] and artifact['workflow_run']['id'] == entry['run']
                and artifact['workflow_run']['head_sha'] == entry['workflowHead'], 'Unexpected or expired evidence artifact')
        require(artifact['digest'] == 'sha256:' + spec['sha256'], 'Artifact metadata digest differs')
        data = download(spec['id'])
        require(len(data) <= 20_000_000 and digest(data) == spec['sha256'], 'Artifact bytes differ')
        parts = []
        with zipfile.ZipFile(io.BytesIO(data)) as archive_zip:
            require(len(archive_zip.namelist()) == len(set(archive_zip.namelist())), 'Duplicate artifact members')
            for name, expected in spec['members'].items():
                require(archive_zip.getinfo(name).file_size <= 10_000_000, 'Oversized evidence log')
                content = archive_zip.read(name)
                require(digest(content) == expected, 'Artifact member digest differs')
                parts.append(content.decode())
        combined = '\n'.join(parts)
    item = {'job': entry['job'], 'name': entry['jobName'], 'checkout': checkouts[0], 'conclusion': conclusion,
            'run': entry['run'], 'containerConclusion': run['conclusion'], 'logSha256': entry['jobLogSha256'],
            'inputFingerprint': source_fingerprint}
    if kind == 'app':
        test_result(combined, app_count, 0)
        item.update(methods=app_count, skips=0)
        if strict_app:
            require(entry.get('appExecution') == 'all-app-with-recovery-ui', 'Unreviewed retained app selection')
            required_steps = {
                'Record Apple toolchain', 'Test API contracts',
                'Compile simulator tests before booting the runtime', 'Warm the selected simulator',
                'Require sustained stable host load before XCTest', 'Qualify app and UI regressions',
                'Verify packaged Siri shortcuts and voice assets', 'Preserve simulator build and test results',
            }
            if entry['device'] == 'iPhone':
                required_steps |= {'Build for physical devices without signing', 'Verify archive capability preservation'}
            passed_steps = {step.get('name') for step in job['steps'] if step['conclusion'] == 'success'}
            require(required_steps <= passed_steps, 'Missing complete app qualification stages')
            summary = re.search(r"Test Suite 'ArrifyAppTests\.xctest' passed at [^\n]+\n(?:\S+Z\s+)?\s*Executed (\d+) tests, with 0 failures \(0 unexpected\)", combined)
            require(summary and int(summary[1]) == app_count, 'Incomplete named app suite')
        if entry['device'] == 'iPhone' or strict_app:
            summary = re.search(r"Test Suite 'ArrifyCoreTests\.xctest' passed at [^\n]+\n(?:\S+Z\s+)?\s*Executed (\d+) tests, with 0 failures \(0 unexpected\)", combined)
            require(summary and int(summary[1]) == core_count, 'Incomplete shared Core tests')
            item['coreMethods'] = core_count
        return item, set()
    require(entry['kind'] == 'ui' and entry['device'] in ('iPhone', 'iPad')
            and entry['part'] in range(ui_parts), 'Invalid UI evidence selection')
    selected = expected_cases[entry['part']::ui_parts]
    if 'selectedCases' in entry:
        chosen = entry['selectedCases']
        require(entry['part'] == 1 and chosen
                and len(chosen) == len(set(chosen)) and set(chosen) < set(selected), 'Invalid partial case selection')
        if partial:
            original = entry['workflow'].endswith('apple-missing-ipad-ui.yml')
            run_cases = selected if original else sorted(FOCUSED_CASES)
            require(set(entry['excludedFailures']) == (FOCUSED_CASES if original else {CORRECTED_CASE}),
                    'Unexpected excluded failures')
            item['phaseResults'] = passed_ui_fragment(combined, run_cases, chosen, entry['excludedFailures'])
            item['excludedFailures'] = sorted(entry['excludedFailures'])
        elif entry['workflow'] == '.github/workflows/apple-ui1-progress.yml':
            require(entry['device'] == 'iPhone' and set(chosen) == set(selected) - {CORRECTED_CASE},
                    'Unexpected retained phone selection')
            skips = test_result(combined, len(selected), len(PHONE_SKIPS & set(selected)), cases=selected)
            require(skips == PHONE_SKIPS & set(selected), 'Unexpected UI skips')
            audit = f"UI coverage verified: {len(selected)}/{len(expected_cases)} methods in shard 2/2"
            require(audit in combined or audit in job_log, 'Missing original UI runtime audit')
            item.update(methods=len(chosen), skips=len(skips), skippedMethods=sorted(skips), selectedCases=sorted(chosen))
            return item, set(chosen)
        elif entry['workflow'] == '.github/workflows/apple-tagged-navigation-check.yml':
            require(chosen == [CORRECTED_CASE], 'Unexpected corrected case')
            test_result(combined, 1, 0, cases=chosen)
            require('Corrected navigation UI coverage verified: 1/1 method, zero skips/failures' in combined,
                    'Missing corrected case runtime audit')
        else:
            require(entry['workflow'] == '.github/workflows/apple-focused-ipad-ui.yml' and set(chosen) == FOCUSED_CASES,
                    'Unexpected focused workflow selection')
            test_result(combined, len(chosen), 0, cases=chosen)
            require('Focused original iPad UI coverage verified: 2/2 methods, zero skips/failures' in combined,
                    'Missing focused runtime audit')
        item.update(methods=len(chosen), skips=0, selectedCases=sorted(chosen))
        return item, set(chosen)
    skipped = len(PHONE_SKIPS & set(selected)) if entry['device'] == 'iPhone' else 0
    skips = test_result(combined, len(selected), skipped, cases=selected)
    require(skips == (PHONE_SKIPS & set(selected) if entry['device'] == 'iPhone' else set()), 'Unexpected UI skips')
    audit = f"UI coverage verified: {len(selected)}/{len(expected_cases)} methods in shard {entry['part'] + 1}/{ui_parts}"
    require(audit in job_log or audit in combined, 'Missing original UI runtime audit')
    item.update(methods=len(selected), skips=skipped, skippedMethods=sorted(skips))
    if 'artifact' in entry:
        item['artifact'] = entry['artifact']
    return item, set(selected)


def verify(repo, source, manifest, get, logs, download, repository=None):
    repository = repository or GitRepository()
    if manifest.get('schema') == 5:
        spec = importlib.util.spec_from_file_location('case_proof', Path(__file__).with_name('testflight_case_evidence.py'))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.verify(globals(), repo, source, manifest, get, logs, download, repository)
    tree = assert_source(repository, get, source)
    if manifest.get('schema') == 4:
        return verify_partitioned(repo, source, manifest, get, logs, download, repository, tree)
    require(manifest.get('schema') in (1, 2, 3) and manifest.get('version') == '0.4.1' and manifest.get('build') == 88,
            'Unexpected evidence manifest')
    cases = inventory(repository, source, 'ios/UITests', qualified=True)
    app_count = len(inventory(repository, source, 'ios/AppTests'))
    core_count = len(inventory(repository, source, 'ios/Tests'))
    entries = manifest['native']
    roles = [(e['device'], e['kind'], e.get('part')) for e in entries]
    expected = {(d, 'app', None) for d in ('iPhone', 'iPad')} | {(d, 'ui', p) for d in ('iPhone', 'iPad') for p in (0, 1)}
    require(len(roles) == len(set(roles)) == 6 and set(roles) == expected, 'Missing or duplicate native evidence roles')
    flattened = []
    for entry in entries:
        if 'fragments' in entry:
            role = (entry['device'], entry['kind'], entry['part'])
            expected_fragments = ({('iPad', 'ui', 1): 2} if manifest['schema'] == 2 else
                                  {('iPad', 'ui', 1): 3, ('iPhone', 'ui', 1): 2} if manifest['schema'] == 3 else {})
            require(role in expected_fragments and len(entry['fragments']) == expected_fragments[role], 'Unexpected fragmented role')
            for fragment in entry['fragments']:
                require((fragment['device'], fragment['kind'], fragment['part']) == role
                        and fragment.get('selectedCases'), 'Invalid fragment role')
            flattened.extend(entry['fragments'])
        else:
            require('selectedCases' not in entry and 'jobConclusion' not in entry, 'Partial evidence outside fragmented role')
            flattened.append(entry)
    require(len({e['job'] for e in flattened}) == len(flattened), 'Evidence job reused for multiple roles')
    if manifest['schema'] == 1:
        require(len(flattened) == 6 and all(e['run'] == manifest['missingNativeRun'] for e in flattened if e['device'] == 'iPad' and e['kind'] == 'ui'),
                'Missing iPad run differs from manifest')
    elif manifest['schema'] == 2:
        require(len(flattened) == 7, 'Incomplete fragmented coverage')
        focused = [e for e in flattened if e['workflow'] == '.github/workflows/apple-focused-ipad-ui.yml']
        require(len(focused) == 1 and focused[0]['run'] == manifest['missingNativeRun'], 'Focused run differs from manifest')
        require(all(e['run'] == manifest['initialPadUiRun'] for e in flattened if e['workflow'] == '.github/workflows/apple-missing-ipad-ui.yml'),
                'Original iPad run differs from manifest')
    else:
        require(len(flattened) == 9, 'Incomplete corrected-case coverage')
        fresh = [e for e in flattened if e['workflow'] == '.github/workflows/apple-tagged-navigation-check.yml']
        require(len(fresh) == 2 and {e['device'] for e in fresh} == {'iPhone', 'iPad'} and
                all(e['run'] == manifest['missingNativeRun'] for e in fresh), 'Corrected case run differs from manifest')
        original_focused = [e for e in flattened if e['workflow'] == '.github/workflows/apple-focused-ipad-ui.yml']
        require(len(original_focused) == 1 and original_focused[0]['run'] == manifest['originalFocusedRun'],
                'Original focused run differs from manifest')
        require(all(e['run'] == manifest['initialPadUiRun'] for e in flattened if e['workflow'] == '.github/workflows/apple-missing-ipad-ui.yml'),
                'Original iPad run differs from manifest')
    evidence = []
    covered = {'iPhone': set(), 'iPad': set()}
    for entry in flattened:
        item, methods = inspect_job(repo, source, entry, repository, get, logs, download, cases, app_count, core_count)
        require(not methods & covered[entry['device']], 'Duplicate UI coverage')
        covered[entry['device']].update(methods)
        evidence.append(item)
    require(all(methods == set(cases) for methods in covered.values()), 'Incomplete device UI coverage')
    evidence.extend(verify_baseline(repo, source, manifest['baseline'], get, logs, repository))
    return {'source': source, 'tree': tree, 'native_run': manifest['missingNativeRun'], 'baseline_run': manifest['baseline']['run'],
            'jobs': evidence, 'verification': 'unchanged-product-and-test-inputs', 'uiMethodsPerDevice': len(cases),
            'appMethodsPerDevice': app_count, 'evidenceManifestSha256': digest(json.dumps(manifest, sort_keys=True).encode())}


def verify_partitioned(repo, source, manifest, get, logs, download, repository, tree):
    """Keep whole successful app jobs and require every current four-way UI case.

    This schema accepts no failed fragments, selected-case exceptions, or changed
    tests. A targeted workflow is app evidence only when its named complete app
    and Core suites passed; its four UI cases do not replace any release shard.
    """
    require(manifest.get('version') == '0.4.1' and manifest.get('build') == 89,
            'Unexpected partitioned release manifest')
    cases = inventory(repository, source, 'ios/UITests', qualified=True)
    app_count = len(inventory(repository, source, 'ios/AppTests'))
    core_count = len(inventory(repository, source, 'ios/Tests'))
    entries = manifest['native']
    roles = [(e['device'], e['kind'], e.get('part')) for e in entries]
    expected = {(d, 'app', None) for d in ('iPhone', 'iPad')} | {
        (d, 'ui', p) for d in ('iPhone', 'iPad') for p in range(4)}
    require(len(roles) == len(set(roles)) == 10 and set(roles) == expected,
            'Missing or duplicate four-way native evidence roles')
    require(len({e['job'] for e in entries}) == 10, 'Evidence job reused for multiple roles')
    require(all(e['workflow'] == '.github/workflows/ios-prototype.yml'
                and not any(key in e for key in ('fragments', 'selectedCases', 'excludedFailures', 'jobConclusion', 'artifact'))
                for e in entries), 'Partitioned evidence requires whole successful standard jobs')
    require(all(e['run'] == manifest['missingNativeRun'] for e in entries if e['kind'] == 'ui'),
            'Four-way UI run differs from manifest')
    require(all(e.get('appExecution') == 'all-app-with-recovery-ui' for e in entries if e['kind'] == 'app')
            and all('appExecution' not in e for e in entries if e['kind'] == 'ui'), 'Invalid app execution declaration')
    covered = {'iPhone': set(), 'iPad': set()}
    evidence = []
    for entry in entries:
        item, methods = inspect_job(repo, source, entry, repository, get, logs, download,
                                    cases, app_count, core_count, ui_parts=4, strict_app=True)
        require(not methods & covered[entry['device']], 'Duplicate UI coverage')
        covered[entry['device']].update(methods)
        evidence.append(item)
    require(all(methods == set(cases) for methods in covered.values()), 'Incomplete device UI coverage')
    evidence.extend(verify_baseline(repo, source, manifest['baseline'], get, logs, repository))
    return {'source': source, 'tree': tree, 'native_run': manifest['missingNativeRun'],
            'baseline_run': manifest['baseline']['run'], 'jobs': evidence,
            'verification': 'unchanged-product-and-test-inputs-four-ui-partitions',
            'uiMethodsPerDevice': len(cases), 'appMethodsPerDevice': app_count,
            'evidenceManifestSha256': digest(json.dumps(manifest, sort_keys=True).encode())}


def verify_baseline(repo, source, baseline, get, logs, repository=None, only_kind=None):
    repository = repository or GitRepository()
    require(only_kind in (None, 'server', 'web'), 'Invalid baseline selection')
    assert_source(repository, get, source)
    evidence = []
    assert_source(repository, get, baseline['source'])
    require(fingerprint(repository.snapshot(source), 'baseline') == fingerprint(repository.snapshot(baseline['source']), 'baseline'),
            'Server, web or baseline inputs changed')
    run = get(f"actions/runs/{baseline['run']}")
    require(run['repository']['full_name'] == run['head_repository']['full_name'] == repo
            and run['status'] == 'completed' and run['conclusion'] == 'success'
            and run['head_sha'] == baseline['source'] and run['path'].split('@')[0] == '.github/workflows/release-baseline.yml',
            'Baseline did not pass on declared inputs')
    jobs = get(f"actions/runs/{baseline['run']}/jobs?per_page=100")['jobs']
    require(len(jobs) == 2 and {j['name'] for j in jobs} == {'server', 'web'}, 'Incomplete baseline job set')
    for job in jobs:
        require(job['status'] == 'completed' and job['conclusion'] == 'success', 'Baseline job failed')
        if only_kind is not None and job['name'] != only_kind:
            continue
        log = canonical(logs(job['id']))
        require(digest(log.encode()) == baseline['jobLogs'][str(job['id'])], 'Baseline log digest differs')
        checkouts = re.findall(r'(?m)^\S+Z ([0-9a-f]{40})\s*$', log)
        require(checkouts and get('git/commits/' + checkouts[0])['tree']['sha'] == get('git/commits/' + baseline['source'])['tree']['sha'],
                'Unexpected baseline checkout')
        if job['name'] == 'server':
            count = re.search(r'Ran (\d+) tests', log)
            require(count and int(count[1]) >= 802 and 'MP3/AAC/FLAC encode, probe, decode passed' in log
                    and '503/401/200/404/429 and rotation/revocation passed' in log, 'Incomplete server/audio/auth baseline')
        else:
            count = re.search(r'# tests (\d+)', log)
            require(count and int(count[1]) >= 193 and '# fail 0' in log, 'Incomplete web baseline')
        evidence.append({'job': job['id'], 'name': job['name'], 'checkout': checkouts[0], 'conclusion': 'success'})
    return evidence


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--source', required=True)
    parser.add_argument('--manifest')
    parser.add_argument('--native-run', type=int)
    parser.add_argument('--baseline-manifest')
    parser.add_argument('--baseline-kind', choices=('server', 'web'))
    parser.add_argument('--baseline-run', type=int, required=True)
    parser.add_argument('--build-number', type=int)
    parser.add_argument('--app-version')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    require(re.fullmatch('[0-9a-f]{40}', args.source or ''), 'Expected full source SHA')
    def api(path):
        command = ['gh', 'api', f'repos/{args.repo}/{path}']
        try:
            return subprocess.check_output(command, stderr=subprocess.PIPE)
        except subprocess.CalledProcessError as error:
            if path.endswith('/logs') and b'--allow-escape-sequences' in (error.stderr or b''):
                return subprocess.check_output(command + ['--allow-escape-sequences'], stderr=subprocess.PIPE)
            raise
    def get(path):
        return json.loads(api(path))
    read_log = lambda job: api(f'actions/jobs/{job}/logs').decode()
    if args.baseline_manifest:
        require(args.baseline_manifest in (BASELINE_MANIFEST_PATH, PARTITIONED_BASELINE_PATH) and args.baseline_kind, 'Unexpected baseline evidence selection')
        repository = GitRepository()
        require(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repository.root, text=True).strip() == args.source,
                'Baseline check checkout differs from tested source')
        manifest = json.loads(blob(get, args.source, args.baseline_manifest))
        expected_build = 89 if args.baseline_manifest == PARTITIONED_BASELINE_PATH else 88
        require(manifest.get('schema') == 1 and manifest.get('version') == '0.4.1' and manifest.get('build') == expected_build
                and manifest['baseline']['run'] == args.baseline_run, 'Unexpected baseline manifest')
        jobs = verify_baseline(args.repo, args.source, manifest['baseline'], get, read_log, repository, args.baseline_kind)
        result = {'source': args.source, 'tree': repository.tree(args.source), 'baseline_run': args.baseline_run,
                  'verification': 'unchanged-baseline-inputs', 'jobs': jobs}
    else:
        require(args.manifest in (MANIFEST_PATH, PARTITIONED_MANIFEST_PATH) and args.native_run is not None, 'Unexpected committed evidence path')
        subprocess.run(['git', 'merge-base', '--is-ancestor', args.source, 'origin/main'], cwd=GitRepository().root, check=True)
        manifest = json.loads(blob(get, args.source, args.manifest))
        require((args.manifest == PARTITIONED_MANIFEST_PATH) == (manifest.get('schema') in (4, 5)), 'Manifest path/schema mismatch')
        if manifest.get('schema') in (4, 5):
            require(args.build_number == manifest['build'] and args.app_version == manifest['version'],
                    'Requested release differs from committed qualification')
        require(manifest['missingNativeRun'] == args.native_run and manifest['baseline']['run'] == args.baseline_run, 'Workflow inputs differ from manifest')
        result = verify(args.repo, args.source, manifest, get, read_log,
                        lambda artifact: api(f'actions/artifacts/{artifact}/zip'))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
