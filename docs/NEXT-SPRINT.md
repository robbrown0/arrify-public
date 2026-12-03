# Proposed sprint: reliable listening and hands-free control

Proposal only; no implementation authorized by this document. Baseline: [current state](CURRENT-STATE.md).

## Prioritized gap register

| Priority/type | Finding | Next action |
| --- | --- | --- |
| P1 unverified | Older-system remote fallback and broader reconnect coverage | Paused wired reconnect has user-reported success; record build/OS for expanded tests |
| P1 enhancement | Remote status may appear inconsistent with system controls | Audit session-specific messages and expiry |
| P1 missing | Catalog-aware Siri and discoverable Shortcuts | Resolve authorized server catalog; evaluate modern Media Intents and older SiriKit |
| P2 enhancement | Bookmarks already exist | Audit offline persistence, naming, duplicate prevention and CarPlay access |
| P2 missing | Persistent offline music | Separate future design; current read-ahead is insufficient |
| P2 missing | Native playlist rename/delete/remove/reorder | Reuse server authorization; distinguish queue editing |
| P2 enhancement | CarPlay Up Next, chapter and speed/bookmark actions | Supported templates only; physical acceptance |
| P2 missing | Audio-content checksum verification | Server content digest plus client verification; source decoding remains separate |
| P2 enhancement | Download storage/network policy | Audit quotas, Wi-Fi-only preferences and repair UX |
| P2 unverified | Native gapless/normalization parity | Measure transitions; web/server sound support is not native parity |
| Platform limit | Generic selected AirPlay name | Preserve actual owner-reported name; never infer selected speakers from discovery |
| Optional | Lyrics, EQ, widgets, Watch, podcasts | Defer; independently scope and validate |

## Implementation entry points

- `ios/App/PlaybackCoordinator.swift`: reuse existing play/send/seek and ownership paths.
- `ios/App/AudiobookStore.swift`: reuse book playback, bookmark, progress and preference methods.
- `ios/App/AudiobookViews.swift`: existing bookmark/chapter/speed/sleep UI.
- `ios/App/CarPlaySceneDelegate.swift`: shared app model, catalog pages and system Now Playing.
- `ios/Shared/RemotePlaybackIntent.swift`: nondiscoverable Live Activity intent; not catalog-aware Siri support.
- `ios/RemoteMedia/ArrifyRemoteMedia.swift`: remote extension boundary; do not broaden credentials.
- `ios/App/PerformanceDiagnostics.swift`: bounded delayed diagnostics.
- `ios/Sources/ArrifyCore/APIClient.swift`: existing authenticated API operations.

First measure tap-to-progress, artwork load, command latency and foreground recovery, memory and request counts under fixed conditions. Distinguish progress from audible output. Optimize demonstrated redundant work, not the playback engine speculatively.

Proposed voice scope: play server channel, playlist, liked songs, named book, or resume current book. Handle ambiguity, unavailable content, sign-out, offline books and ownership conflicts explicitly. Never blindly replay ambiguous commands. Questions: older-OS voice support, locked-device authentication behavior, offline bookmark synchronization semantics, and supported CarPlay bookmark presentation need investigation.

Acceptance: independent second review before tests; stale/account/owner/track fences; duplicate bookmark prevention; existing playback and release gates unchanged; no silent audio, controller activation or unrelated app audio changes. Physical iPhone/iPad/CarPlay checks must cover voice resolution, suspension, calls, reconnect, offline books, network departure and other-app audio. Record simulator separately. No performance claim without comparable measurements. Internal testing precedes broader beta after hardware evidence; no automatic release is requested here.
