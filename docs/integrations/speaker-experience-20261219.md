# Speaker experience audit, 2026-12-19

Arrify must follow a user's authorized playback destination by stable device and
group identity. Room names are labels. A renamed speaker, a different household,
or a preferred speaker behind an Echo must not require a code change.

The current custom Alexa skill is useful, but it is not equivalent to a native
music-provider integration. The broader experience remains incomplete. This audit
records a qualified compatibility change separately from a native-queue hardware
prototype and the integrations still needed for a public cross-platform claim.

## Living Room stop and missing details

At 21:48:53 UTC, Living Room reported starting an Arrify item. At 21:48:54 the
gateway returned `AudioPlayer.Play` with `ENQUEUE`. At 21:56:33 the renderer
reported `PlaybackFinished`; no next audio request or next start followed. The
service remained healthy with zero container restarts and no kernel OOM event
in the incident window. These checks do not provide historical CPU/memory
pressure measurements. The evidence supports a Sonos queue progression failure,
rather than an Arrify server outage.

Living Room was absent from a two-room LAN continuity allowlist. The replacement
discovery mode finds the household without a room/IP list, refreshes topology,
and targets only group coordinators. Discovery alone grants no playback control:
the same signed-item, linked-account, fresh-finish, source-change and ambiguous
destination checks remain required. An expired native route reports unavailable
instead of issuing a competing Alexa start.

The initial Sonos observation held the Arrify audio URI but no title, artist or
artwork. Reconstructing the gateway's current directive from its cached item
included all four documented Alexa screen metadata fields. This is a metadata
handoff gap. Amazon describes these fields for Alexa screens and explicitly says
they are not shown in the Alexa app; it does not promise a Sonos or Apple remote
player presentation. [AudioPlayer reference](https://developer.amazon.com/en-US/docs/alexa/custom-skills/audioplayer-interface-reference.html)

The iPhone screenshot is a remote Sonos/Alexa session. It is not evidence that
Arrify's local iPhone metadata publisher failed. Receiver-side details and the
remote Control Center view need separate validation.

## Platform paths

| Platform/output | Appropriate path | Current evidence or missing work |
| --- | --- | --- |
| Echo, Dot, Studio, Show, Spot | Existing custom AudioPlayer; native Music Skill API for full service behavior | Protocol regression tests; no independent physical Echo-output qualification. Keep screen metadata and unique occurrence tokens. |
| Echo with Bluetooth/line-out speaker | Echo retains queue ownership; accessory receives audio | Test output disconnection and reconnection. This is a different path from preferred Wi-Fi Sonos. |
| Alexa built into Sonos; Echo with preferred Sonos | Sonos native content service/queue and authorized household control; LAN continuity as compatibility support | Office Move and Sonos One available. Automatic LAN discovery removes room-specific coverage. Native queue prototype passed receiver tests below. |
| Bose smart speakers/soundbars | Device-advertised Alexa AudioPlayer, supported service integration, or AirPlay/Bluetooth | No Bose hardware qualification. Bose documents feature and grouping differences from Echo. |
| Denon/Marantz HEOS | HEOS connected-speaker integration or available AirPlay/Bluetooth route | Alexa support is through the manufacturer's speaker skill; no Arrify-specific HEOS adapter or hardware qualification. |
| Bluesound/NAD/BluOS | BluOS-specific service/control integration or AirPlay/Bluetooth | BluOS has its own voice-control model and per-player setup. No Arrify native BluOS integration. |
| HomePod/mini, Apple TV, AirPlay receivers | Native Arrify iOS AirPlay; evaluate Siri/HomePod integration separately | These do not execute an Alexa custom skill. Existing local iOS playback/session metadata applies to AirPlay; remote speaker sessions need separate integration. |
| Roku TV/player/Streambar | AirPlay on compatible models; native Roku app for standalone Arrify playback | Roku's Alexa skill provides device/app controls, not a general AudioPlayer music endpoint. No Arrify Roku app exists. |
| Google Nest/Home and Cast devices | Cast sender/receiver with media metadata and queues, or supported Bluetooth output | No Arrify Cast integration exists. Do not advertise direct voice/Cast support based on Bluetooth success. |
| Fire TV, Alexa phone app and other Alexa products | Actual advertised interfaces and supported output route | A conversational answer, Alexa branding or a display does not establish music-renderer capability. |

Primary platform references: [Amazon connected speakers](https://developer.amazon.com/en-US/alexa/devices/speakers/cloud-controlled-speakers),
[HEOS/AVRs](https://developer.amazon.com/en-US/alexa/devices/speakers/cloud-controlled-soundbars-avrs),
[Sonos Alexa setup](https://support.sonos.com/en-us/article/set-up-an-amazon-alexa-device-to-control-sonos),
[Bose Alexa differences](https://support.bose.com/article/lifestyle-ultra-speaker-using-amazon-alexa?language=en_CA),
[BluOS Alexa](https://support.bluos.net/hc/en-us/articles/360009439514-Control-BluOS-with-Amazon-Alexa),
[HomePod](https://support.apple.com/guide/homepod/play-music-podcasts-and-more-apd3399d3179/homepod),
[Roku Alexa](https://support.roku.com/article/360017961074),
[Roku AirPlay](https://support.roku.com/article/screen-mirror-your-apple-device-with-airplay),
[Google Cast media](https://developers.google.com/cast/docs/media).

## Native Alexa music-provider work

Amazon's current documentation permits public music skills in the United States.
Radio/podcast preview restrictions should not be generalized to music. A Music
Skill uses Lambda and the music search/queue interfaces, rather than the current
custom skill's HTTPS AudioPlayer endpoint. Minimum functionality includes
`GetPlayableContent`, `Initiate`, and `GetNextItem`; Previous and other controls
must be implemented for the intended experience.
[Build steps](https://developer.amazon.com/en-US/docs/alexa/music-skills/steps-to-create-a-music-skill.html)

A provider migration needs catalog/entity mapping, stable queue occurrences,
metadata, account linking to each person's Arrify server, playback reporting and
revocation. Keep account authorization separate from the voice device and actual
renderer. Do not make global speaker names or a shared server account select a
user's queue. Use Amazon's queue context and request identity to fence controls.
[Search interface](https://developer.amazon.com/en-US/docs/alexa/device-apis/alexa-media-search.html),
[audio queue interface](https://developer.amazon.com/en-US/docs/alexa/device-apis/alexa-audio-playqueue.html)

Catalog ingestion is a material product/privacy dependency for personal servers.
Amazon's catalogs train entity resolution and are shared between development and
live skill versions. Do not upload private playlist names, server URLs or library
contents silently, or assume arbitrary private names resolve without catalog
work. Preserve the functioning custom skill while the native provider is built
and qualified; do not recreate an empty conflicting music draft.
[Catalog lifecycle](https://developer.amazon.com/en-US/docs/alexa/music-skills/upload-catalogs.html)

Use the user's established pronunciation, R. F. I., in invocation modeling and
examples. Native music skills support aliases; qualification must include Alexa+
and ordinary Alexa because Amazon documents an additional Alexa+ enablement
support path when needed. Do not tell users to disable Alexa+ as the product fix.
[Voice modeling](https://developer.amazon.com/en-US/docs/alexa/music-skills/understand-voice-modeling.html),
[music skill troubleshooting](https://developer.amazon.com/en-US/docs/alexa/music-skills/troubleshooting.html)

The operator has created AWS and Sonos Developer accounts. AWS access to the
dedicated Arrify Music project and its management account has been verified;
Northern Virginia is available for Lambda and CloudFormation in that project.
The other member accounts retain their original regional restrictions. The
existing Alexa developer account is separate.

An opt-in [native Music adapter and queue backend](alexa-native-music.md) now
implements the minimum search/initiate/next protocol plus Previous and expired
item refresh. It is development infrastructure with explicit remaining release
gates. No native provider publication or catalog upload is implied by these
protocol tests.

## Native Sonos service and queue

The supported long-term path is a Sonos content integration with per-user linking
and household authorization, then native queue/playback metadata. Sonos documents
content-service integration as a prerequisite for content partners using its
Control API. The service needs a Sonos Developer account, integration registration
and release validation. It must work with an internet-hosted Arrify server and
must not require LAN access or a publisher-maintained IP list.
[Content services](https://docs.sonos.com/docs/content-service-get-started),
[Control API prerequisites](https://docs.sonos.com/docs/control-sonos-players),
[authorization](https://docs.sonos.com/docs/authorize)

A native cloud queue supplies track, artist, album, art and duration with unique
occurrence IDs, not merely an opaque MP3 URL. Implement window/version/context
and playback reporting, expiring authorization, continuous channel expansion,
finite playlist endings and real capabilities for Next, Previous and Seek.
Associate the queue with the authorized household/group, not its display name.
[Cloud queue](https://docs.sonos.com/docs/cloud-queue-play-audio),
[playback objects](https://docs.sonos.com/docs/playback-objects)

Subscribe to session, playback and metadata changes. Another app, TV audio or
user source selection can evict an Arrify session. Relinquish control immediately;
never automatically recreate a session and fight another source. Room/group
changes must update the actual coordinator identity.
[Playback sessions](https://docs.sonos.com/docs/playback-sessions),
[discovery](https://docs.sonos.com/docs/discover)

`loadStreamUrl` is for live radio. A generated song-by-song channel or playlist
must use a real queue, preserving skips and track metadata; do not label an
on-demand track list as a live stream to avoid implementing queue semantics.
[Stream URL API](https://docs.sonos.com/reference/playbacksession-loadstreamurl-sessionid)

Hardware feasibility was checked on Office with separate, nondefault native
Sonos queues and generated MP3 tones. Two extended runs each naturally advanced
through twelve items, at twelve and thirty seconds per item. The receiver
returned title, artist, album, artwork and duration. Earlier Next, Previous,
pause/resume and a six-second seek were confirmed by read-back. The user then
confirmed the full title/artist/album/artwork/timeline UI in the iPad remote
player, with a screenshot. This does not establish iPhone presentation or a
spoken Alexa path. The household default queue was not cleared; each test stopped
and cleared only its own nondefault queue afterward.

The opt-in [native Sonos service](sonos-native.md) now implements household linking,
SMAPI browse/search/metadata/media, native on-demand queue content, and programmed
radio windows/reporting. It is development infrastructure pending registered
service and voice qualification. SOAP feasibility probes, protocol tests and
screenshots do not establish a production Cloud Queue integration or a public
native service release.

## Apple system controls

Keep native local playback on `MPNowPlayingInfoCenter` and remote command APIs.
Those belong to the app's local playback session; writing local metadata does
not automatically repair a Sonos-owned remote session.
[MPNowPlayingInfoCenter](https://developer.apple.com/documentation/mediaplayer/mpnowplayinginfocenter),
[AirPlay](https://developer.apple.com/documentation/avfoundation/supporting-airplay-in-your-app)

Apple also documents remote media session extensions for external devices, with
remote content, capabilities, commands and server push updates. The symbol's
availability is iOS/iPadOS 27.0. Evaluate this as an explicit Arrify remote-session
feature with device-scoped authorization and revocation; it needs an app/extension
build and physical acceptance. Arrify already has a remote media extension for
its authenticated peer playback, including local presence proofs. That path does
not currently authorize or discover a Sonos-owned session. Do not bypass those
proofs or publish fake local playback to fill this gap. No Sonos remote-session
extension was shipped in this change.
[Remote sessions](https://developer.apple.com/documentation/nowplaying/publishing-remote-media-sessions),
[extension availability](https://developer.apple.com/documentation/nowplaying/remotemediasessionextension)

## Acceptance before claiming a premium experience

For each advertised protocol/output, verify initial metadata and every change,
artwork loading, duration/progress, native app and physical controls, bare voice
controls, explicit skill controls, routines and device targeting. Play a finite
playlist naturally to its final stop and a channel for at least 30 minutes across
several transitions. Include duplicate tracks, pause/resume offsets, Next/Previous,
seek, shuffle/loop, unavailable media, link revocation, restart and source takeover.

Repeat with a renamed/new device, a group and coordinator changes, two concurrent
rooms, a second account/household and an off-LAN server. Check iPhone locked and
background behavior. Distinguish received requests, downloaded bytes, physical
renderer state, audible playback and UI presentation in the evidence. Hardware
that was unavailable stays unqualified; protocol tests do not establish universal
brand support. [Sonos evaluation guidance](https://docs.sonos.com/docs/test-your-service)
