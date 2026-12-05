#!/usr/bin/env python3
"""Verify complete existing CI results against the exact source to archive."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess

# Release workers also load this file by absolute path from a private directory.
# Resolve its companion from this checkout in CLI, package and file-loaded modes.
_results_spec = importlib.util.spec_from_file_location(
    'arrify_ui_test_results', Path(__file__).resolve().with_name('ui_test_results.py'))
_results = importlib.util.module_from_spec(_results_spec)
_results_spec.loader.exec_module(_results)
METHOD, audit_results = _results.METHOD, _results.audit_results


class QualificationError(RuntimeError):
    pass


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


def ui_receipt(log, device, shard, total):
    rows = re.findall(r'(?m)^(?:\S+Z )?UI shard receipt: (\{[^\r\n]+\})\r?$', log)
    require(len(rows) == 1, 'Missing or duplicate four-shard UI receipt')
    try:
        value = json.loads(rows[0])
        require(type(value.get('version')) is int and value['version'] == 1
                and value.get('device') == device and type(value.get('shard')) is int
                and value['shard'] == shard and type(value.get('count')) is int
                and value['count'] == 4, 'Unexpected UI receipt identity')
        for key in ('inventory', 'selected', 'skipped'):
            names = value.get(key)
            require(isinstance(names, list) and all(isinstance(n, str) and METHOD.fullmatch(n) for n in names)
                    and names == sorted(set(names)), 'Invalid UI receipt method identities')
        require(len(value['inventory']) == total and set(value['selected']) <= set(value['inventory']),
                'UI receipt inventory differs from audit')
        skipped = audit_results(log, value['selected'], device)
        require(value['skipped'] == skipped, 'UI receipt skips differ from runtime')
    except (ValueError, TypeError, AttributeError) as error:
        raise QualificationError('Invalid four-shard UI runtime evidence: ' + str(error)) from error
    return value


def verify(repo, source, native_run, baseline_run, get, logs):
    require(re.fullmatch(r'[0-9a-f]{40}', source), 'Expected a full source SHA')
    tree = get(f'git/commits/{source}')['tree']['sha']
    evidence = []
    ui = {}
    receipts = {}
    ui_count = None
    for run_id, workflow in [(native_run, 'ios-prototype.yml'), (baseline_run, 'release-baseline.yml')]:
        run = get(f'actions/runs/{int(run_id)}')
        require(run['status'] == 'completed' and run['conclusion'] == 'success', 'Qualification run has not passed')
        require(run['repository']['full_name'] == repo and run['head_repository']['full_name'] == repo, 'Unexpected qualification repository')
        require(run['path'].split('@')[0] == '.github/workflows/' + workflow, 'Unexpected qualification workflow')
        jobs = get(f'actions/runs/{int(run_id)}/jobs?per_page=100')['jobs']
        expected = {'server', 'web'}
        if workflow == 'ios-prototype.yml':
            for count in (2, 4):
                candidate = {'apple-build'} | {f'qualify ({device}, app, 0)' for device in ('iPhone', 'iPad')} | {
                    f'qualify ({device}, ui, {shard})' for device in ('iPhone', 'iPad') for shard in range(count)}
                if len(jobs) == len(candidate) and {j['name'] for j in jobs} == candidate:
                    ui_count, expected = count, candidate
                    break
            require(ui_count is not None, 'Incomplete full qualification job set')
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
                require(counts and '** TEST SUCCEEDED **' in log, 'Missing successful XCTest result')
                total, skipped, failed, unexpected = map(int, (counts[-1][0], counts[-1][1] or 0, counts[-1][2], counts[-1][3]))
                require(failed == unexpected == 0, 'XCTest failures remain')
                item.update(methods=total, skips=skipped)
                if ', app,' in job['name']:
                    require(total >= 190 and skipped == 0, 'Incomplete app regression coverage')
                    item['coreMethods'] = core_test_count(log)
                else:
                    device, shard = re.fullmatch(r'qualify \((iPhone|iPad), ui, ([0-3])\)', job['name']).groups()
                    audit = re.search(r'UI coverage verified: (\d+)/(\d+) methods in shard (\d+)/(\d+)', log)
                    require(audit and int(audit[1]) == total and int(audit[3]) == int(shard) + 1
                            and int(audit[4]) == ui_count, 'Missing UI runtime coverage audit')
                    if ui_count == 2:
                        require(skipped == ((1 if shard == '0' else 2) if device == 'iPhone' else 0), 'Unexpected UI skips')
                    else:
                        receipts[(device, shard)] = ui_receipt(log, device, int(shard), int(audit[2]))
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
        parts = [ui[(device, str(shard))] for shard in range(ui_count)]
        require(all(part[1] == parts[0][1] for part in parts) and parts[0][1] >= 45
                and sum(part[0] for part in parts) == parts[0][1], 'UI partitions omit or duplicate coverage')
        if ui_count == 4:
            inventory = receipts[('iPhone', '0')]['inventory']
            selected = []
            for shard in range(ui_count):
                receipt = receipts[(device, str(shard))]
                require(receipt['inventory'] == inventory, 'UI shards disagree on discovered source inventory')
                selected.extend(receipt['selected'])
            require(sorted(selected) == inventory, 'UI shard identities omit or duplicate coverage')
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
