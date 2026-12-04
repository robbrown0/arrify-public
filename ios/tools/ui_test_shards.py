#!/usr/bin/env python3
"""Partition every XCTest UI method and audit the methods that actually ran."""
import argparse
import json
import math
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
from ui_test_results import audit_results

TIMINGS = Path(__file__).with_name('ui_test_durations.json')


def load_weights(path: Path = TIMINGS) -> dict[str, float]:
    values = json.loads(path.read_text())
    if (not isinstance(values, dict) or any(not re.fullmatch(r'\w+/test\w+', name)
            or type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds <= 0
            for name, seconds in values.items())):
        raise ValueError('UI timing estimates must be positive finite seconds by method')
    return values


def discover(root: Path) -> list[str]:
    tests = []
    for path in sorted(root.rglob("*.swift")):
        source = path.read_text()
        declared = re.findall(r"\bfunc\s+(test\w+)\s*\(", source)
        if not declared:
            continue
        classes = re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", source)
        methods = re.findall(r"(?m)^\s*(?:@MainActor\s+)?(?:public\s+|internal\s+)?func\s+(test\w+)\s*\(", source)
        if len(classes) != 1 or sorted(methods) != sorted(declared):
            raise ValueError(f"Cannot safely discover every UI test in {path}")
        tests.extend(f"{classes[0]}/{method}" for method in methods)
    if not tests or len(tests) != len(set(tests)):
        raise ValueError("UI test discovery must be nonempty and unique")
    return sorted(tests)


def select(tests: list[str], shard: int, count: int, weights=None) -> list[str]:
    if not 0 <= shard < count or count > len(tests) or len(tests) != len(set(tests)):
        raise ValueError("Invalid or empty UI shard")
    if count == 2:
        return tests[shard::count]  # Preserve the historical layout for explicit callers.
    weights = load_weights() if weights is None else weights
    partitions, totals = [[] for _ in range(count)], [0.0] * count
    capacity = math.ceil(len(tests) / count)
    for name in sorted(tests, key=lambda name: (-weights.get(name, 120), name)):
        index = min((i for i in range(count) if len(partitions[i]) < capacity),
                    key=lambda i: (totals[i], len(partitions[i]), i))
        partitions[index].append(name)
        totals[index] += weights.get(name, 120)
    return sorted(partitions[shard])


def audit(log: str, expected: list[str]) -> None:
    observed = {f"{suite}/{method}" for suite, method in
                re.findall(r"-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]", log)}
    counts = re.findall(r"Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures?", log)
    if (observed != set(expected) or not counts or int(counts[-1][0]) != len(expected)
            or int(counts[-1][1]) != 0):
        raise ValueError(f"UI coverage mismatch: missing={sorted(set(expected)-observed)}, "
                         f"extra={sorted(observed-set(expected))}, expected_count={len(expected)}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1] / "UITests")
    parser.add_argument("--shard", type=int, required=True)
    parser.add_argument("--count", type=int, choices=(2, 4), default=4)
    parser.add_argument("--device", choices=("iPhone", "iPad"))
    parser.add_argument("--audit-log", type=Path)
    parser.add_argument("--receipt", type=Path)
    args = parser.parse_args()
    if args.receipt and (not args.audit_log or args.count != 4):
        parser.error('--receipt requires a four-shard runtime audit')
    tests = discover(args.root)
    shards = [select(tests, i, args.count) for i in range(args.count)]
    if sorted(test for part in shards for test in part) != tests:
        raise ValueError("UI partition omitted or duplicated a test")
    selected = select(tests, args.shard, args.count)
    if args.audit_log:
        log = args.audit_log.read_text(errors="replace")
        if args.count == 4:
            skipped = audit_results(log, selected, args.device)
            receipt = dict(version=1, device=args.device, shard=args.shard, count=args.count,
                           inventory=tests, selected=selected, skipped=skipped)
            if args.receipt:
                args.receipt.write_text(json.dumps(receipt, sort_keys=True, indent=2) + '\n')
            print('UI shard receipt: ' + json.dumps(receipt, sort_keys=True))
        else:
            audit(log, selected)
        print(f"UI coverage verified: {len(selected)}/{len(tests)} methods in shard {args.shard+1}/{args.count}")
    else:
        for test in selected:
            print("-only-testing:ArrifyUITests/" + test)


if __name__ == "__main__":
    main()
