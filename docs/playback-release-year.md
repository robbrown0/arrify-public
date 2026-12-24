# Release years in music playback

Music playback displays the original title followed by a known recording year,
for example `Everybody Wants to Rule the World (1985)`. The feature is automatic;
there is no additional preference. Missing or invalid years leave the original
title unchanged. An existing terminal year is retained without adding another
year, including when it differs from the supplied metadata.

## Metadata and identity

The library derives an optional integer `release_year` in its existing in-memory
catalog snapshot. It prefers a valid researched recording first-release date,
then cached original-release file tags. An invalid higher-priority date does not
hide valid original-tag evidence. Ordinary album/release dates alone are not
accepted, even when the title does not identify a compilation or remaster:
an unmarked reissue can carry a newer edition date. Ambiguous dates remain absent
until suitable original-recording evidence exists. The existing catalog research
service can supply that evidence independently of playback.

This reuses the existing research and tag-cache services. It adds no playback-time
external request, file scan, database migration or per-playback database lookup.
Existing background catalog refreshes incorporate updated cached evidence.
The feature does not rename media, write embedded tags, or append years to
canonical stored titles. Search keys, voice matching, IDs, media revisions,
favorites, history, acquisition and queue order continue to use existing data.

The optional field travels separately from `title` in native catalog, track,
queue, streaming-manifest and explicit-download metadata. Older clients ignore
the field; new clients accept its absence from older servers. Completed cache
metadata and downloaded-song records preserve the optional year through Codable
round trips, without persisting streaming credentials or changing file identity.
Previously saved metadata without a year remains usable; no year is fabricated
while offline. A server metadata refresh is required to obtain missing evidence.
When an existing manifest supplies a changed year for the exact same completed
cache file, the cache refreshes and persists that display field without fetching
or rewriting audio. Corrections and removals survive relaunch; unchanged years
do not cause additional index writes. Other track metadata and file identity
remain unchanged.
Downloaded queues also refresh only the year when all other metadata and byte
identity match, retaining the saved cursor, order, occurrence and queue ID. A
separate optional year revision updates the saved display metadata once, without
turning a metadata correction into a playback or ownership transition.

## Display boundaries

| Surface | Implementation |
| --- | --- |
| iPhone/iPad full and mini player, queues, downloaded music | `Track.playbackTitle`; constrained music views prefer middle truncation when a year is available |
| Apple lock screen / Control Center / CarPlay Now Playing | Music Now Playing metadata uses the presentation title; metadata publication signatures include the year |
| CarPlay song rows | The shared presentation title; playback and selection still use the same track IDs |
| AirPlay receiver metadata | `ReceiverMetadata.make(track:)`; artwork updates reconstruct the year-bearing title from the current track |
| Remote controls / native remote-media extension | Server music attributes use the formatted bounded title; audiobook attributes remain on their separate path |
| Live Activities | Server push payloads and client updates retain a complete year within the existing title limit; music cards and the expanded Dynamic Island prefer middle truncation, while audiobook rendering stays unchanged |
| Native Sonos SMAPI and generated channel/finite Cloud Queues | Formatting at metadata serialization; 76-character queue names retain the complete year |
| Sonos metadata refresh | The existing bounded window version fingerprint includes per-track years; changing a year does not change queue/context/occurrence IDs |
| Alexa custom AudioPlayer and locally owned Sonos metadata | Display metadata uses the formatted title; canonical matching and existing spoken responses are unchanged |
| Optional native Alexa Music adapter | Display and speech fields are separate: the display includes the year and the speech field retains its canonical name |
| Web full/mini player, queue and Media Session | Shared `ArrifyListening.trackTitle`; the dock can shorten the name while retaining the year |
| PartyQueue host/guest and TV display | The optional field is retained and formatted for current/upcoming music |

Bounded protocol fields shorten the song name with an ellipsis before the year.
An original title without a usable year follows its existing protocol bounds.
Receiver/system UI can still impose its own truncation rules. Audiobook and
podcast metadata are not routed through these music display adapters.

## Integration and rollout

This feature retains the two original PR #189 commits on top of PR #187:
`1af9606123b1bfcb9cbf3802931bc17b26ed6e59` and
`45b6cd2463c2a742c779d2817a8329914babdd23`. Follow-up corrections remain on
the same branch. The Sonos authentication, account, native-handoff, continuity
and ownership implementations are preserved. The independent provider-pacing
PR #188 is not incorporated by this feature.

Server and native releases are separate:

- **Backend deployment:** required for deriving/serving years, web/PartyQueue,
  Alexa/Sonos display metadata, and server-generated remote/push attributes.
- **New iPhone/iPad TestFlight build:** required for native Now Playing, mini
  player/queue, local system/AirPlay metadata and cached/downloaded presentation.
  Installing a backend update alone does not update an installed native binary.
- Existing Sonos registrations and account links are reused. No relink or media
  retagging is required. Existing radio metadata refreshes through normal queue
  version checks; firmware may retain an already loaded item temporarily.
- Production currently has private code overlays, including a library collection
  read fix and search aliases. Before rollout, reconcile the release-year library
  patch with the effective library overlay and preserve other effective files,
  mounts, configuration, secrets and account databases. A new image alone must
  not leave an old mounted library hiding the feature, or remove unrelated fixes.
- Follow `RELEASE-BASELINE.md`, exact-source server qualification, immutable
  artifact inventory, database compatibility checks, and native iPhone/iPad
  qualification/signing/distribution procedures. A passing source review or
  simulator run does not establish physical speaker/CarPlay acceptance.

Validation covers original/missing/invalid dates, remasters and compilations,
existing year suffixes, bounded titles, unchanged file bytes/mtime and canonical
titles, cached/downloaded serialization, year changes between tracks, delayed
artwork, Alexa display-versus-speech, and Sonos version/occurrence stability.
Exact test results and physical/deployment status belong in the integration
receipt rather than being inferred from this implementation document.
