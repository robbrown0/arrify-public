"""Release-89 proof for one reviewed offscreen-control test correction.

Retain the actual failed job and every unchanged successful case. Require the
corrected sign-in method freshly on both devices. No other failure is waived.
"""
import re
from types import SimpleNamespace

CASE = 'LaunchTests/testSignInIsAccessibleAndDoesNotAutoplay'
FILE = 'ios/UITests/LaunchTests.swift'
OLD = '619bf4e7013128400cd1bba0adbece66385c2edf6696f63e9dd698d7dea79943'
NEW = '1ddd5006bd3be4204977f276631e0a048801c0808d62635a7bb34c7b145f0d50'
PATTERN = r'^    @MainActor func testSignInIsAccessibleAndDoesNotAutoplay\(\) \{\n.*?^    \}'


def replacement_phone_admission(m, manifest, get):
    replacement = manifest.get('replacementPhoneRun')
    if replacement is None:
        return None
    m.require(type(replacement) is int and replacement > 0
              and replacement not in (manifest['missingNativeRun'], manifest['focusedNativeRun']),
              'Invalid independent missing-phone run')
    original = get('actions/jobs/159411558106')
    notes = get('check-runs/159411558106/annotations')
    m.require(original['run_id'] == manifest['missingNativeRun']
              and original['name'] == 'qualify (iPhone, ui, 0)'
              and original['status'] == 'completed' and original['conclusion'] == 'cancelled'
              and not original.get('runner_name') and not original.get('steps')
              and notes and all('The job was not acquired by Runner of type hosted even after multiple attempts'
                                in note.get('message', '') for note in notes),
              'Independent phone coverage requires the original zero-step allocation failure')
    return replacement


def replacement_focused_phone_admission(m, manifest, get, logs):
    replacement = manifest.get('replacementFocusedPhoneRun')
    if replacement is None:
        return None
    m.require(type(replacement) is int and replacement > 0
              and replacement not in (manifest['missingNativeRun'], manifest['focusedNativeRun'], manifest.get('replacementPhoneRun')),
              'Invalid independent corrected-phone run')
    original = get('actions/jobs/159450153572')
    steps = original.get('steps', [])
    m.require(original['run_id'] == manifest['focusedNativeRun']
              and original['name'] == 'qualify (iPhone, ui, all)'
              and original['status'] == 'completed' and original['conclusion'] == 'failure'
              and [s['name'] for s in steps if s['conclusion'] == 'failure'] == ['Require sustained stable host load before XCTest']
              and any(s['name'] == 'Qualify app and UI regressions' and s['conclusion'] == 'skipped' for s in steps)
              and all(s['conclusion'] in ('success', 'skipped', 'failure') for s in steps),
              'Independent corrected phone requires the original pre-XCTest host failure')
    log = m.canonical(logs(159450153572))
    m.require('Simulator host load did not settle before the bounded XCTest admission deadline' in log
              and not re.search(r'Test Case .* started\.', log) and '** TEST EXECUTE' not in log,
              'Independent corrected phone cannot replace an executed or unknown test failure')
    return replacement


def ui_inputs(m, repository, source, selected):
    rows = dict(repository.snapshot(source))
    text = repository.read(source, FILE).decode()
    matches = list(re.finditer(PATTERN, text, re.M | re.S))
    m.require(len(matches) == 1, 'Missing unique reviewed sign-in method')
    body = matches[0]
    actual = m.digest(body[0].encode())
    m.require(actual in (OLD, NEW), 'Unreviewed sign-in method change')
    if CASE in selected:
        m.require(actual == NEW, 'Corrected sign-in case requires fresh corrected source')
    else:
        normalized = text[:body.start()] + '<separately-qualified-sign-in-method>' + text[body.end():]
        mode, kind, _ = rows[FILE]
        rows[FILE] = (mode, kind, m.digest(normalized.encode()))
    return m.fingerprint(rows, 'ui')


def failed_case_fragment(m, log, full, kept, expected_skips):
    log = re.sub(r'\x1b\[[0-9;]*m', '', log)
    phases = re.findall(r'(?m)^(?:\S+Z\s+)?\s*\*\* TEST (BUILD|EXECUTE) (SUCCEEDED|FAILED) \*\*\s*$', log)
    m.require(phases == [('BUILD', 'SUCCEEDED'), ('EXECUTE', 'FAILED')], 'Unexpected failed case phases')
    rows = [(a + '/' + b, state) for a, b, state in re.findall(
        r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' (passed|skipped|failed) \(", log)]
    starts = [a + '/' + b for a, b in re.findall(
        r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' started\.", log)]
    m.require(len(starts) == len(set(starts)) == len(full) and set(starts) == set(full), 'Incomplete failed-job starts')
    m.require(len(rows) == len({n for n, _ in rows}) == len(full) and {n for n, _ in rows} == set(full),
              'Incomplete failed-job terminal cases')
    failed = {n for n, state in rows if state == 'failed'}
    skipped = {n for n, state in rows if state == 'skipped'}
    m.require(failed == {CASE} and skipped == set(expected_skips)
              and {n for n, state in rows if state in ('passed', 'skipped')} == set(kept), 'Unresolved failed or skipped UI case')
    counts = re.findall(r'Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures? \((\d+) unexpected\)', log)
    m.require(counts and tuple(int(v or 0) for v in counts[-1]) == (len(full), len(skipped), 1, 0),
              'Incomplete failed-job final summary')
    for line in log.splitlines():
        if re.search(r':\d+(?::\d+)?: error:', line):
            match = re.search(r"error: -\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]", line)
            m.require(match and match[1] + '/' + match[2] == CASE, 'Unclassified build or test error')
    return skipped


def inspect_ui(m, repo, archive, entry, repository, get, logs, cases):
    source = entry['source']
    m.assert_source(repository, get, source)
    focus = entry.get('part') == 'sign-in'
    full = [CASE] if focus else cases[entry['part']::4]
    kept = entry.get('selectedCases', full)
    m.require(kept and len(kept) == len(set(kept)) and set(kept) <= set(full), 'Invalid retained UI case selection')
    m.require(ui_inputs(m, repository, source, kept) == ui_inputs(m, repository, archive, kept),
              'Product, helper or unchanged UI test inputs changed')
    run = get(f"actions/runs/{entry['run']}")
    workflow = '.github/workflows/ios-prototype.yml'
    m.require(run['status'] == 'completed' and run['head_sha'] == entry['workflowHead']
              and run['path'].split('@')[0] == entry['workflow'] == workflow
              and run['repository']['full_name'] == run['head_repository']['full_name'] == repo, 'Unexpected case evidence workflow')
    m.require(m.digest(m.blob(get, entry['workflowHead'], workflow)) == entry['workflowSha256'], 'Case workflow digest changed')
    job = get(f"actions/jobs/{entry['job']}")
    expected_name = f"qualify ({entry['device']}, ui, {'all' if focus else entry['part']})"
    conclusion = entry.get('jobConclusion', 'success')
    metadata_failure = entry.get('nonTestFailure') == 'missing-simulator-siri-metadata'
    m.require('nonTestFailure' not in entry or metadata_failure, 'Unreviewed non-test failure classification')
    m.require(entry['jobName'] == job['name'] == expected_name and job['run_id'] == entry['run']
              and job['status'] == 'completed' and job['conclusion'] == conclusion, 'Case evidence job differs')
    if metadata_failure:
        m.require(not focus and source == '0d5349cb7f40d64d65d91a68fc7e0e83a5a979e9'
                  and conclusion == 'failure' and 'excludedFailures' not in entry,
                  'Unreviewed simulator metadata failure')
        m.require([s['name'] for s in job['steps'] if s['conclusion'] == 'failure'] == ['Verify packaged Siri shortcuts and voice assets']
                  and any(s.get('name') == 'Qualify app and UI regressions' and s['conclusion'] == 'success' for s in job['steps'])
                  and all(s['conclusion'] in ('success', 'skipped', 'failure') for s in job['steps']),
                  'Simulator metadata failure hides another failed stage')
    elif conclusion == 'failure':
        m.require(not focus and entry['device'] == 'iPhone' and CASE in full
                  and entry.get('excludedFailures') == [CASE] and set(kept) == set(full) - {CASE},
                  'Unreviewed failed-job reuse')
        m.require([s['name'] for s in job['steps'] if s['conclusion'] == 'failure'] == ['Qualify app and UI regressions']
                  and all(s['conclusion'] in ('success', 'skipped', 'failure') for s in job['steps']), 'Another failed job stage remains')
    else:
        m.require(conclusion == 'success' and all(s['conclusion'] in ('success', 'skipped') for s in job['steps']),
                  'Case job has not passed')
        if focus:
            passed = {s.get('name') for s in job['steps'] if s['conclusion'] == 'success'}
            m.require({'Verify Siri metadata before simulator tests',
                       'Verify packaged Siri shortcuts and voice assets'} <= passed,
                      'Corrected case requires both actual simulator metadata checks')
    log = m.canonical(logs(entry['job']))
    m.require(m.digest(log.encode()) == entry['jobLogSha256'], 'Case log digest differs')
    checkouts = re.findall(r'(?m)^\S+Z ([0-9a-f]{40})\s*$', log)
    m.require(checkouts and get('git/commits/' + checkouts[0])['tree']['sha'] == get('git/commits/' + source)['tree']['sha']
              and 'Xcode_27.1.app' in log, 'Case source checkout or toolchain differs')
    expected_skips = m.PHONE_SKIPS & set(full) if entry['device'] == 'iPhone' else set()
    if metadata_failure:
        m.require('warning: Metadata extraction skipped, no AppIntents.framework dependency found' in log
                  and re.search(r"FileNotFoundError: .*Arrify\.app/Metadata\.appintents/extract\.actionsdata", log),
                  'Missing reviewed metadata extraction failure')
        skipped = m.test_result(log, len(full), len(expected_skips), cases=full)
        m.require(skipped == expected_skips and set(kept) == (set(full) - {CASE} if CASE in full else set(full)),
                  'Metadata failure hides missing or failed UI cases')
        m.require(f"UI coverage verified: {len(full)}/{len(cases)} methods in shard {entry['part'] + 1}/4" in log,
                  'Missing original UI audit before metadata failure')
    elif conclusion == 'failure':
        skipped = failed_case_fragment(m, log, full, kept, expected_skips)
    else:
        skipped = m.test_result(log, len(full), len(expected_skips), cases=full)
        m.require(skipped == expected_skips, 'Unexpected UI skips')
        if not focus:
            m.require(f"UI coverage verified: {len(full)}/{len(cases)} methods in shard {entry['part'] + 1}/4" in log,
                      'Missing complete original UI audit')
    if not focus and 'selectedCases' in entry and not metadata_failure:
        m.require(CASE in full and set(kept) == set(full) - {CASE}, 'Only the freshly replaced sign-in case may be excluded')
    item = dict(job=entry['job'], name=expected_name, checkout=checkouts[0], conclusion=conclusion,
                run=entry['run'], containerConclusion=run['conclusion'], logSha256=entry['jobLogSha256'],
                methods=len(kept), skips=len(skipped), skippedMethods=sorted(skipped))
    if 'selectedCases' in entry:
        item['selectedCases'] = sorted(kept)
        if conclusion == 'failure' and not metadata_failure: item['excludedFailures'] = [CASE]
    if metadata_failure:
        item['selectedCases'] = sorted(kept)
        item['failedChecks'] = ['simulator-siri-metadata-extraction']
    return item, set(kept)


def verify(helpers, repo, source, manifest, get, logs, download, repository):
    m = SimpleNamespace(**helpers)
    tree = m.assert_source(repository, get, source)
    m.require(manifest.get('schema') == 5 and manifest.get('build') == 89 and manifest.get('version') == '0.4.1',
              'Unexpected corrected-case release manifest')
    cases = m.inventory(repository, source, 'ios/UITests', qualified=True)
    m.require(CASE in cases, 'Corrected case missing from release inventory')
    correction_part = cases.index(CASE) % 4
    app_count = len(m.inventory(repository, source, 'ios/AppTests'))
    core_count = len(m.inventory(repository, source, 'ios/Tests'))
    entries = manifest['native']
    replacement_phone = replacement_phone_admission(m, manifest, get)
    replacement_focus = replacement_focused_phone_admission(m, manifest, get, logs)
    roles = [(e['device'], e['kind'], e.get('part')) for e in entries]
    expected = {(d, 'app', None) for d in ('iPhone', 'iPad')} | {
        (d, 'ui', p) for d in ('iPhone', 'iPad') for p in (*range(4), 'sign-in')}
    m.require(len(roles) == len(set(roles)) == 12 and set(roles) == expected
              and len({e['job'] for e in entries}) == 12, 'Missing or duplicate corrected-case evidence roles')
    covered = {'iPhone': set(), 'iPad': set()}
    evidence = []
    for e in entries:
        m.require(e['workflow'] == '.github/workflows/ios-prototype.yml' and 'fragments' not in e and 'artifact' not in e,
                  'Unexpected corrected-case workflow or artifact')
        if e['kind'] == 'app':
            m.require(e.get('appExecution') == 'all-app-with-recovery-ui' and 'selectedCases' not in e
                      and 'jobConclusion' not in e, 'Incomplete retained app role')
            item, methods = m.inspect_job(repo, source, e, repository, get, logs, download, cases,
                                          app_count, core_count, ui_parts=4, strict_app=True)
        else:
            focus = e['part'] == 'sign-in'
            expected_run = (replacement_focus if focus and replacement_focus and e['device'] == 'iPhone' else
                            manifest['focusedNativeRun'] if focus else replacement_phone
                            if replacement_phone and e['device'] == 'iPhone' and e['part'] == 0
                            else manifest['missingNativeRun'])
            m.require(e['run'] == expected_run, 'Case run differs from manifest')
            if not focus and e['part'] == correction_part:
                m.require(set(e.get('selectedCases', [])) == set(cases[correction_part::4]) - {CASE},
                          'Old sign-in case must be replaced by the fresh corrected execution')
            else:
                m.require(('selectedCases' not in e and 'jobConclusion' not in e and 'excludedFailures' not in e)
                          or not focus and e.get('nonTestFailure') == 'missing-simulator-siri-metadata'
                          and e.get('jobConclusion') == 'failure' and 'excludedFailures' not in e,
                          'Unreviewed case exception')
            item, methods = inspect_ui(m, repo, source, e, repository, get, logs, cases)
        m.require(not covered[e['device']] & methods, 'Duplicate corrected-case coverage')
        covered[e['device']].update(methods)
        evidence.append(item)
    m.require(all(c == set(cases) for c in covered.values()), 'Incomplete corrected-case device UI coverage')
    evidence.extend(m.verify_baseline(repo, source, manifest['baseline'], get, logs, repository))
    return dict(source=source, tree=tree, native_run=manifest['missingNativeRun'], baseline_run=manifest['baseline']['run'],
                jobs=evidence, verification='unchanged-cases-plus-fresh-reviewed-sign-in-correction',
                uiMethodsPerDevice=len(cases), appMethodsPerDevice=app_count,
                evidenceManifestSha256=m.digest(__import__('json').dumps(manifest, sort_keys=True).encode()))
