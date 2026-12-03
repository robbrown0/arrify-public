# Native CarPlay

Build 61 introduced native CarPlay and is available to internal and Friends & Family
testers. This follow-up uses Channels, Audiobooks, Playlists and Liked Songs with
Apple's artwork-based CarPlay templates. Phone and CarPlay share one AppModel, API session and existing
players. Connecting, disconnecting or browsing CarPlay does not activate audio,
take playback ownership, select a route or issue a playback command.

The app minimum remains iOS 18. Local music and audiobook system controls use
their existing MPNowPlayingSession objects. The NowPlaying remote extension stays
separate: native remote controls require iOS/iPadOS 27.2.1; earlier supported
systems retain the Live Activity fallback and the same local-verification rules.
CarPlay browsing is for the connected iPhone's existing playback, not a new remote
casting protocol. Other-device ownership still requires the existing explicit
Play Here flow, while safely parked. No new automatic takeover is introduced.

Channels and Playlists use large artwork tiles on iOS 26 and later, with
captioned cover rows on Audiobooks Home for Continue Listening and Recently Added.
Library opens the complete audiobook collection; Downloaded retains offline access.
Liked Songs uses compact artwork rows. The connected vehicle controls final sizing
and layout. Older supported systems retain artwork-based list navigation. Phone and
iPad layouts are unchanged. Native CarPlay supplies its own Now Playing interface
and supported system MiniPlayer; the app does not imitate them with custom UI.

Known SiriusXM channels use bundled, full-color official tile artwork only in
CarPlay; provenance and hashes are recorded in CARPLAY-ARTWORK-PROVENANCE.json.
There are no runtime requests to SiriusXM, and phone/iPad artwork is unchanged.
Other artwork uses the existing authenticated, account-scoped bounded cache. Missing art
gets a readable symbol fallback; images are sized for the car display. Page changes,
disconnection, and account changes fence late loads. Vehicle limits and pagination
must retain access to every item, including on restrictive displays. The app never
exposes authenticated artwork URLs through a public endpoint.

Local audiobook progress and preferences restore before selection without waiting
for optional provider reads. Downloaded playback uses the existing offline path.
Music collection actions use the existing full-source Play/Shuffle methods;
individual rows use existing track selection. Native Now Playing gets metadata and
commands from the retained music/book sessions, including configured book skips.
No separate queue, player, skip handler, or artwork credential is introduced.

The Connection button reports the existing coarse local/public/disconnected
server status. It does not expose server URLs, identify an AirPlay receiver or
change networking. Generic AirPlay remains the honest fallback when the playing
device's public route API does not return a receiver name. No route discovery or
private API is added.

## Related fixes

- Replacing the local audiobook AVPlayer also rebinds its retained system media
  session. A fresh session reinstalls the existing command methods and configured
  intervals, retiring the old command center; replacement alone cannot
  resume audio. Playback/recovery algorithms remain unchanged.
- Settings separates an Arrify remote-connection failure from the availability of
  Apple's system controls. Retry uses existing authorization and fresh LAN proof.
  This does not claim that a screenshot establishes the underlying failure cause.
- Shared restoration, account-generation fences and cancellable CarPlay tasks
  prevent stale work from repopulating another account's presentation.

## Wired CarPlay reconnect

The user reported successful audiobook playback followed by car-off/unplug/dinner,
then playback progress with XM still owning the speakers after wired reconnection.
Force-quitting and reopening restored output. The code had a stale activation cache:
book route loss paused playback without invalidating the earlier session activation.

The correction invalidates old activation on route departure/arrival and before an
explicit book play/resume. iOS 27's inactive-session notification also invalidates
cached and pending activation. Actual setActive remains in the authorized playback
path; browsing, reconnecting, and notifications never activate audio themselves.
System activation failure must leave paused, retryable state. This preserves the
existing interruption-resumption policy rather than migrating the entire player.

This closes a concrete lifecycle gap, but XM/head-unit audio focus cannot be proved
by simulator tests. Repeat the user's car-off/unplug/reconnect sequence on hardware.

## Signing and deployment gates

Only the main app requests `com.apple.developer.carplay-audio`. Extension
entitlements and account/scoped-grant Keychain boundaries are unchanged. The
archive and exported app/profile checks require CarPlay alongside the existing
push and extension assertions. A successful unsigned compile is insufficient.

Apple's managed-capabilities account guide explicitly supports CarPlay automatic
signing with Xcode 15+, despite manual-profile wording in the CarPlay setup guide.
Preserve the existing cloud-managed distribution workflow. Verify the actual
exported profile and signature before release; do not replace signing identities,
revoke profiles or claim portal approval alone qualifies the IPA. Signature
integrity, signing-certificate authorization, team, exact bundle/build identity,
profile expiration/type, push and CarPlay entitlements are checked before upload.
Xcode-managed profiles may not appear in the account inventory; an incomplete
development-profile inventory does not establish that the distribution IPA fails.
The protected `carplay-profiles.yml` workflow audits first. Its optional refresh
preserves existing certificate/device scope and retains original profiles.

No server migration is required for this candidate. Existing production/review
server adaptations are untouched. Keep build 61 available. Backout is the previous
app build; any newly created profiles can remain unused without revoking originals.
Register a real release/build and worker with the Release Monitor during release
setup, then use existing qualification, signing and TestFlight distribution gates.
The intended audience is internal and Friends & Family after readiness; upload
success does not establish tester availability.

## Required acceptance for this follow-up (not yet performed)

- CarPlay cold launch and phone-already-open launch; large Channels/Playlists art,
  audiobook Continue Listening/Recently Added and full Library, liked-song art; pagination
  in both directions; long titles and vehicle display limits; selection completion.
- Native Now Playing metadata/artwork; music play/pause/seek/skip; audiobook
  resume and user-configured skip intervals; downloaded books with no network.
- Car off with iPhone unplugged for a dinner-length stop, reconnect wired, XM
  playing, explicitly resume the book: sound must take over without a force-quit.
  A denied activation must show paused/retry state rather than advancing silently.
- Locked iPhone, wired/wireless CarPlay where available, disconnect/reconnect,
  receiver changes, interruption and explicit resume without unintended playback.
- Sign out/account switch during loading; unavailable server; late reads after
  disconnect; existing ownership conflict without implicit takeover.
- Other apps playing audio during browsing/connection: no pause, activation,
  volume or route changes until explicit authorized Arrify playback.
- iPhone and iPad local audiobook controls after player recovery/reset; older-OS
  remote fallback; 27.2.1 native remote card; warning/retry and duplicate prevention.
- Development installation and distribution-signed build appear in CarPlay with
  the approved entitlement. Simulator/native compile evidence cannot replace this.

## Apple contracts reviewed

- [CarPlay setup and provisioning](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development)
- [Initial scene and manifest](https://developer.apple.com/documentation/carplay/building-your-apps-initial-carplay-interface)
- [Tab hierarchy](https://developer.apple.com/documentation/carplay/cptabbartemplate)
- [Vehicle item limits](https://developer.apple.com/documentation/carplay/cplisttemplate/maximumitemcount)
- [Asynchronous item completion](https://developer.apple.com/documentation/carplay/cplistitem/handler)
- [Navigation completion and stack depth](https://developer.apple.com/documentation/carplay/cpinterfacecontroller/pushtemplate(_:animated:completion:))
- [Native Now Playing](https://developer.apple.com/documentation/carplay/cpnowplayingtemplate)
- [Player-bound media sessions](https://developer.apple.com/documentation/mediaplayer/mpnowplayingsession)
- [Cloud-managed signing](https://developer.apple.com/help/account/certificates/cloud-managed-certificates/)
- [Automatic provisioning with managed capabilities](https://developer.apple.com/help/account/reference/provisioning-with-managed-capabilities/)
- [Provisioning profile authorization](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)

## Screenshot evidence

Apple's current iOS 27 testing guide requires an iPhone connected to a Mac for
CarPlay Simulator, opened through Device Hub. Hosted iPhone/iPad simulator tests
exercise app code and template models but cannot establish rendered CarPlay UI or
physical audio-focus behavior. No connected iPhone/Mac is available in this release
environment. Obtain actual screenshots from a connected setup or the test vehicle;
do not label mockups, phone screenshots, or template assertions as CarPlay captures.

Additional current references:
- [Image rows and display limits](https://developer.apple.com/documentation/carplay/cplistimagerowitem)
- [Native artwork presentation styles](https://developer.apple.com/videos/play/wwdc2025/216/)
- [Session activation](https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive(_:options:))
- [Audio route changes](https://developer.apple.com/documentation/avfaudio/responding-to-audio-route-changes)
- [iOS 27 session lifecycle](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions)
- [Current CarPlay Simulator requirements](https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator)
