# Native CarPlay candidate

This candidate adds Stations, Audiobooks, Playlists and Liked Songs using Apple's
CarPlay templates. Phone and CarPlay share one AppModel, API session and existing
players. Connecting, disconnecting or browsing CarPlay does not activate audio,
take playback ownership, select a route or issue a playback command.

The app minimum remains iOS 18. Local music and audiobook system controls use
their existing MPNowPlayingSession objects. The NowPlaying remote extension stays
separate: native remote controls require iOS/iPadOS 27.2.1; earlier supported
systems retain the Live Activity fallback and the same local-verification rules.
CarPlay browsing is for the connected iPhone's existing playback, not a new remote
casting protocol. Other-device ownership still requires the existing explicit
Play Here flow, while safely parked. No new automatic takeover is introduced.

Audiobooks offer Continue Listening, Downloaded and Browse. Local progress and
preferences restore before selection without waiting for optional provider reads.
Downloaded playback uses the existing offline path. Music collection actions use
the existing full-source Play/Shuffle methods; individual rows use existing track
selection. Native Now Playing gets artwork, progress and supported commands from
the retained music/book system sessions, including configured audiobook skip
intervals. No separate queue, player, skip handler or artwork credential exists.

Vehicle row limits are respected before content is rendered. Local paging retains
every returned occurrence; server pages carry their revision/cursor, with previous
navigation. Very restrictive displays show a limited-browsing message instead of
silently hiding content or navigation. Music cursor history is bounded to 128
server pages; returning to the category/refresh starts at the beginning. Read
failures offer explicit retry and are never retried as playback mutations.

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
server adaptations are untouched. Keep build 60 available. Backout is the previous
app build; any newly created profiles can remain unused without revoking originals.
Register a real release/build and worker with the Release Monitor during release
setup, then use existing qualification, signing and TestFlight distribution gates.
The intended audience is internal and Friends & Family after readiness; upload
success does not establish tester availability.

## Required acceptance (not yet performed)

- CarPlay cold launch and phone-already-open launch; four categories; pagination
  in both directions; long titles and vehicle display limits; selection completion.
- Native Now Playing metadata/artwork; music play/pause/seek/skip; audiobook
  resume and user-configured skip intervals; downloaded books with no network.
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
