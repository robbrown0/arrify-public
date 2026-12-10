# Adaptive listening cache and network resilience

The initial implementation and expanded channel lookahead shipped in the internal
[0.4.0 (64) release](../docs/releases/0.4.0-64.md). Completed-file retention is
present in build 67's source. The resumable-transfer/cache-policy paths are present
in build 73. Restart persistence described below is a candidate, not yet distributed.
Checked against Apple documentation and the hosted Xcode 27.1 SDK on
2026-12-04 UTC. This complements the [stability investigation](../docs/PLAYBACK-STABILITY-20261204.md);
the historical crash incidents are not closed by this implementation.

## Product behavior

Settings → Device cache → Listening cache has a stepped slider: Off, Small
(256 MiB), Medium (512 MiB, the previous byte budget), Large (1 GiB). Labels use
the platform's binary memory formatting. Changes apply at the end of dragging;
VoiceOver adjustments apply directly. Music quality is never changed.

The cache stores bounded upcoming music separately from permanent audiobook
downloads. Build 73 clears music at a fresh app process; the restart-persistence
candidate retains completed music until sign-out, eviction or invalidation. Off stops
speculative music downloads; AVPlayer's ordinary streaming buffer remains. Files
still installed in AVPlayer are retained until released, even if that temporarily
exceeds a newly reduced limit. A 128-MiB free-space reserve and 256-MiB per-asset
ceiling remain additional limits. Failure to measure free space stops prefetch.

### Cache retention correction after build 64

Current source separates completed-file retention from the current
download window. A short manifest or a slower-connection policy does not itself
discard completed, reusable music under the selected budget. Unrequested files
are reclaimed first when new downloads need capacity; installed player files
remain protected. The retained file count is also bounded. Off, a smaller budget,
source/profile invalidation and sign-out retain their explicit cleanup behavior.

Retained bytes do not authorize playback or extend a queue. Only the current
validated manifest and playback ownership/revision checks can do that. The total
space-used figure includes retained files; ready-ahead reports only the currently
known queue and complete, verified audio. Permanent audiobook storage is unchanged.

Build 64's source could remove most completed files when a preparation/recovery
refresh replaced an expanded manifest with the default four-item response, then
read-ahead returned that shorter window. The prior policy-downshift regression
reused the long manifest and did not exercise this contraction. The user's
same-song cache shrink is consistent with this path; its exact trigger remains
unverified without a contemporaneous diagnostic export. Retention alone does not
resolve the separate harsh-network download weaknesses found after build 67.

Apple's [file-system guidance](https://developer.apple.com/documentation/foundation/using-the-file-system-effectively)
permits temporary storage for files that need not survive app launches and requires
apps to tolerate purgeable data disappearing. That does not require deleting
reusable files on each smaller request window. [AVURLAsset](https://developer.apple.com/documentation/avfoundation/avurlasset)
supports local file URLs; the existing installed-file protection and on-access
validation remain in place. Documentation checked 2026-12-04. No new Apple API,
background execution or OS availability requirement is introduced by this fix.

### Candidate: completed music survives restart

Completed, revision-identified representations use server/account-scoped Application
Support storage excluded from backup. Older saved logins without an account name
use a narrower native session-family scope, stable across token rotation and restart;
reauthentication can replace that legacy scope. Only the scope hash is stored.
A bounded atomic index stores relative blob
names and minimal media metadata, excluding stream URLs, credentials and control
grants. Restoration runs off the main actor after credentials are restored locally,
before initial playback controls become ready. Protected/transient index failures
do not adopt an empty cache or delete recoverable bytes. Corrupt or missing records
are discarded independently; orphan cleanup stays inside the claimed scope.

A separate bounded checkpoint restores the last local queue and position paused.
Explicit cached Resume does not require a preliminary server read. It never
autoplays on launch. Known ownership loss, queue-conflict barriers and access denial
invalidate older resume eligibility while retaining useful completed files.
Already-sent transition IDs retain their immutable receipt semantics across restart.
Asynchronous checkpoint writes can lose the newest uncommitted position or intent
on abrupt termination. Incomplete transfers/resume blobs remain process-scoped.
Selected capacity, installed-file protection and ordinary source/profile checks
still apply. This does not import the old build's unindexed temporary files.

Two clean successful transfers of at least 256 KiB, each at >=5 Mbps, accelerate
eligible Wi-Fi/wired or explicitly opted-in cellular fill to the bounded window.
The candidate also admits one useful next asset after the initial four positions
are verified locally, growing with completed work. This avoids requiring a new
speed sample when the baseline is already cached, and permits useful slower
connections to make progress. A slow sample pauses expansion for 30 seconds;
already admitted work is retained. Meaningful path changes discard throughput
history, and admission tickets reject late samples from an older path/lifecycle.
Failed, mixed-interface and Multipath samples remain diagnostic evidence rather
than qualifying clean-path speed samples. No synthetic speed test is run.
Transfers remain serial and low priority.
Fill is bounded to the known next 64 queue positions per manifest; short queues,
large tracks and unavailable assets can leave space unused. This is neither a
whole-library download nor a guarantee that every queued asset is available offline.

Cellular prefetch is **off by default**, independently of cellular streaming.
Constrained paths stop extra music downloads. Expensive paths need the cellular
prefetch preference. Low Power Mode and low battery prevent expansion beyond
the conservative baseline. Existing active playback always has priority.

Ready-ahead minutes count contiguous, complete, size-verified files with known
durations, subtract current position, and preserve repeated queue occurrences.
Missing duration or a missing file ends the estimate. File inspection occurs
outside the settings render pass. Do not label a requested cache target as
achieved coverage, or a complete file as media-integrity/decoding proof.

### Candidate: cache-first recovery and trustworthy readiness

Completed usable audio remains eligible when VPN or server connectivity fails.
Explicit Next may leave a failed, opening or recovering current item when its
ordered successor is complete and the existing owner/queue/receipt checks hold.
Automatic completion retains its current-item health and occurrence checks.

Preparation and recovery share one URL resolver. It checks matching local bytes
before network work, after each successful await, and after allowlisted transient
transport failures. Cancellation, access denial, queue conflicts and server identity
rejections cannot be converted into cached playback. Recovery reopens usable local
media within its existing three-attempt/30-second budget. An audio-session failure
does not condemn the file; a nonprogressing local URL is skipped only within that
recovery. Rebuilding the music engine also rebinds its owned native control session,
retires the old command center and resets metadata publication before normal
playback updates. It does not claim another player’s controls or activate audio
by itself. Actual failed media instances retain streaming fallback. An unprotected
bypassed instance may be reclaimed when replacing it within a full cache.

The Current/Next status projects the actual known queue and validates the same
representation and completed-file eligibility as playback. It updates from playback
and cache events plus the existing watchdog, without filesystem work in SwiftUI
rendering or an additional timer. Repeated queue occurrences stay visible; heartbeat
reports count each resident file once. Bounded cache-decision diagnostics distinguish
missing files, size mismatch, source/quality changes, bypass and capacity eviction,
without track identifiers, paths, grants or credentials.

Public and home origins share cache identity and playback/recovery rules. Both
configured, verified HTTPS origins may use the same optional multipath policy;
the label only controls address preference. The transport hint keeps the chosen
URL, TLS/proof checks and data preferences. It does not force private traffic
through the public origin, and actual handover still requires server/network
support. See [Apple’s multipath guidance](https://developer.apple.com/documentation/foundation/improving-network-reliability-using-multipath-tcp).

These are app changes. Physical VPN and audio-route acceptance remains separate
from simulator regression qualification, and external beta distribution stays held
until the corrected candidate qualifies.

### Candidate: resumable music prefetch

The existing single speculative worker owns a reusable foreground download-task
bridge. Supported opaque URLSession resume data is retained only in memory and
never parsed, rewritten or exported. A retained prefix must match the current
cache/account generation, output-owner epoch, representation/profile, expected
size and authorized window. It resumes the original, still-valid signed URL;
receiving a new manifest token alone does not invalidate an unchanged asset.
An expired grant, changed identity/origin or stricter request data policy requires
a fresh eligible request. This never extends playback or command authorization.

The 30-second idle limit remains. A progressing transfer reaching its 180-second
resource boundary can continue from supported resume data inside the same worker,
without entering exponential failure backoff. Active work is bounded to 3,300
seconds and 20 attempts, the original grant's expiry, and a one-hour partial
lifetime. Each full transfer slice must fit the remaining work budget; terminal
partials cannot keep capacity reserved without an eligible next attempt. New
resume data returned by a pre-header resumed failure can retain its prior
validated representation metadata; missing new resume data cannot reuse an old
blob by assumption. Unsupported resumption has at most one fresh fallback before ordinary
failure handling; a resumed HTTP 416 also permits one fresh request. Real HTTP
5xx responses retain their status for recovery and diagnostics. These are finite
limits, not a guarantee that any size file finishes on any connection.

Partials never count as playable audio or ready-ahead minutes. Capacity admission
reserves their entire expected representation plus opaque metadata, alongside
completed/in-use media and the active transfer. Nearer retained progress survives
a later asset's successful transfer. Impossible admissions must not evict useful
completed files. Final installation requires a complete expected-size file;
resumed HTTP 206 additionally requires matching validators and range offset/total.
System-owned temporary partial paths remain opaque; dropping metadata is not a
claim of immediate forensic erasure of Foundation's temporary storage.

Prediction work targets count completed useful files, not unavailable, oversized
or failed candidates. Later fitting assets can still be considered within the
64-position bound, while the displayed ready-ahead estimate remains contiguous.
A real eligible path change can re-admit the nearest cooling failure, at most once
per 30 seconds; equivalent callbacks do not reset backoff. Other failures retain
their bounded history. The cache continues to prioritize active playback and
commands over speculative work; no second speculative worker is added.

Cold-launch disposal of stale temporary audio directories and obsolete artwork runs on a
utility worker. Each live audio instance has a unique child beneath an excluded
process root, so delayed maintenance cannot delete another live instance. The
worker streams all top-level candidates rather than permanently skipping stale
files behind an arbitrary enumeration cutoff. The candidate's completed music
store is outside those temporary roots. Permanent audiobooks are separate.

These changes require exact-source hosted SDK/tests and physical impairment
acceptance. Simulator range/timeout tests do not establish cellular handoff,
AirPlay audibility, battery improvement or achieved latency percentiles.

## Wireless Insights contract

`NetworkResilience` owns one lifecycle-bound prediction consumer. The public
`ServicePredictionProvider.servicePredictions` sequence supplies **replacement
snapshots**, not additive events. Empty snapshots withdraw prior predictions.
Generation checks reject stale callbacks. A cancelled consumer must finish
before another begins. Unsupported devices stop retrying; connection/stream
failure uses bounded 30–300-second delayed retries only while execution is
appropriate. No background assertion, silent audio or new background mode is used.

Subscription is useful while the app is foregrounded or local audio is playing;
ordinary suspension can stop delivery. Resume re-evaluates dates and expiration.
Predictions are not persisted across launch. Wi-Fi-only iPads and unsupported
cellular/carrier/device configurations continue ordinary caching. The simulator
uses injectable providers for tests; it does not prove live prediction delivery.

The installed SDK introduces the framework at iOS/iPadOS **26**; Arrify still
supports iOS 18+. The framework is weak-linked into the main app, with availability
checks and no extension import. The adapter uses exactly `predictedStartTime`,
`predictedInterval`, `impact`, and `confidenceScore.prediction/startTime/duration`.
It does not infer precise location or an unavailable hardware/carrier list.

Expansion requires high overall confidence, at least medium timing/duration
confidence and impact, a finite 30–3600-second duration, and a start within ten
minutes. Future valid forecasts can schedule a single eligibility deadline.
The target covers time until the latest relevant event ends plus two minutes,
rounded to minutes and capped at 45 minutes. Overlapping durations are not added.
Capacity and data/power policy always take precedence. A prediction never
authorizes playback, proves network loss, changes an endpoint, reconstructs a
player, or activates a remote controller's audio session.

Prediction-driven preparation defers speculative successor artwork. Existing
authenticated current metadata, artwork fallback, ownership verification and
essential progress/reconciliation requests retain their established behavior.
Previously requested audiobook downloads favor the current/next missing parts
and defer unrelated new parts. Existing partial transfers/resume data survive;
user Pause is persisted separately and cannot be undone by a prediction. Coverage
uses audiobook playback speed. A forecast never creates a new book download or
enables the existing optional automatic-download preference.

## Transport policy and diagnostics

| Traffic | Multipath policy | Boundary |
| --- | --- | --- |
| Main-app music playback commands and audiobook start | Interactive | Already selected, verified configured HTTPS origin (public or home); independent toggle |
| Temporary music downloads | Handover | Same configured-origin check, data preference and constrained-path restriction |
| Authentication, server/local proofs, remote-control grants, metadata, artwork, event stream, progress sync | None | Existing transport, ownership and same-network rules preserved |
| Permanent background audiobook downloads | None | Existing background behavior retained; Multipath not qualified for this path |
| AVPlayer media requests | System-managed | App URLSession settings do not configure AVPlayer |

Aggregate mode is not used. Transport policy never chooses a different URL;
public and home origins have the same eligibility, including configured private
IP/local hosts. Only the router’s verified selected origin is used. Redirects remain
rejected for API calls and are now rejected for music downloads. Turning off
Multipath affects subsequent eligible requests, without replaying a mutation or
reconstructing successful playback. The system may use ordinary TCP or HTTP/3.

Bounded sanitized metrics record configured policy separately from observed
`URLSessionTaskTransactionMetrics.isMultipath`, coarse interface/data restrictions,
HTTP protocol, transaction phases and received bytes. A false Multipath flag is
not automatically a failure; HTTP/3 is QUIC, and the reason for system fallback
may be unavailable. iOS task metrics do not expose a complete subflow inventory;
use server-side evidence where permitted. No host/IP, precise location, cell ID,
credential, title or audio enters these new events. Existing seven-day and byte
limits remain. See [infrastructure evidence and procedures](../docs/NETWORK-INFRASTRUCTURE.md).

## Queue, server and ownership boundaries

`NativeMedia.manifest` accepts optional `window_count` (integer 4–64, default 4).
The response adds `window_count`, ordered `queue_track_ids` preserving duplicates,
and measured `duration_seconds` when available. Duration parsing uses one worker,
at most four pending reads and 128 source-revision-keyed results. It never blocks
the manifest on a probe and never treats a missing duration as a known value.

Extended stream grants sign their window bound. Every stream still checks the
account/session family, device, owner epoch, live queue membership, source identity
and expiry. Legacy grants keep their four-position boundary. No arbitrary asset
ID request or remote queue/owner bypass was added.

`AuthorizedQueueWindow` augments the existing client state only with a matching
owner/revision/current item and exact known successor prefix. Later expansion
requires a locally witnessed Next. Empty, edited or shortened acknowledged tails
are rejected. The bounded existing transition journal can hold up to 63 local
Next operations and reconciles their original transition IDs in order. It does
not change Next/Previous/selection/repeat semantics. Older server responses lack
the ordered window, so the client retains its existing four-position behavior.

## Signing, validation and release checkpoint

The main application requests both Boolean entitlements:
`com.apple.developer.networking.multipath` and
`com.apple.developer.wireless-insights.service-predictions`. Existing CarPlay,
production APNs, Keychain and extension scopes are preserved. The generated
project retains `CODE_SIGN_ENTITLEMENTS`; the entitlements file is authoritative.

Use the existing protected `carplay-profiles.yml` workflow / `tools/carplay_profiles.py`
for **read-only audit first**, then its established refresh option if needed.
Exact team/App ID/platform, capabilities, certificate and device relationships
are checked. Refresh creates replacements without revoking certificates or
overwriting shared assets. The shared TestFlight script checks both actual
exported app entitlements and embedded distribution profile before upload.
Development/distribution profile state and a signed export still require live
Apple access; fixture tests are not that evidence.

Every Apple SDK build, inspection, signing and native validation uses ephemeral
GitHub-hosted macOS runners. The first network-SDK inspection captured the actual
WirelessInsights interface; its subsequent header search failed because `rg`
was absent, so that command now uses the runner's `grep`. It did not expose a
compile or application failure. Preserve exact-release private diagnostic
retention and all qualification/review gates.

Both independent source reviews and the follow-up correction reviews are complete.
Exact-source native qualification must pass before this candidate is declared ready.
No build number is allocated,
no TestFlight availability is claimed, and no production infrastructure changed.
Version 0.4.0 is the prepared marketing version; build numbering remains separate.

## Acceptance and performance

The two independent source reviews completed on 2026-12-04 and requested
corrections before qualification. The corrected candidate serializes actual
predictive transfers across queue changes, including cancellation draining and
in-flight byte reservations. Queue insertion/removal refreshes installed-file
protection synchronously. A delayed collection action can be superseded by a
selection from a different section; duplicate taps on the same pending collection
remain coalesced. Next/Previous ordering and ownership checks are unchanged.
Current-source Resume/Shuffle also supersede unsent older selections, preserving
the current queue when its identity still matches. If an older POST has already
changed the source, Arrify refreshes its state and asks for a new Play choice;
it never applies that collection's generic control to a different queue.

Native `ios-cache-v2` observations report the selected capacity and actual resident
bytes, including installed files temporarily retained after Off/shrink. The server
accepts at most 64 unique items and 1 GiB of resident bytes, preserving the existing
web/v1 contract. The shared JSON fixture is checked by Swift serialization and the
actual server heartbeat path. Deploy the reviewed server before enabling expanded
native reporting; old servers may omit these observations without rejecting the
playback heartbeat. No database migration is needed.

Permanent-book downloads retain their existing data policy independently of the
music cellular-prefetch switch. Genuine prediction deferral has a visible waiting
status and preserves Pause. A music handoff clears the departed book's priority.
Pending audiobook starts are fenced by system interruptions before installation.
Both reviewers checked the corrections, including the final collection-action race,
without additional blocking findings. Exact-source native execution remains required.

Run deterministic policy, cache storage/race, queue projection, authentication/
ownership and lifecycle tests first, then full server/core/iPhone/iPad/UI suites.
Preserve UI shard coverage. Simulator timing is useful regression evidence but
does not establish real radio, audio receiver or physical-device latency.

Physical controlled A/B checklist (each capability independently on/off):

- Start a new play from Channels, Playlists, Liked songs, Albums/Search and books;
  exercise rapid Next/Previous and latest-selection wins while the cache fills.
- Measure tap-to-feedback, command queue wait/acknowledgement, item readiness and
  confirmed media progression separately; retain p50/max and p95/p99 only with
  adequate sample counts. Do not show playing early to improve perceived metrics.
- Compare Off/Small/Medium/Large; drag the slider during a large transfer and while
  cached audio plays. Check actual retained bytes, 128-MiB reserve, released-file
  cleanup, no repeated download churn, no speculative work starving playback.
- Leave Wi-Fi for cellular, return, lose connectivity entirely and recover. Repeat
  with Low Data/Low Power Mode and cellular prefetch disabled. Check data/battery
  consumption; record predictions and negotiated transport only when observed.
- Receive/withdraw/replace a real prediction on a supported cellular device and
  correlate before/after verified cached minutes with task/server transport metrics.
- AirPlay receiver/group changes, Bluetooth, calls/other-app audio, wired CarPlay
  pause → car off → unplug → long stop → reconnect with radio → explicit resume.
- Downloaded books completely offline, intentional backward seek, speed changes,
  music/book switching, remote ownership changes and authentication renewal.
- Prolonged background suspension, foreground recovery, process termination and
  older-OS fallback. No unsolicited resume or change to another app's audio.

Engineering targets remain: local cached transition <20 ms, cached readiness
generally <150 ms, cached progress generally <1.5 s, healthy uncached startup
generally <2 s and command acknowledgement generally <300 ms under appropriate
conditions. No before/after production improvement is claimed without samples.

## Backout

Disable either connection-reliability setting independently for subsequent work;
set the music cache to Off to stop prefetch, preserving installed files until they
are released and leaving permanent books intact. For a source backout revert the
reviewed candidate and rerun the existing qualification/signing process using a
new unused build number. Do not remove capabilities from an already distributed
profile or overwrite a release artifact. Server additions require no database
migration; a server backout returns manifests/grant checks to the legacy window.
Public proxy changes, if later authorized, have their own captured configuration
and rollback procedure in the infrastructure document. Production has not changed.

## Authoritative references checked 2026-12-04 UTC

- [Wireless Insights](https://developer.apple.com/documentation/wirelessinsights)
- [Provider lifecycle](https://developer.apple.com/documentation/wirelessinsights/servicepredictionprovider)
- [Replacement prediction sequence](https://developer.apple.com/documentation/wirelessinsights/servicepredictionprovider/servicepredictions)
- [Prediction fields and confidence](https://developer.apple.com/documentation/wirelessinsights/serviceprediction)
- [Multipath and Wi-Fi Assist limitations](https://developer.apple.com/documentation/foundation/improving-network-reliability-using-multipath-tcp)
- [URLSession policy](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/multipathservicetype-swift.property)
- [HTTP/1.1 connection limits do not serialize HTTP/2+ tasks](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/httpmaximumconnectionsperhost)
- [Observed Multipath use](https://developer.apple.com/documentation/foundation/urlsessiontasktransactionmetrics/ismultipath)
- [Multipath entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.multipath)
- [Wireless Insights entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.wireless-insights.service-predictions)
