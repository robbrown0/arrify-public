# Remote-control reliability and cache serviceability

Updated 2026-12-05. This is an **unreleased stability candidate** following internal
0.4.0 build 65. Implemented below means present in candidate source, not merged,
qualified, distributed, or physically verified. Beta distribution remains on hold.
See [build 65 release notes](releases/0.4.0-65.md) for the released baseline.

## Evidence and scope

Physical user reports on build 65 establish that an iPhone could recognize iPad
playback while its Lock Screen card was absent. Settings nevertheless reported
active controls. An initial controller toggle did not restore the card; a later
controller toggle did, after an intervening app launch. Toggling the playing iPad
alone did not restore the iPhone card. The tested iPad runs iPadOS 27.0.2. These
reports establish unreliable recovery, not a proven Apple framework defect.

A later diagnostic records two confirmed remote commands, followed by foreground
app navigation failures. The failed app operations spent about 9.4 seconds and
0.65 seconds waiting for state and timed out **before command-send**; neither
waited in the command queue. A later navigation completed in about 0.64 seconds.
Concurrent API requests also reached eight-second timeouts with no received
bytes. The log does not identify whether network, proxy, backend, or another
layer caused those waits. A separate controlled backend probe has since reproduced
shared-account-lock starvation in the remote dispatch/read/tick paths: artwork
I/O can keep the lock held and delay unrelated account operations. This is a
confirmed source defect and a plausible contributor, but the probe does not
establish that it caused this particular device incident. The correction uses a
memory-only thumbnail lookup while locked. Catalog/version checks, media reads
and resizing run in a coalesced background pool bounded to two workers and four
pending operations. Completed entries are bounded and revalidated after 30 seconds.
A miss can initially omit artwork; later reads/pushes supply it. Authorization,
proof consumption and command mutations remain atomic. This backend fix requires
a separately authorized server deployment; an iOS update alone does not install it.
Remote diagnostic events omit command names, so the
reported Lock Screen Next/Back sequence cannot be independently identified from
the ring alone.

The server indicator becomes red when the selected route is marked disconnected.
That is distinct from Wi-Fi availability, remote verification, and system media
presentation. Request failures can affect route status; the exact earlier red
indicator transition was not retained. Missing diagnostic sections must not be
interpreted as proof that no events occurred.

## Candidate corrections

| Area | Source correction | Required validation |
| --- | --- | --- |
| Native remote presentation | Separate session registration from observed system-primary state; retain primary-request errors and allow deliberate foreground retry of an existing session | Failed/deferred promotion, existing-session retry, other-app audio, physical card visibility |
| Remote lifecycle | Preserve eligible sessions across transient read failures without extending verification; fence stale work and make local proof cancellation responsive | Expiry/revocation, owner changes, cancellation, old callbacks and repeated foreground transitions |
| Local discovery and transport | Avoid listener replacement for equivalent usable path callbacks; reuse a scoped, redirect-denying remote transport | Real network departure must still invalidate authorization; no duplicate listener or task |
| Navigation | Reuse known state for revision-fenced remote Next/Previous instead of blocking behind a preliminary state GET | Stale commands rejected and reconciled without replay; rapid ordered navigation |
| Server status/authentication | Fence old observations against newer route results; unwrap shared authentication-refresh failures consistently | Delayed failure after newer success, route/account changes, concurrent refresh |
| Backend account concurrency | Keep artwork I/O outside the account lock with bounded background rendering | Held-artwork regressions for account access, commands, push ticks and revocation; authorization remains atomic |
| Diagnostic export | Distinguish empty, inaccessible and malformed stores; preserve unreadable evidence and the last prepared report; create immutable snapshots with coarse collection metadata | Actual file bytes, missing/denied/corrupt stores, failed writes, repeated preparation and sharing |
| Cached transitions | Preserve an authorized, still-useful in-flight transfer while transitioning to an already verified local item | One transfer/installation, prompt local playback, cancellation on invalidation or uncached startup |
| Failed prefetch | Bound per-representation retries and let eligible later files proceed | Slow/failed large transfer followed by smaller files; bounds, queue/source changes, cellular restrictions |

Remote session and extension boundaries remain in
[NativeRemoteControls](../ios/App/NativeRemoteControls.swift),
[RemotePlaybackActivity](../ios/App/RemotePlaybackActivity.swift),
[LocalPeerVerification](../ios/App/LocalPeerVerification.swift),
[RemoteMediaState](../ios/Shared/RemoteMediaState.swift), and
[ArrifyRemoteMedia](../ios/RemoteMedia/ArrifyRemoteMedia.swift).
Navigation and caching remain in
[PlaybackCoordinator](../ios/App/PlaybackCoordinator.swift) and
[AudioCache](../ios/App/AudioCache.swift).
Route decisions remain in [ServerRouter](../ios/Sources/ArrifyCore/ServerRouter.swift)
and [APIClient](../ios/Sources/ArrifyCore/APIClient.swift).

Local-first music, asynchronous reconciliation, offline audiobook storage,
playback ownership, CarPlay and older-system fallback remain architectural
requirements. No fake audio session, silent playback, or unsupported background
keepalive is introduced. Session retention does not authorize an offline command
or extend a verification lease.

The prefetch change does not make an arbitrarily large file complete on an
arbitrarily slow connection. Resumable transfers and size/rate-aware budgets are
not claimed implemented. No blanket timeout increase or audio-quality change is
part of this correction.

## Diagnostics and unresolved evidence

Exports now distinguish collection failure from a genuine empty section, and
show the preparation date when an older valid report remains available after a
failed preparation. Prepared reports use separate files, at most four retained
snapshots, seven-day expiry and backup exclusion. The event, performance and
remote stores retain their existing bounds. Reports contain coarse process/build,
counts, timing and fixed lifecycle events, not credentials, device identifiers,
server addresses, media names or audio. See
[diagnostic architecture](../ios/PERFORMANCE-DIAGNOSTICS.md).

APNs token registration, server acceptance of registration, APNs acceptance of a
push, extension receipt, and system presentation are separate outcomes. A token
change or valid payload is not delivery confirmation. Delivery and presentation
across suspension remain physical acceptance requirements; operational evidence
and secrets remain private.

The retained **build 64** remote-extension SIGABRT was symbolicated using exact
matching release symbols on an ephemeral hosted macOS runner. Three frames
resolved to background diagnostic-writer activity, all marked non-attributed.
All twenty fault-attributed frames remain unresolved. This is not a proven
writer crash, not a build 65 SIGABRT, and not crash closure. A complete corresponding
Apple report with system symbols and exception/termination information is still
needed. The latest read-only Apple crash query returned no build 64 or 65
submissions; the older build 62 log endpoint returned not found. An empty query
result does not demonstrate absence of crashes or close either investigation.

A subsequently supplied **build 65 remote-extension SIGABRT** was collected at
2026-12-05 05:44:35.788 UTC. Exact privately retained build 65 symbols matched the
distributed extension UUID and resolved three non-attributed diagnostic-writer
frames on thread 3. All twenty fault-attributed thread 0 frames remain unresolved.
This report is distinct from both the build 64 crash and the build 65 memory
exception below. It occurred about 8.68 hours before the later audio stop; it does
not explain that stop. Similar stack hierarchy does not establish a common root
cause or prove the diagnostic writer caused either abort. Original Apple reports
with faulting system frames remain required.

The newer **build 65** report contains a remote-extension `memoryException` near
session termination/connect failure. Its sixty-four retained frames have no
matching application UUIDs in exact build 65 symbols. The sanitized report does
not establish process termination, memory size, a causal allocation, or whether
additional frames were truncated. Do not relabel it a crash or infer the new
lifecycle corrections resolve it. Obtain the complete Apple report and profile
extension lifetime/resource use on hardware.

## Validation and release gates

Two independent source reviews completed, and their findings were addressed in
source. Final native qualification and physical acceptance remain pending;
the subsequent backend correction also passed an independent review and focused regressions.

| Check | Recorded status |
| --- | --- |
| Local web regressions | 194 passed |
| Focused remote backend regressions | 28 passed |
| UI shard coverage checks | 5 passed |
| Qualification gate checks | 23 passed |
| Hosted core/app regressions on `b06ca79` | [47527741925](https://github.com/robbrown0/arrify-public/actions/runs/47527741925): 143 core and 171 app tests passed on each device; iPhone sharing UI passed; iPad sharing UI observation failed as described below |
| Hosted baseline run on `638772a` | [47522122240](https://github.com/robbrown0/arrify-public/actions/runs/47522122240), passed before the backend correction |
| Backend artwork, remote, Live Activity and audiobook regressions | 71 passed; seven targeted cases independently rerun and passed |
| Isolated diagnostic sharing UI on `0b65e51` | [47530002993](https://github.com/robbrown0/arrify-public/actions/runs/47530002993): passed on both devices, one selected UI case each |
| Later duration-display and interruption-diagnostic additions | Independently reviewed; full hosted compilation/regressions pending |
| Physical two-device acceptance | Pending; new multi-speaker AirPlay failure retained as unresolved |

The failed UI run exposed an unsigned-simulator diagnostic storage mismatch. The
sharing scenario now explicitly selects a stateful memory store only under DEBUG,
simulator, and UI-fixture flags. Production Keychain failures remain errors; the
actual report writer, immutable export, and every share-sheet assertion remain
in the test. A fixture lifecycle test covers record, reopen, and clear. This
correction passed independent source review and hosted sharing checks on both
devices in subsequent runs. The previous failure did not record the underlying
Keychain OSStatus. A later iPad rotation check retained two identical valid
landscape snapshots and a screenshot of the open chooser, yet the timed waiter
reported a deadline failure. The readiness observer now evaluates every started
snapshot through completion, retaining the five-second sampling deadline,
one-second stable-geometry requirement and subsequent five-second persistence
check. The isolated sharing check passed on both devices before full
qualification.

These results do not qualify a later source revision. Update this section with
final reviewed commit and run evidence when available. Use ephemeral
GitHub-hosted macOS runners for Apple SDK compilation/testing. Run focused checks
before full qualification; preserve existing coverage and investigate failures
before rerunning.

On two devices, record build and OS versions, then repeat with each device as
playback owner:

1. Cold-launch the controller, observe registration/presentation status, lock it,
   and confirm controls appear and act on the owner without starting local audio.
2. Exercise foreground/background changes and extended locking. Recover a missing
   card without repeated settings toggles or force-quitting. Verify another audio
   app is not displaced by automatic promotion attempts.
3. Use rapid Next/Previous and play/pause from both system controls and the app.
   Foreground the app during remote playback; commands must not stall solely
   behind an unrelated state refresh. Verify stale revisions cannot double-skip.
4. Transfer ownership, leave/rejoin the local network, and simulate backend/auth
   failures. Commands must fail closed when unauthorized, then recover correctly.
   Connection labels must distinguish route trouble from presentation state.
5. Repeat with AirPlay, switch between music and downloaded audiobooks, and test
   cached transitions during a large predictive download. Check continuity,
   retained files, data preferences and download counts.
6. Share diagnostics after a failure, prepare another report, and verify both
   selected files contain the expected snapshot. Check prior-report age is clear
   when collection fails. Capture any new Apple resource/crash report privately.

Simulator checks do not establish physical AirPlay, network departure, Lock Screen
rendering, CarPlay, or APNs delivery. A transport metric flag, including one accompanying HTTP/3, is not
proof of actual MPTCP negotiation or subflows. No release upload, production infrastructure
change or beta expansion is authorized by this document.

## Additional physical evidence on December 5

The user's iPad was playing to three AirPlay speakers. At 14:25:34 UTC the report
records a system-source music audio-session deactivation, then Arrify's
interruption-began event and a local paused route. An iPhone call at the same time
is a plausible trigger, not proven causation. No resumption recommendation was
retained. Explicit resume at 14:29:43 succeeded; AirPlay returned about seven
seconds later, followed by cached-item stall/recovery. No evidence supports
forcing automatic resumption over another audio application. The new diagnostic
snapshot retains only context presence, a fixed deactivation source and numeric
interruption reason; explicit app deactivation has fixed success/failure records.
These events pass the actual diagnostic sanitizer, with privacy regression tests.
Availability is guarded at iOS 27; interruption handling behavior is unchanged.

A screenshot showed elapsed audio continuing while remaining duration was unknown
and the seek thumb appeared complete. Source confirmed the unknown duration used
a synthetic one-second range and clamped elapsed playback to its end. The
presentation now stays neutral and disabled for unknown duration, while elapsed
time and actual item-completion semantics remain unchanged. Losing duration or
ownership during a drag cannot emit a stale seek. The retained estimated duration
and elapsed positions do not establish the source file's actual length or health.

A later channel change completed its command in about 140 ms, item readiness in
320 ms, and confirmed player-clock progression, while the user heard no audio on
AirPlay. Switching to the iPad speaker restored sound. A subsequent receiver
selection failed, then connected on retry; a later stalled item recovered. These
observations demonstrate that player-clock progression is insufficient to prove
receiver audibility. The native picker does not expose the rejected receiver's
negotiation error through Arrify's basic export. Source inspection found no
confirmed channel-path session deactivation or unnecessary engine reset that
explains this incident. Do not present the pending candidate as a proven AirPlay
connection fix. This remains a physical release blocker requiring reproduction
with output-route evidence and receiver/system diagnostics where available.

Extend acceptance with iPad-to-multiple-AirPlay-speakers playback, an incoming
call on the controller iPhone, call completion/recommendation or explicit resume,
source/channel changes while already routed, and receiver failure/reselection.
Record actual audible output separately from app clock progression and command
acknowledgement. Reproduce the original missing-card/remote-command cases without
manual toggling or force-quitting as before.

## Simulator responsiveness observations

On focused run `47527741925`, seven successive cached transitions executed while
the first server acknowledgement remained held. Both devices later reconciled
exactly seven commits. The test uses real local audio/AVPlayer items with explicit
asset preparation outside the measured navigation interval. These observations
validate the warm cached path, not cold startup or audible physical-device latency.

| Measurement | iPhone simulator | iPad simulator |
| --- | --- | --- |
| Cached local command p50, seven samples | 2.71 ms | 6.95 ms |
| Cached local command maximum | 3.17 ms | 61.91 ms |
| Observed media-progress confirmation range | 976–1010 ms | 976–1020 ms |
| Fixture asset preload, excluded from navigation | 21.94 ms / 12 assets | 40.87 ms / 12 assets |
| Remote Next while a foreground state GET remained held | Passed; one commit, no takeover | Passed; one commit, no takeover |

The iPad outlier exceeds the initial 20-ms engineering target; do not present
this as an every-transition guarantee. Seven samples do not support useful
p95/p99 release claims. Progress confirmation is not the first audible sample.
The remote scenario proves command submission can bypass an unrelated held read;
it does not measure the complete controller-to-speaker latency. There is no
matched before/after physical performance comparison yet.

## Apple contract references

Checked 2026-12-05:

- [Publishing remote media sessions](https://developer.apple.com/documentation/nowplaying/publishing-remote-media-sessions): supported extension architecture, connection reuse, token updates and `nowplaying` push payloads.
- [requestToBecomeSystemPrimary](https://developer.apple.com/documentation/nowplaying/remotemediasession/requesttobecomesystemprimary%28%29): iOS/iPadOS 27.0 availability, foreground requirement, throwing failure, and no guarantee of visible presentation.
- [timeoutIntervalForResource](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/timeoutintervalforresource): total-resource transfer budget, not an inactivity timer.
- [Analyzing a crash report](https://developer.apple.com/documentation/xcode/analyzing-a-crash-report): full exception/termination information and faulting backtraces are necessary for causal attribution.

Additional API contract checked 2026-12-05: [deactivation interruption context](https://developer.apple.com/documentation/avfaudio/avaudiosession/deactivationcontext/interruptioncontext) and [interruption reason](https://developer.apple.com/documentation/avfaudio/avaudiosession/interruptioncontext/reason). The nullable context distinguishes missing information from an actual other-application interruption context; it does not identify a caller or another application.
