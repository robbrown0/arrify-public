# Channel caching and rejected cached skips

Candidate follow-up to internal 0.4.0 (63), checked December 4, 2026.
These changes are not in build 63. Native qualification and physical acceptance
remain required; this document does not claim a new distribution or deployment.

## Evidence and limits

A user-provided build 63 export showed healthy completed cache downloads and the
fill policy on Wi-Fi, but a channel still supplied only three upcoming songs.
Source inspection confirmed that the native manifest could request 64 positions
while the channel picker produced only the legacy three successors.

The same export recorded a cached-transition HTTP 409 followed by paused output;
the user confirmed playback stopped after changing/skipping. The export lacks the
server conflict reason and request correlation needed to identify that particular
409's cause. Independent server probes show that a lost acknowledgement followed
by a newer remote command can legitimately produce this response. Heartbeat gaps
alone did not revoke ownership or change queue revision in those probes.

The client previously treated rejection as an explicit user Pause. A subsequent
full playing state could leave that pause latched. This is a confirmed recovery
limitation, not proof of the initiating conflict's cause. Private diagnostic files
and operational receipts remain outside the public repository.

## Targeted changes

- Authenticated owner manifest requests reserve up to 64 ordered channel positions.
  They append future choices without changing the current item, existing prefix,
  revision, intent, ownership or position. Normal queue reads retain their legacy
  behavior. Stream grants remain read-only, scoped and revocable.
- Channel expansion reuses one catalog snapshot under the existing lock. Weighted
  selection, history spacing and fallback behavior are unchanged; the snapshot is
  not retained across requests. This removes repeated catalog queries from the
  bounded reservation.
- A rejected cached skip stops audio behind a separate reconciliation barrier. It
  performs one immediate read of authoritative state, never another mutating Next.
  Failed reads keep the barrier and existing bounded retry backoff.
- Resuming the same item requires the same owner and epoch, a full playing state
  at or beyond the entire local journal, and the exact last transition receipt.
  Optimistic numeric counters alone are insufficient: concurrent remote Play can
  produce the same song and counters without committing the cached Next.
- A strictly newer same-owner playback occurrence may replace the local item.
  Older state, absent/mismatched receipts, authentication failures, ownership
  transfers, user Pause, interruption, audiobook handoff or a newer waiting user
  action cannot authorize automatic continuation. Older servers without receipts
  retain the safe manual-resume fallback for an equal playback occurrence.
- Explicit Next and Retry wait for verification and then recheck playback
  permission. Cancelled audio activation tasks cannot clear their replacements.
  The existing preparation assertion protects a bounded verification/activation
  operation, ends before backoff, and denies automatic resume on expiration.
- Sanitized diagnostics retain actual fixed rejection flags and audiobook failure
  stages/categories. Arbitrary descriptions, URLs, identifiers and media names
  remain excluded. Lost details cannot be reconstructed from older exports.

Relevant code: [channel picker](../app/catalog_engine.py),
[player queue](../app/library.py), [native manifests](../app/native_media.py),
[native state DTO](../app/native_playback.py),
[playback coordinator](../ios/App/PlaybackCoordinator.swift),
[permission gate](../ios/Sources/ArrifyCore/PlaybackPermission.swift),
[state proof](../ios/Sources/ArrifyCore/Models.swift), and
[diagnostic vocabulary](../ios/Sources/ArrifyCore/PlaybackDiagnosticSanitizer.swift).
The optional receipt is specified in the
[native contract](../contracts/native-playback.openapi.json); it is not a new
credential or an authorization substitute and is not written to diagnostic logs.

## Validation and performance

Tests exercise the real channel picker, stable prefixes/revisions, concurrent and
repeated manifests, invalid/account/owner requests, grant revocation, catalog
failures, small catalogs and exact seeded selection equivalence. Existing Next
conflict and idempotency checks remain unchanged. Core tests cover whole-journal
proof, receipt collisions, old-server fallback and pause/interruption permission.
Native tests cover same-item confirmation, newer playback, rejection, ownership,
explicit Pause/Next/Retry, interruption, audiobook handoff and assertion expiry.

Before native qualification, 34 focused portable Swift tests and five existing
UI partition-tool tests passed. These are Linux checks, not iPhone/iPad playback
validation. The complete native suite must run on GitHub-hosted macOS; no test is
removed from qualification because Linux lacks CryptoKit.

Synthetic first expansion of 60 additional positions improved from approximately
46 to 13 ms for 1,000 tracks, 540 to 102 ms for 10,000, and 2,107 to 616 ms for
50,000 using identical seeded selections. These are server fixture measurements,
not device or production latency. Large catalogs still incur weighted-filter CPU
cost under the account lock. A normal refill adds one choice.

The cache remains bounded by its selected byte budget and a 64-position window.
Short/repetitive catalogs, unavailable media, storage pressure and network/data
policies may leave space unused. It does not promise to fill every selected byte
or increase the small AVQueuePlayer staging window to 64 live player items.

## Apple checks and acceptance

Apple documentation checked December 4, 2026:
[AVAudioSession activation](https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive(_:options:)),
[AVPlayer time control status](https://developer.apple.com/documentation/avfoundation/avplayer/timecontrolstatus-swift.property),
[end-of-item notification identity/thread](https://developer.apple.com/documentation/avfoundation/avplayeritem/didplaytoendtimenotification), and
[bounded background task lifecycle](https://developer.apple.com/documentation/uikit/uiapplication/beginbackgroundtask(withname:expirationhandler:)).
Existing audio-session activation and availability paths remain in place. A
playing server flag is not evidence that AVPlayer has started or speakers emit
audio; progress and physical output must be checked separately.

Required physical acceptance: channel cache expands beyond three successors on
healthy Wi-Fi within the chosen budget; rapid skips remain responsive; delayed
acknowledgements do not duplicate skips; genuine Pause wins during recovery;
AirPlay and locked/background playback recover safely; switching to audiobooks
cannot restart music. Repeat on supported older OS versions and both phone/tablet.
Historical build 62 crashes and unmeasured network stalls remain separate open
investigations. No physical results or crash resolution are claimed here.
