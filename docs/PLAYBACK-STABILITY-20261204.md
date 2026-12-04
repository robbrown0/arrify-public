# Playback stability investigation — 4 December 2026

**Candidate changes, not a shipped fix.** Baseline: `af13970168b55c7bce82f0640cdb82dd05258b0b`
(PR118). Build 62 is the last distribution established by the retained release
receipts; these changes have no allocated build number. See [current state](CURRENT-STATE.md).

## Evidence and limits

The newly supplied export covers `1796349944.918`–`1796351113.006`
(4 December 02:05:44–02:25:13 UTC; 3 December 21:05–21:25 EST).
It contains event records and coarse state transitions, **no crash reports**, and
an empty remote-control diagnostic array. It cannot establish a remote-session
crash cause. A subsequently shared Library link did not expose readable contents;
that file has not been inspected.

The requested crashes at `1796348810.012` and `1796349090.819` predate this export.
The original binary UUIDs, frame offsets, exception backtraces and process details
are absent from the available material. SIGABRT alone cannot identify an assertion,
Objective-C exception, concurrency trap, or originating process. The two crashes
remain separate unresolved incidents. Neither is claimed fixed or symbolicated.

Build 62's retained public Actions artifacts contain a size receipt and a qualified
source receipt, not symbols or an archive. The checked private repository had no
release assets or Actions artifacts. No exact archive/dSYM was found in the local
release evidence inspected. Rebuilding its source would not recover matching
symbols. Apple may have processed the symbols uploaded by the existing workflow;
its crash-feedback API is supported, but the live query could not run because the
operator's saved GitHub CLI authentication returned HTTP 401. An empty feedback
query, when available, would not prove that MetricKit captured no crashes.

## Findings and targeted changes

| Area | Evidence / conclusion | Candidate remediation |
| --- | --- | --- |
| End notifications | Original checks used track identity but did not require the notification's item to be the installed current item; an end task waiting on another command could outlive stop | Require exact current-item identity, reject an already completed playback key, cancel/fence end work by session and completion generation |
| Rapid selection | All selections waited on the same serializer; existing selection token only controlled UI | Check selection generation before a queued operation sends or applies a response; supersede unsent selections, preserve Next/Previous semantics and pause priority |
| Cached media lifetime | Recovery invalidated a local file even for an unclassified playback stall, while AVFoundation could still reference it | Bypass that cache instance for recovery; retain installed files through eviction/replacement; delete retired files after references are released; include them in the disk budget |
| Duplicate interruptions | A second begin notification replaced the pre-interruption resume intent with the already-paused state | Make begin idempotent for music and books; explicit pause and no-resume recommendations still win |
| Modern audio lifecycle | Apple recommends the iOS 27 deactivation/resumption model to avoid relying on a legacy end notification | Select modern lifecycle notifications on 27+, legacy interruption notifications on 18–26; only an interrupted local intent can consume a resume recommendation |
| Native remote lifecycle | MainActor code awaited update/primary/end and could reenter teardown | Serialize mutations, invalidate queued updates by generation, drain cleanup even if its caller was cancelled; fence restoration and older fallback callbacks |
| Background preparation | Reconciliation could acquire a preparation assertion while local playback permission was disabled | Acquire only for permitted, requested playback; keep existing preparation deadlines |
| Music-to-book handoff | Music prefetch could continue after the audiobook took over | Cancel predictive music network work and artwork prefetch while retaining completed files and the music queue |
| Offline music journal | Failed acknowledgements were retried by the watchdog every approximately three seconds and also by reconciliation | One in-flight journal sender, bounded exponential backoff with jitter after failure; successful acknowledgement and network restoration reset delay; retain exact idempotency IDs |
| Diagnostic phase | The log marked `playing` on item readiness, before progression | Distinguish local buffering/requested playback from confirmed progression; remote reported state remains separate |
| Crash evidence retention | Routine state records shared a FIFO with crash records; stacks were flattened | Keep thread/depth/parent attribution for modern reports, process category and numeric build/version; evict routine records first within the same seven-day/256-record/256-KB bounds |
| Error/network evidence | Many failures had only a numeric code; cache duration mixed transfer and scheduling | Allowlisted domains and one underlying error; anonymous command sequence, queue time, slow URLSession transaction timings/bytes, and network interface class; capture event time before the writer queue |
| Release symbols | Successful archives were ephemeral, including after later upload failure | Private archive checkpoint before export, exact exported UUID comparison before upload, persistent private release assets and a macOS symbolication workflow |
| Diagnostics sharing | User explicitly reports the iOS destination share sheet disappearing; its presenter lived in a conditional Form row | Keep presentation and a fixed report identity at screen scope, configure the activity controller once, prevent concurrent prepare/delete work; use iPad popover and compact modal adaptation |
| Receiver-label updates | Native remote update signature omitted the owner's output label | Include label changes so they do not wait for the periodic refresh; retain fresh verification before reading remote attributes |

These are source-level defects or hardening opportunities supported by code review.
Their presence is **not proof** that they caused the reported crashes or every long
startup. No readiness or progress timeout was increased. No cache corruption was
established, and no content checksum is claimed.
The share-sheet dismissal has not yet been reproduced on the user's device. Moving
its presenter out of a recyclable row is a targeted candidate fix, not a confirmed
explanation of the OS dismissal. No timer or scene callback dismisses the new sheet.
Accepted end notifications now log position/duration and recovery state **before**
recovery cancellation. That ordering matters when investigating whether completion
caused cancellation. Failed-item notifications retain sanitized underlying error
codes. The sanitizer now admits the existing remote connection-failure event,
which previously disappeared because its fixed event name was absent.

## Latest export timing analysis

| Observation | Samples / result |
| --- | --- |
| Cached local transition execution | 6 samples: 1–11 ms, median 2.5 ms |
| Cached transition to progress confirmation | 6 samples: 0.951–2.002 s, median about 1.089 s |
| Cached transition acknowledgement | One took 11.323 s while progress was confirmed after 0.971 s |
| Completed uncached navigation | 3 samples: 2.812, 5.551 and 9.131 s |
| Item-ready portion of those uncached starts | 811, 1,679 and 735 ms respectively |
| Last Previous operation | Item ready after 2,329 ms; no progress confirmation; recovery starts, then an audio interruption cancels it and the route becomes local |

At `1796350894.794`, the item was ready but navigation did not confirm progress
until `1796350900.810`. Readiness is not proof of audible playback. The later
interruption cancellation is consistent with honoring the system interruption;
it is not a demonstrated unexpected track advance.

The two starts for a 171,796,139-byte predictive download occur across navigation.
They may be cancelled/replaced prefetch work. Equal byte counts do not identify the
same asset. New cancellation categories help distinguish this without logging
track IDs. Download wall time is not measured link throughput. This small sample
does not support useful p95/p99 estimates or before/after improvement claims.
The 20–48-second starts and 1,406,354-ms command mentioned in the request are not
present in this export; their original sequences remain necessary for attribution.

## Checklist reconciliation

The subsequently supplied remediation checklist substantially restates the original
scope. It is a secondary summary from another chat, not a replacement for the
unavailable raw export. Its unchecked boxes do not mean existing implementations
or candidate fixes must be implemented again. The findings table distinguishes
source-supported changes from incidents whose causes remain unresolved.

Additional incident details retained for investigation, not independently verified:

| Checklist detail | Relationship to the original scope / evidence needed |
| --- | --- |
| Cached transition at `1796341374.065` followed by uncached recovery | Additional example within the cache/recovery audit; needs item identity, position and failure sequence |
| 20-second command at `1796340804` and 10.704-second command at `1796341412` | Additional command-latency examples; needs queue, request and lifecycle boundaries |
| Two failures before authentication refresh after inactivity | Covered by authentication/lifecycle audit; needs domains, response status and credential-generation ordering, without credential values |
| 10.795-second library loading | Additional interactive-loading measurement; needs its start/end and request sequence |
| Approximately 180-second retry intervals | Covered by network/retry audit; do not equate the configured 180-second cache resource timeout with a retry scheduler without evidence |
| Recurring remote audiobook disconnections | Specific example within remote-session/music-book isolation; needs original events and session generations |
| Stalls after progress confirmation and exhausted recovery | Explicit acceptance cases within the original playback audit; confirmation is not a guarantee of uninterrupted future playback |
| Complete downloadable exports without silent sharing truncation | File export already exists; distinguish intentional bounded retention from destination/chat truncation and the separately reported disappearing share sheet |
| Balanced UI shards and coverage audits | Explicit reinforcement of existing qualification requirements; preserve them |

The original constraints remain authoritative: same-account/network verification,
no remote-controller audio activation, no interference with other apps' audio,
bounded local diagnostics without automatic uploads, and no production deployment
or release publication by this investigation. The later share-sheet, selected
speaker-name and delayed volume reports also remain in scope.

Keep the original latency definitions: the 300-ms healthy target concerns command
acknowledgement, not a newly promised end-to-end selection/startup deadline. Measure
queue wait, acknowledgement, item readiness and confirmed progression separately.
Only adequate sample sets support percentile claims. Neither crash is closed by
source-level hardening or by successful tests without corresponding crash evidence.

## Architecture and remaining investigation

- Keep the local cached transition journal and asynchronous acknowledgement.
  Commands with ambiguous results retain existing idempotency rules; generic
  mutating commands are not replayed automatically.
- Existing book synchronization uses `AudiobookSyncGate`, durable checkpoints,
  acknowledgement sequence checks and retry scheduling. Frequent `newer-local`
  changes can mean local progress advanced during a request; they are not proof of
  overlapping writers. No book synchronization rewrite was justified.
- Music cache already deduplicates in-flight keys, verifies expected file size,
  and publishes a completed temporary file by move. Persistent book downloads
  have separate storage and progress semantics. Metadata/edition hashes are not
  audio-content integrity checks. Neither media decoding nor AirPlay compatibility
  is established by length checks alone.
- Ownership, same-account/network proof, 90-second verification expiry, scoped
  grants, APNs transport selection, local offline books and extension credential
  isolation remain unchanged. This original stability snapshot kept the native
  remote path gated at 27.2.1. The subsequent internal candidate adopts documented
  27.0 availability with guarded fallback; see [current compatibility status](../ios/REMOTE-COMPATIBILITY.md).
  Physical iPadOS 27.0.2 qualification remains pending.
- Modern audio lifecycle notifications were verified against Apple's current
  documentation and the retained Xcode 27.1 SDK headers: active/inactive/resumption
  APIs are available on iOS/iPadOS 27. The user authorized their adoption for the
  internal candidate. `AudioSessionLifecycleObservation` now selects exactly one
  interruption family. The existing passive activation-cache invalidator remains;
  it never issues playback commands. Modern active notifications update coarse
  diagnostics/output observation, without authorizing playback. App-requested
  deactivation is distinguished from system interruption; missing/unknown contexts
  cannot grant resume consent. Legacy handling remains for supported iOS 18–26.
  A resume recommendation consumes only an interrupted local intent. Explicit
  pause, receiver departure, sign-out, ownership change and mode handoff retain
  priority. Cached music resumes without waiting for reconciliation; offline book
  behavior and existing local-content network fallback are retained. Automatic
  book resume cannot create a replacement ownership lease. Explicit book resume
  can clear a missing recommendation only after successful activation, with a
  generation check against later pauses/interruptions. Existing audio activation
  still runs through the serialized worker; neither engine nor route picker nor
  volume control is replaced. Native and physical acceptance remain required.
- Repeated activation/preparation requests are now more observable and an inactive
  preparation assertion is avoided. Memory/CPU totals alone do not establish a
  leak. Instruments, long-duration observer/timer/retained-item measurements and
  on-device battery profiling have not been performed.
- The original track-end/recovery incidents and cached `-11800` incident need
  their item identity, position, underlying error and buffer/access-log evidence.
  AVPlayer access/error log attribution and full active-versus-suspended operation
  accounting remain incomplete; the new URLSession metrics do not measure every
  AVFoundation-managed media request.

## Infrastructure evidence

A read-only tunnel probe at investigation time returned all three replies,
44.8–56.3 ms RTT. The local WireGuard MTU was 1420 and the current peer handshake
was recent. Interface error counters were cumulative and cannot date an incident.
The retained journal records the earlier operator-requested tunnel restart; no
restart, firewall, MTU, proxy, deployment or routing change was made here.

The selected production container log window returned no access/error entries.
No VPS proxy request traces, historical TCP retransmission samples, storage latency
traces or controlled transfer measurements were available. These observations
cannot locate the original bottleneck. Collect synchronized proxy upstream timing,
backend timing, range-request results, interface counters and client task metrics
before changing infrastructure. Private endpoint-specific collection commands and
operator access blockers belong in the private handoff, not this repository.

## In-app controls and speaker names

The current code already uses `AVRoutePickerView` and `MPVolumeView` on both
phones and tablets. The current Apple documentation continues to describe these
public interfaces; no replacement in-app volume control was established by this
review. The newer Now Playing framework publishes app-supplied device metadata
and command handlers. Its `MediaDevice.name` does not discover an AirPlay receiver.
The reviewed iOS 27/27.2 release notes do not promise richer selected-speaker getters
or a fix for the reported delayed volume response. UIKit margin changes are not
proof of an audio-routing defect.

The name path is `AVAudioSession.currentRoute.outputs[].portName` →
`SystemPlaybackAudioSession.outputName` → `SelectedOutputNames.display` → local
`displayOutputName`. Selected nonempty names are preserved. Owner heartbeats carry
`output` through the server (bounded to 80 characters) to controller labels and
remote-session attributes. The newer remote-session update filter omitted changes
to that label; the candidate corrects that omission. Tests cover a name arriving
after the first route read, controller/owner name separation, generic fallback
replacement and preservation through an authorized server read.

This does **not** establish that iOS only returned a generic name in the user's
case. Capture the selected ports, local label and owner-published label on the
actual iPhone/iPad and receiver, before/during/after route negotiation. Existing
internal route diagnostics support explicit local capture; names/port IDs in that
separate capture are private and must not enter the sanitized playback export or
public issue. Other apps' presentation is not evidence of their API implementation;
no claim is made that they use private interfaces. The delayed Control Center icon
change is a useful observation, not a definitive cause of the volume problem.

## Review and validation

A second source review checked cancellation across awaits, pause priority, retired
file lifetime, generation checks, diagnostic sanitization, archive-before-upload
ordering, and UUID matching. It caught and corrected an optional file-URL mismatch,
a Swift error-summary redeclaration, cancellation-sensitive teardown, and stale
fallback restoration callbacks. A further review fenced stale selection errors,
stopped an orphaned watchdog loop, and allowed export architecture thinning while
requiring exact UUID identity for every distributed executable slice. The sharing
change was checked against Apple's activity-controller and presentation guidance.
The review also found that the new cache metrics delegate required explicit session
invalidation when its owning cache is released. The cache now owns and invalidates
that session, and an injected downloader no longer creates an unused session.
Pausing/resetting predictive work preserves the reusable session; its timeouts and
download policy are unchanged. The API transport already invalidates its sessions.
This is not a claim that the code is bug-free.

The modern lifecycle addition received a separate source review before native
validation. It corrected automatic audiobook takeover on a changed lease, repeated
inactive events racing explicit activation, and stale interruption state blocking
an explicit book resume. Twelve native regressions cover exclusive notification
families, malformed contexts, observer removal, consent without a legacy end,
backend-independent cached music resume, pause/route/ownership/mode changes, and
activation completing after cancellation. Apple's context objects are system-only;
unit tests exercise the normalized decisions and real notification registration,
not fabricated framework contexts. Real device delivery remains a hardware gate.

Local validation at drafting:

- Web regressions: 193 passed.
- Full server regressions: 911 passed in the isolated test container; hosted server
  and web baseline jobs also passed for the initial candidate source.
- Focused portable Swift tests: 16 passed (interruption intent, diagnostic privacy,
  retention/hierarchy and serialized remote operations).
- Python iOS tooling: 15 tests, 14 passed and one existing macOS-only certificate
  test skipped on Linux; all nine new retention/symbolication tests passed.
- Swift syntax parse of changed app sources passed; this is not SDK type checking.
- Full core suite cannot be certified on Linux: CryptoKit is unavailable, and a
  separate portability attempt encountered Linux XCTest's synchronous MainActor
  discovery cast failure in an existing test. Repository tests were not removed.
- Initial candidate iPhone/iPad app jobs passed (216 app tests per device); that run
  was superseded before UI completion. Sharing/label/lifetime follow-ups require exact-source
  qualification before release. A portable subset is not a
  substitute for native checks.

Added native regressions cover superseded selections, pause while a selection is
waiting, duplicate end notifications, inactive reconciliation assertions and
installed cache-file lifetime. The lost-ack regression retains its exactly-once
assertions and now allows the intentionally introduced bounded retry delay.
The sharing UI regression keeps the system destination sheet open while a real
fixture audiobook progresses and the device rotates; it does not send a report.
Existing network-loss, >60-second acknowledgement, cache truncation/deduplication,
owner transfer, recovery, offline book, authentication and command isolation tests
remain required. No production network impairment was applied. A controlled
lab/fixture matrix must additionally cover packet loss, low bandwidth, resets,
outages, cellular handoffs and suspension.

## Physical acceptance and release readiness

**Not release-ready until native qualification and required hardware checks pass.**
No new physical AirPlay, Bluetooth, CarPlay, older-OS, memory or energy tests were
performed. Previous user-reported CarPlay success remains historical evidence.

Use the candidate on an iPhone and iPad, recording build, OS and wall-clock times:

1. Cached/uncached starts; fast selections; Next/Previous; pause while a request is
   blocked; queue transition with >60-second backend acknowledgement delay.
2. Extended lock/suspension; calls/Siri/navigation; explicit pause during an
   interruption; AirPlay receiver/group changes; Bluetooth departure/return.
3. Pause book, stop car, unplug, return after a longer stop with XM playing,
   reconnect wired CarPlay and explicitly resume; confirm speaker takeover.
4. Owner/account changes, remote teardown/reconnect, Wi-Fi departure/return and
   other apps' audio. Controls must not activate audio on a remote controller.
5. Downloaded books offline, intentional backward seeks and reconnect progress;
   music prefetch stops during book playback and returns when appropriate.
6. Repeated cycles with memory/energy instruments; inspect sanitized logs and
   symbol retention before broader distribution.
7. Prepare diagnostics while music or a book plays, open sharing, wait and rotate,
   then choose Files or another destination. Confirm the chooser stays open and
   cancellation/reopening works on both iPhone and iPad. Physical result pending.
8. On iOS/iPadOS 27+, verify calls/Siri/navigation deliver modern deactivation and
   resume recommendations without duplicate legacy processing; distinguish app
   deactivation and system interruption. Repeat with a manual pause, unplugged
   receiver, changed owner, book/music switch and delayed activation. Verify the
   legacy path on an older supported device. Neither activation notifications nor
   a denied resume recommendation may start playback. Capture coarse lifecycle
   diagnostics without raw system context objects.

No server migration is required by this candidate. No production deployment,
new build allocation, TestFlight upload or distribution is performed. Follow the
existing reviewed-source qualification/signing process after these gates. The user
requires a consolidated review before any merge/deployment/release; the initial
distribution, when authorized after that checkpoint, is internal only. Revert
the candidate commits before release to back out app changes; do not delete
retained private symbols. See [private release diagnostics](../ios/RELEASE-DIAGNOSTICS.md)
for storage setup, exact symbolication procedure and its separate readiness gate.

## Authoritative references (checked 4 December 2026 UTC)

- [Apple: symbolication and exact dSYM matching](https://developer.apple.com/documentation/xcode/adding-identifiable-symbol-names-to-a-crash-report)
- [Apple: TestFlight crash-feedback log API](https://developer.apple.com/documentation/appstoreconnectapi/get-v1-betafeedbackcrashsubmissions-_id_-crashlog)
- [Apple: audio interruption lifecycle](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions)
- [Apple: public system volume control](https://developer.apple.com/documentation/mediaplayer/mpvolumeview)
- [Apple: route picker and callbacks](https://developer.apple.com/documentation/avkit/avroutepickerviewdelegate)
- [Apple: selected port names](https://developer.apple.com/documentation/avfaudio/avaudiosessionportdescription/portname)
- [Apple: app-supplied remote device metadata](https://developer.apple.com/documentation/nowplaying/remotemediasessionrepresentable)
- [Apple: iOS/iPadOS 27.2 release notes](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27_2-release-notes)
- [Apple: URLSession task metrics](https://developer.apple.com/documentation/foundation/urlsessiontaskmetrics)
- [Apple: URLSession delegate lifetime and invalidation](https://developer.apple.com/documentation/foundation/urlsession)
- [Apple: system activity controller and device-specific presentation](https://developer.apple.com/documentation/uikit/uiactivityviewcontroller)
- [Apple: stable item-driven popover presentation](https://developer.apple.com/documentation/swiftui/view/popover(item:attachmentanchor:arrowedge:content:))
- [GitHub: release assets and authenticated access](https://docs.github.com/en/rest/releases/assets)


## 0.4.0 network resilience addition (candidate)

The user expanded this initiative to include independently switchable Multipath
and Wireless Insights, a stepped cache-size slider, healthy-bandwidth cache fill,
and fast/fluid navigation acceptance. These additions do not replace the P0 crash
investigation, earlier correctness fixes or original privacy/ownership constraints.
See [network architecture, bounds, acceptance and rollback](../ios/NETWORK-RESILIENCE.md).

Local implementation checks: 33 portable policy/sanitizer/gate tests passed (a
limited Linux harness, not full native qualification); all 30 targeted native-media
server tests passed. New native cache, subscription, expanded-offline-queue and
book-download tests await the final macOS run. The user requests two independent
final code reviews after implementation, followed by targeted finding regressions
and then the complete exact-source suite. No signing, release or physical result
is inferred from those development checks.

Prepared release notes: smarter bounded read-ahead with user-selected storage;
verified ready-ahead minutes; selective network handover and cellular prediction
support; protected cache resizing; longer authorized cached queues; prioritization
of already requested book parts; and the earlier lifecycle/recovery, privacy,
sharing and release-symbol hardening. New source, existing modifications and
expanded cache resource behavior all require the same review depth.

Two independent source reviews completed against frozen commit `78df689` and
requested changes. Their concrete findings covered cross-generation speculative
download concurrency, queued-file protection during cache resizing, interruption
during pending audiobook startup, departed-book download priority, accidental
coupling of permanent downloads to music cellular preferences, and the expanded
cache telemetry contract. The candidate includes corrections and targeted
regressions. Both reviewers cross-checked the corrections and the final collection
Resume/Shuffle source-identity race without additional blocking findings.
Full qualification of the corrected source remains pending. These findings do
not establish the causes of the historical SIGABRTs.

Speed acceptance also covers actual collection Play/Shuffle wrappers, latest
unsent selection across sections, and independently held speculative work for
each source-start test. Simulator logs separate command completion and media
progress observations. No physical tap-to-audio performance or production
before/after improvement is claimed from these tests.
