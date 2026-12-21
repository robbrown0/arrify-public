#!/usr/bin/env python3
"""Verify complete existing CI results against the exact source to archive."""
import argparse
import json
from pathlib import Path
import re
import subprocess


class QualificationError(RuntimeError):
    pass


EXPECTED_IPHONE_UI_SKIPS = frozenset({
    'LaunchTests/testTabletNewSearchLeavesPreviousDetail',
    'LaunchTests/testTabletSearchKeepsHeaderAndPlayerVisible',
    'LaunchTests/testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation',
})


def require(condition, message):
    if not condition:
        raise QualificationError(message)


def github_api(repo, path):
    command = ['gh', 'api', f'repos/{repo}/{path}']
    try:
        return subprocess.check_output(command, text=True, stderr=subprocess.PIPE)
    except subprocess.CalledProcessError as error:
        # Newer gh versions reject raw ANSI log bytes by default. They are
        # captured for parsing here, never rendered to the user's terminal.
        if path.endswith('/logs') and '--allow-escape-sequences' in (error.stderr or ''):
            return subprocess.check_output(command + ['--allow-escape-sequences'], text=True, stderr=subprocess.PIPE)
        raise


def core_test_count(log):
    # Match the named suite's own adjacent summary, not a coincidental count
    # elsewhere in swift test or the later iPhone/iPad app test invocation.
    prefix = r'(?:\S+Z[ \t]+)?[ \t]*'
    suite = prefix + r"Test Suite 'ArrifyCoreTests\.xctest' (passed|failed) at [^\r\n]+"
    completions = re.findall(r'(?m)^' + suite + r'\r?$', log)
    results = re.findall(
        r'(?m)^' + suite + r'\r?\n' + prefix
        + r'Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures \((\d+) unexpected\)', log)
    require(results and len(results) == len(completions), 'Missing complete ArrifyCore suite summary')
    counts = []
    for status, total, skipped, failed, unexpected in results:
        require(status == 'passed' and int(total) >= 91
                and int(skipped or 0) == int(failed) == int(unexpected) == 0,
                'Incomplete or failed ArrifyCore regression coverage')
        counts.append(int(total))
    return min(counts)


def verify(repo, source, native_run, baseline_run, get, logs):
    require(re.fullmatch(r'[0-9a-f]{40}', source), 'Expected a full source SHA')
    tree = get(f'git/commits/{source}')['tree']['sha']
    evidence = []
    ui = {}
    ui_skips = {'iPhone': set(), 'iPad': set()}
    for run_id, workflow in [(native_run, 'ios-prototype.yml'), (baseline_run, 'release-baseline.yml')]:
        run = get(f'actions/runs/{int(run_id)}')
        require(run['status'] == 'completed' and run['conclusion'] == 'success', 'Qualification run has not passed')
        require(run['repository']['full_name'] == repo and run['head_repository']['full_name'] == repo, 'Unexpected qualification repository')
        require(run['path'].split('@')[0] == '.github/workflows/' + workflow, 'Unexpected qualification workflow')
        jobs = get(f'actions/runs/{int(run_id)}/jobs?per_page=100')['jobs']
        expected = {'server', 'web'} if workflow == 'release-baseline.yml' else {'apple-build'} | {
            f'qualify ({device}, {suite}, {shard})'
            for device in ('iPhone', 'iPad') for suite, shard in [('app', '0')] + [('ui', str(i)) for i in range(4)]
        }
        require(len(jobs) == len(expected) and {j['name'] for j in jobs} == expected, 'Incomplete full qualification job set')
        for job in jobs:
            require(job['status'] == 'completed' and job['conclusion'] == 'success', 'A qualification job has not passed')
            if job['name'] == 'apple-build':
                continue
            log = logs(job['id'])
            commits = re.findall(r'(?m)^\S+Z ([0-9a-f]{40})\s*$', log)
            require(commits, 'Missing checkout SHA in qualification log')
            require(get(f'git/commits/{commits[0]}')['tree']['sha'] == tree, 'Tested source tree differs from archive source')
            item = {'job': job['id'], 'name': job['name'], 'checkout': commits[0]}
            if job['name'].startswith('qualify'):
                counts = re.findall(r'Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures \((\d+) unexpected\)', log)
                # The workflow builds before simulator boot, then executes that
                # build. Require both real phase results; a legacy combined-test
                # banner or a later success cannot hide a failed phase.
                phases = re.findall(r'(?m)^(?:\S+Z[ \t]+)?[ \t]*\*\* TEST (BUILD|EXECUTE) (SUCCEEDED|FAILED) \*\*[ \t]*\r?$', log)
                require(counts and {phase for phase, status in phases if status == 'SUCCEEDED'} == {'BUILD', 'EXECUTE'}
                        and all(status == 'SUCCEEDED' for _, status in phases),
                        'Missing successful XCTest build and execution results')
                total, skipped, failed, unexpected = map(int, (counts[-1][0], counts[-1][1] or 0, counts[-1][2], counts[-1][3]))
                require(failed == unexpected == 0, 'XCTest failures remain')
                item.update(methods=total, skips=skipped)
                if ', app,' in job['name']:
                    require(total >= 190 and skipped == 0, 'Incomplete app regression coverage')
                    item['coreMethods'] = core_test_count(log)
                else:
                    device, shard = re.fullmatch(r'qualify \((iPhone|iPad), ui, ([0-3])\)', job['name']).groups()
                    audit = re.search(r'UI coverage verified: (\d+)/(\d+) methods in shard (\d+)/4', log)
                    require(audit and int(audit[1]) == total and int(audit[3]) == int(shard) + 1, 'Missing UI runtime coverage audit')
                    # Adding a test changes round-robin shard membership. Verify
                    # the permitted methods, not a count tied to an old layout.
                    skipped_cases = re.findall(
                        r"(?m)^(?:\S+Z[ \t]+)?[ \t]*Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' skipped \([0-9.]+ seconds\)\.\r?$", log)
                    methods = {suite + '/' + method for suite, method in skipped_cases}
                    started = {suite + '/' + method for suite, method in re.findall(
                        r"(?m)^(?:\S+Z[ \t]+)?[ \t]*Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' started\.\r?$", log)}
                    allowed = EXPECTED_IPHONE_UI_SKIPS if device == 'iPhone' else frozenset()
                    require(len(skipped_cases) == len(methods) == skipped and methods <= allowed and methods <= started,
                            'Unexpected or incomplete UI skip evidence')
                    require(not ui_skips[device] & methods, 'Duplicate UI skip across shards')
                    ui_skips[device].update(methods)
                    item['skippedMethods'] = sorted(methods)
                    ui[(device, shard)] = (total, int(audit[2]))
            elif job['name'] == 'server':
                server_count = re.search(r'Ran (\d+) tests', log)
                require(server_count and int(server_count[1]) >= 802 and 'MP3/AAC/FLAC encode, probe, decode passed' in log
                        and '503/401/200/404/429 and rotation/revocation passed' in log, 'Incomplete server/runtime/audio baseline')
            else:
                web_count = re.search(r'# tests (\d+)', log)
                partition_count = re.search(r'Ran (\d+) tests', log)
                require(web_count and int(web_count[1]) >= 193 and '# fail 0' in log
                        and partition_count and int(partition_count[1]) >= 5, 'Incomplete web/partition baseline')
            evidence.append(item)
    for device in ('iPhone', 'iPad'):
        parts = [ui[(device, str(index))] for index in range(4)]
        total = parts[0][1]
        require(total >= 45 and all(part[1] == total for part in parts)
                and sum(part[0] for part in parts) == total, 'UI partitions omit or duplicate coverage')
    require(ui_skips['iPhone'] == EXPECTED_IPHONE_UI_SKIPS and not ui_skips['iPad'],
            'Unexpected aggregate UI skips')
    return {'source': source, 'tree': tree, 'native_run': int(native_run), 'baseline_run': int(baseline_run), 'jobs': evidence}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--source', required=True)
    parser.add_argument('--native-run', required=True, type=int)
    parser.add_argument('--baseline-run', required=True, type=int)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    require(re.fullmatch(r'[0-9a-f]{40}', args.source), 'Expected a full source SHA')
    subprocess.run(['git', 'merge-base', '--is-ancestor', args.source, 'origin/main'], check=True)
    def api(path):
        return github_api(args.repo, path)
    result = verify(args.repo, args.source, args.native_run, args.baseline_run,
                    lambda path: json.loads(api(path)), lambda job: api(f'actions/jobs/{job}/logs'))
    require(subprocess.check_output(['git', 'rev-parse', args.source + '^{tree}'], text=True).strip() == result['tree'], 'Local archive tree differs')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
