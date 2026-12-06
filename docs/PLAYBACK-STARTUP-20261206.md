# Playback startup correction after internal build 68

Status: candidate; automated and physical qualification are recorded separately.
No production deployment or on-device fix is claimed by this document.

## Evidence and scope

The retained build 68 report separates an accepted Play command (about 380 ms)
from media preparation: the manifest arrived about 24.2 seconds after preparation
began. No item-ready or progress evidence was recorded before the outer
30-second deadline. Other API requests had recovered. This does not establish whether the remaining
media delay came from storage, transport, AVFoundation or AirPlay.

Two source defects are reproducible independently of that incident:

- A failed home probe starts a cooldown. If the public route also fails, the next
  selection can continue ignoring a recovered home route during that cooldown.
- A manifest performs future-file inspection and optional channel extension before
  returning the current item. A stalled future asset can therefore delay initial
  current-media preparation despite a fast command acknowledgment.

The correction clears only a transport-failure home cooldown when both routes
failed in the same current observation. Identity failures, rate-limit cooldowns,
cancellation and newer observations retain their existing fences. Selection still
proves server identity and coalesces callers; it does not race routes or choose
one from a speed test.

An optional Boolean `current_only` manifest hint limits initial preparation and
uncached recovery to the current queue position. It skips future-file inspection
and optional channel extension. Default manifests retain their existing behavior.
Account, session-family, owner epoch, expiry and representation checks remain;
even a requested 64-position window cannot widen a current-only grant.

After actual media progress, the existing single read-ahead worker obtains future
metadata and performs eligible predictive downloads. With prefetch disabled it
can refresh missing immediate-successor metadata and reuse existing verified
files, without starting speculative audio/artwork downloads. Local-first skips,
completed-file retention, policy restrictions and audiobook storage stay intact.
The 30-second outer and 8-second item-readiness limits are unchanged. An outer
preparation failure now records its bounded stage and item evidence before
cancellation, rather than silently losing the failure boundary.

Paired device reports also exposed a diagnostics gap: remote connection failure
categories produced by read recovery were removed by the export allowlist.
Reports now retain bounded HTTP status, cooldown/identity/other categories and
existing coarse numeric error summaries. Descriptions, private domains, URLs,
identifiers and credentials remain excluded. This improves the next incident's
evidence; it does not establish or correct the cause of the retained remote
verification failures.

Ownership review found a separate cache lifecycle defect. Useful transfers are
intentionally independent of the read-ahead reader so ordinary cached skips do
not restart large files. Losing output ownership cancelled only that reader,
leaving the transfer and old partial eligibility alive. State merges now explicitly
revoke speculative authorization when ownership or its epoch changes, including
music polling while an audiobook is active. Cancellation drains the existing slot;
late results cannot install files or restore old resume state. Completed files stay
reusable. Same-owner cached skips retain their existing useful-transfer behavior.
Server stream authorization already fences ownership; this is not an authorization
bypass. Interrupted proxy responses around the physical handoff are consistent
with revocation, but lack a shared request identifier to prove the precise cause.

## Regression and acceptance boundaries

Focused regressions cover recovered-home selection, a held future-file lookup
while two accounts open their current signed streams, strict hint/grant bounds,
current WAV progress while future metadata is held, subsequent cached Next with
no new download and progress before its asynchronous server acknowledgment, uncached same-song recovery, and deadline export
contents. Full server, app, core, UI and SDK qualification remains a separate gate.
Synthetic localhost and simulator media results do not establish cellular,
production signed-stream or AirPlay performance.

Physical acceptance must include cold Play and recovery with a deliberately slow
future asset; rapid cached and uncached navigation; home/public departure and
return; two-device ownership transfer and Lock Screen commands; music/audiobook
switching; and AirPlay startup while controlling remotely. Current audio must
start and advance without waiting for future metadata/download completion.
Capture a fresh diagnostic after any failure and distinguish command, manifest,
item-readiness and first-progress timing. Do not clear the beta hold from automated
results alone.

The separate longstanding Browse issue is request-side catalog rebuilding and
shared-reader locking. It is not changed here, nor claimed as the cause of the
reported chart timeout. Avoid combining unrelated Browse work into startup release
qualification.

## Apple references

Checked 2026-12-06: [AVPlayerItem.status](https://developer.apple.com/documentation/avfoundation/avplayeritem/status-swift.property)
distinguishes an unknown item from media ready for use. Application command
acknowledgment is not that readiness signal. [URLSession request timeout](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/timeoutintervalforrequest)
is an inactivity interval reset by arriving data, not the same budget as the
application's outer preparation timer. This correction adds no Apple framework,
entitlement or background-execution requirement. Actual Apple compilation and
availability validation use ephemeral hosted Xcode 27.1 runners.
