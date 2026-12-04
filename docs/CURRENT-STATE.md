# Arrify current state

Reconciled 2026-12-03 against main `661f23a`, the build 62 source, and retained release evidence. This is a dated snapshot, not a live availability feed.

## Release evidence

Build 62 (0.3.0), source `d078ab8`, was merged through PR115; PR117 corrected the qualification parser without changing the qualified app. Apple status workflow [47020720972](https://github.com/robbrown0/arrify-public/actions/runs/47020720972) and the worker receipt recorded approved, processed, available to internal and Friends & Family at 2026-12-03 02:34 UTC. Fresh read-only Apple inventory [47228696783](https://github.com/robbrown0/arrify-public/actions/runs/47228696783) confirmed at 23:35 UTC that build 62 remains the latest uploaded build, valid, unexpired, approved and in beta testing internally and externally. PR116 subsequently merged the demo catalog contract; it is not another app build.

Production and review containers were running at the check time on the immutable images recorded by the build 62 deployment receipts. Private image identifiers, backups, configuration and operational paths remain in the private evidence directory. Demo follow-up records four books, including two imported public-domain classics, verified at 02:44 UTC; physical playback of those recordings remains unverified.

## Unreleased stability candidate

The active 0.4.0 proposal adds targeted playback lifecycle/correctness fixes,
private release diagnostic retention, selective Multipath and advisory Wireless
Insights, and a bounded duration-aware music cache with a size slider. It has no
allocated build and has not changed the distribution evidence above. See the
[stability report](PLAYBACK-STABILITY-20261204.md) and
[network capability inventory](../ios/NETWORK-RESILIENCE.md). Final independent
reviews, exact-source qualification, signing and physical acceptance are pending.

## Product and architecture

| Area | Implemented and merged capability | Evidence and limits |
| --- | --- | --- |
| Music | Browse/search, favorites, playlist creation/addition/sharing, requests, song/artist radio, queue editing, shuffle/repeat | Build 62 distributed; saved-playlist editing remains incomplete |
| Audiobooks | Chapters, speed, sleep timer, bookmarks, reading status, progress synchronization, persistent downloads | Build 62 distributed; offline and cross-device edge cases require hardware acceptance |
| CarPlay | Channels, audiobook Home/Library/Downloaded, playlists, liked songs, artwork and system playback controls | User reports responsive commute use, music/books/call switching; paused-book wired reconnect also reported successful |
| Remote control | Music seeking and isolated audiobook commands; account/owner-scoped grants and fresh local proofs | Automated coverage exists; complete hardware matrix is not established |
| Diagnostics | Bounded local event reports and delayed MetricKit reports | Explicit sanitized export, no automatic upload; not real-time telemetry |

The server owns catalogs, music queue policy, authentication, grants and remote command coordination. The native app owns local music and audiobook players; CarPlay shares the app model and existing commands. Local sessions use MediaPlayer; the separate NowPlaying extension represents remote playback. Live Activity is the older-system fallback. Never activate controller audio or play silent audio to keep controls alive.

The app supports iOS 18+. Large CarPlay artwork presentation uses iOS 26+ with older list fallbacks. The preceding distributed release enables native remote controls on iOS/iPadOS 27.2.1+. The current internal candidate uses the documented 27.0 API availability with a verified-cleanup Live Activity fallback for native presentation failures; physical iPadOS 27.0.2 qualification remains pending. Earlier supported systems retain Live Activity. See [CarPlay](../ios/CARPLAY.md) and [remote compatibility](../ios/REMOTE-COMPATIBILITY.md).

Remote controls require the same account and verified local reachability, revocable scoped grants, and current owner identity. Roughly 45-second pushes do not extend the 90-second verification lease by themselves. Every command requires fresh proof. Network departure fails closed. Explicit Play Here transfers ownership; discovery and browsing do not start playback.

Music read-ahead stores current plus next three songs, bounded to 512 MB total/256 MB per song. It is not a persistent offline music library. Audiobook downloads persist separately by account/server scope. Edition metadata hashes and storage-directory SHA-256 do not establish audio-content checksum verification.

Channels and artwork come from the connected server/account; the client contains no production channel catalog. Artwork is authenticated, bounded, versioned and falls back safely. See [CarPlay configuration](../ios/CARPLAY.md).

Diagnostics retain coarse states without audio, titles, credentials or account identifiers. MetricKit archive: seven days, 256 records, 256 KB; event log: seven days/256 KB; remote ring: seven days, 64 events/16 KB. Optional route diagnostics can contain receiver names and require private handling. See [diagnostics](../ios/PERFORMANCE-DIAGNOSTICS.md).

## Physical acceptance

User-reported evidence: redesigned CarPlay interface looked good and responded well; music, audiobooks and a phone call worked during the commute. Exact build/device/OS were not supplied with that report and are not inferred.

User confirmed on 2026-12-03 that **pause audiobook → car off → unplug → longer stop → reconnect wired CarPlay with XM playing → explicitly resume** worked: audiobook audio took over the car speakers without restarting Arrify. This closes that reported scenario as user-reported physical success, not an exhaustive reconnect guarantee. Exact build/device/OS were not recorded. This was not an abrupt unplug test.

Also pending complete recorded acceptance: older-OS fallback, prolonged suspension, Wi-Fi departure/return, lost pushes, receiver/group changes, other apps' audio, offline downloaded books, account/owner changes. Earlier reports of working native controls and intermittent audiobook controls are partial observations, not a passed matrix. Automated qualification (93 core + 211 app tests/device and UI partitions) cannot establish hardware audio routing.

## Gaps and next sprint

See [gap register and proposed handoff](NEXT-SPRINT.md). Historical release notes remain immutable snapshots. Earlier prototype and candidate language in design documents is superseded by this dated state where inconsistent.

## Release operations

Qualification must match the reviewed source/tree and required cases; build numbers require fresh inventory and reservation. The exported app and provisioning profiles must satisfy existing signing/CarPlay/push checks. Upload, processing, beta review and verified group availability are separate milestones.

Register real worker state during release setup, never fake a production release. The private operator command is `python3 "$MONITOR_DIR/register.py" --id "arrify-$BUILD" --title "$TITLE" --state "$ABSOLUTE_STATE_FILE" --service "arrify-testflight-$BUILD.service"`. Set variables from the actual release; the private monitor README supplies the installation path. Registration does not start or retrofit a worker.

Monitor collection timestamps and worker timestamps are distinct. Stale feeds must remain visibly stale; upload success never means available to testers. Black Magic remains disabled; documentation work does not change it.

Recovery must reconcile receipts and pending mutations before retrying. Preserve successful qualification only after proving source/tree equivalence and all required checks; do not weaken gates or blindly replay an upload. PR117 repaired an exact-count parser after additional tests passed; it did not waive tests. Preserve private server overlays and rollback receipts. Database compatibility must be checked before image rollback; never overwrite newer account/progress data with an old snapshot casually.

## Authoritative references checked 2026-12-03

- [Apple Media Intents](https://developer.apple.com/documentation/MediaIntents): iOS/iPadOS 27+, Siri audio search via App Intents; older-system strategy requires separate evaluation.
- [Apple CarPlay Now Playing](https://developer.apple.com/documentation/carplay/cpnowplayingtemplate): supports Up Next and app-specific controls; does not guarantee any arbitrary custom layout.

## Reconciliation notes

Corrected the interpretation of prototype scope, read-only remote controls, candidate release status, queue editing, verified server routing and persistent audiobook downloads. Original handoffs and release notes are historical evidence, not live status. Exact hardware/build attribution and the full physical matrix remain unresolved; do not infer them from CI.
