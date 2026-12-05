# Parallel UI qualification

Full `ios-prototype.yml` qualification runs one app/core job and four independent
UI jobs for each of iPhone and iPad, followed by the aggregate `apple-build` gate.
Every discovered UI test runs exactly once per device. The app/core/device-build
checks, timeouts, expected device skips and all assertions remain unchanged.
Feature-targeted workflow inputs still use the `all` shard. The device-only
`ipad_only` input retains a full iPad matrix. Neither subset can qualify a release.

`tools/testflight_qualification.py` accepts either the complete historical seven-job
layout (two UI shards/device) or the complete eleven-job layout (four UI shards/device).
It retains the old two-shard checks so current main can verify an older source.
A missing four-shard job cannot be accepted as a historical run: every audit must
agree with its exact job layout. Both layouts still require the full server/web
baseline, passing app/core suites, identical checked-out source trees and UI coverage.

## Deterministic selection

`ios/tools/ui_test_shards.py` discovers the source methods on every invocation.
For four shards it sorts by descending estimated seconds, then method identity,
and assigns each case to the lightest shard, breaking ties by method count and
shard index. A shard holds at most `ceil(discovered_count / 4)` methods. Output
within a shard is sorted by method identity. Both devices use the same selection.
New methods automatically receive a conservative 120-second estimate until measured;
they are never omitted because their names are absent from the timing manifest.
Removed methods' historical weights do not affect the active partition.
Explicit `--count 2` retains the historical sorted alternating selection.

The timing manifest contains method IDs and estimated seconds only. The initial
47 measured weights are the ceiling of the maximum **passed case** duration from
three complete successful UI job logs: iPhone shard 0 and iPad shard 1 at source
`41951f709fce12bf95995181ae66f2f7f1eedac1` (native run 47323853480), and iPhone shard 1
at source `72b71a559b224095f150b60baf8b40b529ac1674` (native run 47300834715).
No failed/partial case or skipped-case duration is used. The tablet search case
has no passed observation in those inputs and uses the 120-second fallback.
These timing samples estimate scheduling cost; they do not qualify a different source
or prove that an individual hanging test is fixed. Review updates to the small
manifest with their successful-case provenance; do not ingest live/private logs in CI.

Current 48-method estimates (the same weights applied to either device):

| Shard | Methods | Estimated seconds | Estimated minutes |
| --- | --- | --- | --- |
| 0 | 12 | 981 | 16.4 |
| 1 | 12 | 997 | 16.6 |
| 2 | 12 | 950 | 15.8 |
| 3 | 12 | 934 | 15.6 |

The old two-way split estimates 2,185/1,677 seconds (36.4/28.0 minutes). These are case
runtime estimates, excluding checkout, build, simulator boot and hosted runner queues.
Four UI shards reduce the longest estimated test workload to 997 seconds, but add four
Mac jobs per full run (ten rather than six). Each performs its own cold build/startup.
Limited runner capacity can serialize those jobs and reduce or erase wall-time gains;
no end-to-end speedup or individual-test hang fix is claimed. Measure full-run elapsed
time and queue/startup overhead after the reviewed CI change is actually exercised.
For example, isolated diagnostic run 47336694970 on the same application source
spent 524.7 seconds between `xcodebuild` start and its first test, versus 191.8 seconds
executing three unchanged test iterations. This single observation includes build
and test bootstrap, not only compilation; more shards do not remove that overhead.

## Runtime proof and targeted reruns

Every new UI shard requires exactly one terminal `passed` or expected `skipped`
result per selected method. Started-only, missing, duplicate, failed-then-passed,
extra methods, inconsistent summaries and unexpected named skips fail the audit.
The only allowed iPhone skips are these existing iPad-only cases:

- `LaunchTests/testTabletNewSearchLeavesPreviousDetail`
- `LaunchTests/testTabletSearchKeepsHeaderAndPlayerVisible`
- `LaunchTests/testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation`

Each shard must skip exactly its intersection with this list; iPad allows no skips.
The audit emits a versioned receipt containing its device/index/count, full discovered
source inventory, selected identities and actual skipped identities. Release verification
rechecks terminal log results and requires disjoint selections with a complete union,
the same source inventory on both devices, and matching summary counts. It uses the
inventory emitted by each source-checked job, not whatever tests happen to exist in a
newer verifier checkout, preserving historical qualification compatibility.

`fail-fast: false` allows other shards to finish after a failure. Each job preserves
its selection, raw XCTest log, result bundle, exported attachments and successful
audit receipt independently. Artifact names include source SHA, device, suite, shard
and run attempt so a later rerun retains separate evidence. A failed audit does not
emit a success receipt. Existing 300/900-second UI execution allowances and the 60-minute
job timeout are unchanged. A long individual test can still fail its own allowance.

After inspecting the failure evidence, rerun only the specific failed job through
GitHub's job rerun operation when justified. Do not weaken assertions, ignore a
failed terminal result or replace full qualification with a targeted workflow.
Release verification still requires the final complete job set to succeed on the
same tested tree; earlier failed-attempt artifacts remain available for investigation.

Portable verification:

```sh
python3 -B -m unittest discover -s ios/tools -p test_ui_test_shards.py -v
python3 -B -m unittest tests.test_testflight_qualification -v
```

These checks cover selection growth/determinism/balance, terminal and named-skip audits,
legacy qualification compatibility and four-shard rejection cases. Native execution
of the new workflow remains required before using this new layout for a release.
