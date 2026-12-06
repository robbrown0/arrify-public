# Arrify application architecture

Source-backed overview, 2026-12-05, covering the native and web applications,
internal build 66, and the qualified cache/startup corrections merged in
`44a2bd7`. Release availability is recorded separately. Physical validation
remains separate from compilation and simulator qualification.

![Arrify implemented application architecture](diagrams/arrify-application-architecture.png)

[Open the scalable SVG](diagrams/arrify-application-architecture.svg).
The [drawing source](diagrams/draw_application_architecture.py) regenerates both
formats with Python and Pillow; it reads no runtime configuration or private data.
Boxes group responsibilities rather than imply a separate process per box.
Blue arrows represent application/network access, green Apple integration,
amber storage/advisory inputs, and gray the separate web client. Network arrows
show request paths; replies and media bytes return over the same authorized path.

## Applications and playback

The native iPhone/iPad application uses SwiftUI and an `AppModel` that owns shared
API, playback, library, favorites, artwork, and audiobook stores. Phone, tablet,
and CarPlay use these models and existing commands; CarPlay is not a second
independent player. The responsive web/PWA client uses the same backend through
its own browser playback implementation. It does not run the Swift coordinator.

`PlaybackCoordinator` owns native music playback through `AVQueuePlayer`, item
preparation, recovery, pending local transitions, and server reconciliation.
`AudiobookStore` owns its separate audiobook player, chapters, playback speed,
sleep timer, durable progress, and synchronization. Explicit mode changes
coordinate the two stores so their audio and system metadata do not compete.

The backend owns the account's desired listening state, queue policy, current
output owner, owner epoch, and revision. The owning device produces audio and
reports observed playback. Controller devices send commands against that state;
discovery or browsing does not transfer ownership. Explicit **Play here** does.
Revisions, epochs, transition identifiers, cancellation, and generation checks
prevent replaced operations from applying to newer sessions.

## Cache and resilience

There are three distinct forms of local storage:

| Store | Purpose and lifetime |
| --- | --- |
| Temporary music cache | Complete-file read-ahead for the authorized queue; cleared at sign-out or a new app process. Off, 256 MiB, 512 MiB default, or 1 GiB. Bounded by available storage, per-asset limits, and at most 64 retained entries. |
| Persistent audiobook downloads | Explicit full-book downloads, scoped by server/account and edition; kept separately from music cache. Background URLSession manages transfers. |
| Artwork and diagnostic stores | Independently bounded; not audio cache or playback authorization. Diagnostic exports are explicit immutable snapshots. |

Cached music can transition locally without waiting for server acknowledgement.
Pending transitions reconcile asynchronously; retained bytes alone never grant
playback rights or ownership. Ready-ahead minutes count contiguous complete files
with known durations, subtract current position, and stop at a missing file or
unknown duration. Total retained bytes can include music outside that coverage.

`NetworkResilience` combines the existing path monitor, observed transfer metrics,
user preferences, battery/power conditions, and supported Wireless Insights
predictions into one bounded cache plan. Predictions are advisory, availability
gated, and consumed through one lifecycle-managed subscription. They cannot
change endpoints, take ownership, or reconstruct a player by themselves.

Healthy unmetered conditions can expand queue lookahead and fill the selected
budget. Cellular connections can also fill the selected budget after the user
enables cellular caching and two actual transfers demonstrate at least 5 Mbps.
Cellular prefetch is off by default; constrained paths, Low Power Mode,
low battery, and storage reserve constrain extra work. Streaming startup takes
priority over speculative downloads. The current candidate preserves useful
transfers across cached transitions and bounds retries of failed representations.

The ordinary lookahead is the current item plus three successors. Healthy fill
expands it to at most 64 queue positions while retaining the selected byte limit,
storage reserve, in-use protection, and one speculative transfer at a time. A
path change resets stored throughput samples. New transfer completions are
needed to qualify fill; if the baseline is already cached, it can remain at four
items until a later cache miss provides measurements. Completion metrics spanning
a network handoff are not conclusively attributed to one interface by the current
bytes/time callback. Slow observed transfers apply the existing cooldown.
Disabling cellular caching stops further cellular prefetch
without removing completed music. Low Data Mode still blocks extra downloads;
Low Power Mode and low battery prevent healthy-fill expansion. Actual device
handoffs, throughput and battery impact require physical acceptance testing.

Multipath is selected for eligible URLSession requests to the already selected
public HTTPS origin: interactive playback commands and handover cache downloads.
It does not choose between home and public endpoints. AVPlayer's own media
connections and system-managed audiobook downloads retain their own transport
behavior. Configured Multipath is not proof of actual MPTCP negotiation.

## Asynchronous work and safety barriers

The post-build-66 follow-up separates local startup and network-path processing
from old remote-control cleanup. Cleanup has one owned drain; creating a new
remote session still waits for that drain. Network changes revoke ineligible
remote work and apply data restrictions immediately. One route-invalidation
worker processes the latest pending snapshot, including callbacks whose coarse
interface flags match, while generation checks reject obsolete lifecycle work.
Physical route transitions and system-control presentation still require
device acceptance; source qualification does not establish those results.
Explicit sign-out starts server credential revocation alongside remote cleanup,
and admits a new account only after that cleanup finishes.

Metadata, artwork, local playback and asynchronous server reconciliation already
overlap. Ordered playback mutations, shared authentication refresh, authorization
expiry, ownership/proof checks, atomic file installation and storage admission
remain deliberate safety barriers. Speculative downloads retain one worker and
yield to uncached playback startup.

The server's reviewed optional-artwork correction uses bounded workers outside
the account lock. The authorized server update was applied separately from iOS;
operational verification and remaining audit limitations are retained in private
deployment receipts. Further audit found serial
future-asset descriptor preparation and serial APNs delivery with a fresh
connection per push. Bounded descriptor work and persistent HTTP/2 push delivery
are follow-up candidates requiring their own tests, freshness fences and runtime
qualification. These source findings do not establish which mechanism caused a
particular device's low media throughput.

Swift cancellation is cooperative, so cancellation alone does not protect newer
sessions from older completions. Owned tasks, generation checks and captured
grant cleanup implement those boundaries. See the
[Swift concurrency guide](https://github.com/swiftlang/swift-book/blob/main/TSPL.docc/LanguageGuide/Concurrency.md)
and [Apple's APNs connection guidance](https://developer.apple.com/documentation/usernotifications/establishing-a-connection-to-apns).

## Backend and network topology

`APIClient` centralizes native authentication, serialized refresh, request
construction, and contract handling. `ServerRouter` selects verified enrolled
origins according to configured policy and tracks selected-route evidence.
Device network availability, endpoint reachability, authentication, remote proof,
and system-primary presentation are separate states.

The configured topology has two access paths:

1. Verified direct home/LAN access to the backend.
2. Public HTTPS to a VPS Caddy edge, then a WireGuard tunnel to the home backend.

The drawing omits hostnames, addresses, secrets, and production-specific overlays.
It represents the topology, not a fresh infrastructure health audit. Multiple
configured VPS endpoints do not become one Multipath failover service merely
because MPTCP is enabled.

The Python HTTP service composes accounts/native authentication, listening/queue
state, catalog/library, audiobook service, remote coordination, media manifests,
stream grants, and bounded rendering. These are modules within the service,
not separate microservices. SQLite stores account and listening records; catalog
metadata and collection manifests describe read-only NAS music. Native streaming
supports scoped media grants and HTTP range requests. Expensive rendering uses
bounded workers and caches.

The current backend correction moves decorative artwork I/O outside the shared
account lock. Authorization, proof consumption, ownership checks, and mutations
remain atomic. Installing an iOS candidate does not install that server change.

## Remote controls across devices

Local playback and remote representation use different Apple integrations:

| Context | Implementation |
| --- | --- |
| This device produces audio | MediaPlayer Now Playing / remote commands, associated with the active local player; AVAudioSession handles interruptions and routes. |
| Another device produces audio; iOS/iPadOS 27+ | Separate NowPlaying remote-media extension with a scoped grant in the shared Keychain. |
| Older supported systems, or eligible guarded fallback | ActivityKit and App Intents, subject to the existing proof/lease rules. |

The native remote path is:

```mermaid
sequenceDiagram
    participant Owner as Playback-owning iPad
    participant Server as Arrify backend
    participant Controller as iPhone app
    participant Extension as Remote-media extension
    participant Apple as Apple / Lock Screen
    Owner->>Server: Ownership + observed playback heartbeat
    Controller->>Owner: Local discovery / challenge proof
    Controller->>Server: Register scoped remote session + verified proof
    Controller->>Extension: Shared scoped access + session setup
    Controller->>Apple: Eligible foreground primary-presentation request
    Note over Apple: The OS decides whether a card is shown
    Extension->>Server: Register system push token
    Server->>Apple: Authorized APNs state update
    Apple->>Extension: Remote session refresh / media command
    Extension->>Owner: Fresh local challenge proof
    Extension->>Server: Scoped command + expected session identity
    Server->>Owner: Updated desired state / audiobook mailbox command
    Owner->>Server: Apply once + report observed playback
```

The sequence groups some SDK lifecycle callbacks for readability; commands do
not establish a direct iPhone-to-iPad audio stream. Local proof establishes
reachability, while command authorization and coordination go through the
backend. Music commands update authoritative listening state; audiobook commands
use the existing owner adapter and acknowledged bounded mailbox.

APNs updates do not renew authorization. Expired/revoked grants and failed fresh
proofs fail closed. The controller does not activate an audio session or use
silent audio to stay alive. Session registration, token registration, push
acceptance, extension receipt, system-primary state, and visible presentation
are separate outcomes. No session-exists flag can guarantee a visible card.

## External integrations and delivery

Optional Apple Music and Spotify integrations support their existing party and
catalog paths. They are not prerequisites for local library playback and are
not shown as additional native Swift playback engines. The private request
companion connects approved music requests to the existing acquisition pipeline
through a narrow private interface. Audiobook provider/media access remains
separate from the read-only music catalog.

GitHub Actions uses ephemeral hosted macOS runners for Apple compilation,
regression qualification, signing, and controlled TestFlight/App Store workflows.
Exact release dSYMs, binary UUIDs, commit/toolchain metadata, and qualification
evidence are retained privately. No persistent local Mac is part of the design.

## Source map

| Responsibility | Main code / reference |
| --- | --- |
| Native composition | [ArrifyApp](../ios/App/ArrifyApp.swift), [AppRuntime](../ios/App/AppRuntime.swift) |
| Music and audiobook playback | [PlaybackCoordinator](../ios/App/PlaybackCoordinator.swift), [AudiobookStore](../ios/App/AudiobookStore.swift) |
| Device audio and system integration | [PlaybackAudioSession](../ios/App/PlaybackAudioSession.swift), [PlayerSystemSession](../ios/App/PlayerSystemSession.swift), [CarPlaySceneDelegate](../ios/App/CarPlaySceneDelegate.swift) |
| Music cache / permanent book downloads | [AudioCache](../ios/App/AudioCache.swift), [AudiobookDownloads](../ios/App/AudiobookDownloads.swift) |
| Adaptive networking | [NetworkResilience](../ios/App/NetworkResilience.swift), [policy](../ios/Sources/ArrifyCore/NetworkResiliencePolicy.swift), [MultipathPolicy](../ios/Sources/ArrifyCore/MultipathPolicy.swift) |
| Native API / route authority | [APIClient](../ios/Sources/ArrifyCore/APIClient.swift), [ServerRouter](../ios/Sources/ArrifyCore/ServerRouter.swift) |
| Remote lifecycle / proof / extension | [RemotePlaybackActivity](../ios/App/RemotePlaybackActivity.swift), [NativeRemoteControls](../ios/App/NativeRemoteControls.swift), [LocalPeerVerification](../ios/App/LocalPeerVerification.swift), [ArrifyRemoteMedia](../ios/RemoteMedia/ArrifyRemoteMedia.swift) |
| Backend composition and remote coordination | [server](../app/server.py), [listening](../app/listening.py), [remote_media](../app/remote_media.py), [remote_audiobooks](../app/remote_audiobooks.py) |
| Contracts and current stability changes | [native playback contract](NATIVE-PLAYBACK-CONTRACT.md), [remote/cache evidence](REMOTE-CACHE-RELIABILITY.md) |
| Privacy and release evidence | [diagnostics](../ios/PERFORMANCE-DIAGNOSTICS.md), [release retention](../ios/RELEASE-DIAGNOSTICS.md) |

The map deliberately excludes planned Watch/Apple TV applications, unsupported
background keepalive mechanisms, and unimplemented full-library offline music.
