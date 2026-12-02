# Local performance diagnostics

Arrify uses the iOS/iPadOS 27 `MetricManager` asynchronous report streams and
`StateReporting` behind OS availability checks. iOS/iPadOS 18–26 retains the
supported `MXMetricManagerSubscriber` path. It does not subscribe to both APIs on
the same OS. No extra background task, audio activation or network upload is
created for MetricKit.

Reports are **not a live feed**. Apple chooses delivery and sampling. Daily metrics
cover their original collection interval; crashes, hangs and resource exceptions
may arrive later than the user-visible failure. Reports retain collection start,
collection end and receipt timestamps. Current playback state is never attached
to a delayed report. On 27+, the app reports only four closed state domains:

- Mode: idle, local music, local audiobook, remote controller.
- Phase: idle, preparing, playing, paused, recovering.
- Visibility: foreground or background.
- Route: none, local or AirPlay, without receiver names or addresses.

MetricKit's event state labels provide system-attributed context on 27+. Older
systems retain a bounded coarse transition timeline; time correlation with that
timeline is supporting evidence, **not proof** of the state of a past crash.
MetricKit sampling can omit reports and a missing report does not prove no failure.

## Stored data and export

The performance archive admits only fixed diagnostic kinds, timestamps,
allowlisted finite numeric measurements, allowlisted state labels, and at most 64
binary UUID/offset pairs per stack. Binary UUIDs are build/symbolication IDs, not
account/device IDs. Match them to the release's retained dSYMs when investigating.
Raw stack JSON, binary names/paths, exception descriptions, region, media metadata,
account identifiers, tokens, URLs and audio are never written to this archive.

The archive is limited to seven days from receipt, 256 records and 256 KB. Files
are excluded from backup and use protection until first device unlock. Reading or
exporting revalidates stored fields and prunes expired records. The existing event
log has its own 256 KB bound and seven-day retention; both new writes and previous
on-disk exports pass a fixed vocabulary sanitizer. This prevents a future caller
from accidentally exporting an interpolated URL or error description.

Settings → Playback diagnostics prepares an explicit local report containing the
sanitized event log, performance summaries and the remote-control ring described below. Sharing is user initiated. There
is no automatic upload, collection endpoint or third-party analytics SDK. A shared
export can be up to approximately 528 KB in addition to the two bounded archives.
Delete diagnostics removes these local archives and the prepared export; normal
basic collection resumes for subsequent events. Account deletion also clears them.

Verbose playback/UI recording, raw route capture and the two-second foreground
responsiveness probe are available only in DEBUG development builds and require
explicit opt-in. TestFlight Release builds do not expose those captures. Basic
command/recovery timing and sanitized MetricKit summaries remain available to beta
testers. The route capture's internal-only UI explicitly remains separate from the
sanitized general export.

## Remote-control diagnostics

App and remote extension share one separate Keychain item in the existing scoped
remote-control access group. No entitlement or credential scope is added. The ring
contains at most 64 events, 16 KB and seven days of history: fixed event names,
whole-second timestamps and optional latency buckets (<250 ms, <1 s, <3 s, <10 s,
or ≥10 s). It records command start/completion/failure, proof failures, request
failures/rejections, authorization rejection, token changes and actual verification
expiry or local session removal. It never records token values, errors, commands, media IDs, account IDs,
network addresses or content. Healthy status reads do not generate events.

Writes run on a bounded utility queue and do not delay commands. This is best-effort
observability: cross-process updates can lose concurrent events and storage failure
drops data. It is never an authorization or command receipt ledger. The exact item
is sanitized again on export and deleted by diagnostic/account deletion. Retention
is pruned on writes and export; no timer wakes a suspended app just to prune.
APNs delivery failures are server-side evidence, not inferred from a client token
change or absence of a push. Physical suspension tests must verify shared Keychain
access in both signed targets and assess the overhead of failure bursts.

## Verification

`PerformanceDiagnosticTests` covers forbidden strings/fields, nonfinite and
out-of-range numbers, invalid times, expired data, receipt versus collection time,
archive size/count bounds, malicious persisted values, and legacy stack parsing
limits. Existing hosted `PlaybackDiagnosticsTests` retain rotation, recreation,
foreground hang capture and generated local playback assertions. The rotation
fixture uses a supported fixed event instead of a synthetic arbitrary event name.

Native SDK compile and hosted tests are required. Real MetricKit delivery cannot
be established by Linux tests or simulator playback. On physical iPhone and iPad,
verify Xcode's simulated MetricKit payload handling, sanitized export contents,
background/foreground and route transitions, then actual delayed reports after
normal usage. Deliberate crash/hang/memory-limit tests belong to an isolated
internal build, never a production listening session. Confirm other apps' audio
is unaffected and no background polling appears in an energy trace.

## Apple references

- [Monitoring app performance with MetricKit](https://developer.apple.com/documentation/metrickit/monitoring-app-performance-with-metrickit)
- [Analyzing app performance with MetricKit](https://developer.apple.com/documentation/metrickit/analyzing-app-performance-with-metrickit)
- [StateReporter](https://developer.apple.com/documentation/statereporting/statereporter)
- [iOS and iPadOS 27 release notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)

The implementation uses `hitchTime`-independent CPU/memory summaries; it does not
reference the removed `scrollHitchTime` APIs described in the 27 release notes.
