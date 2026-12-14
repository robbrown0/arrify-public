# Song identification — build 83 preparation

Use public ShazamKit to identify music from Home → Identify song or the Home Screen app-icon menu. Invoking either action starts a single attempt immediately after local account restoration. Resume Music and Resume Audiobook retain their existing cache/ownership checks. Recognition itself needs no Arrify server change. The account-sync follow-up adds the matched-history API described in [account sync and voice search](account-tags-voice-search.md).

The result is automatically saved to Library → Tagged songs in newest-first order, scoped to the current Arrify account on this device. Identifying the same recording refreshes its discovery date. The app does not copy a recognized song into its music downloads. Only exact normalized title-and-artist catalog matches expose Arrify playback, Like and playlist controls; users can search manually for other versions. A catalog timeout cannot prevent saving the recognition result.

## Capture and storage

- `SHManagedSession.result()` owns recording and signature generation. Do not call `prepare()` at launch: it starts prerecording. Do not change the shared playback session, route or player to begin identification.
- Request microphone access only for an explicit identification action. Cancel recording immediately after the single result, Cancel/Done, a phone/audio interruption, backgrounding, account changes or a 30-second deadline. Returning to the foreground does not restart the microphone.
- A newly invoked app-icon Identify action may wait up to 30 seconds for the app to become active. Cancellation, a playback command or an account change discards that pending intent. An ordinary foreground transition never queues an identification attempt.
- Shazam receives an irreversible song signature, not a playable recording. Arrify's backend never receives microphone audio or signatures. Do not include song metadata, signatures or route names in diagnostics.
- If Shazam returns a valid signature after an unsuccessful request, keep it as a pending tag. Retry uses `SHSession.result(from:)`, with no new recording. Keep at most 20 pending signatures, each at most 1 MiB; do not silently evict an earlier capture. Definitive no-match results remain removable in history and are not retried repeatedly.
- Account-scoped history is atomic and file-protected. An unreadable history file is preserved, and a new result must not claim it was saved if the write failed. Account deletion erases this local history. Signing out hides it without modifying the user's Shazam library.

## Apple integration and identity

Saving to Arrify is automatic. The separate **Add to Shazam library** action explicitly opts into adding that song through `SHLibrary.default.addItems`. The UI explains that this also stores the song in the user's Shazam/iCloud library. Arrify history does not automatically read or import the user's cloud history. Build83 stored Arrify history locally; the account-sync follow-up migrates that history and synchronizes matched metadata across Arrify devices. Pending signatures remain device-only. See [account sync and voice search](account-tags-voice-search.md).

Recognized songs with an Apple Music URL include a corresponding link using Apple's unmodified Listen on Apple Music badge, including history rows. Source badge: https://marketing.services.apple/mdsa/assets/storage/blobs/images/6408fe79bf4a430007e6828b/en-us-large@1x.png . Its approved usage is documented in the [Apple Music Identity Guidelines](https://marketing.services.apple/apple-music-identity-guidelines).

Enable **ShazamKit** under **Certificates, Identifiers & Profiles → Arrify App ID → App Services** before testing live catalog recognition. This is an App ID service, not a `com.apple.developer.shazamkit` code-signing entitlement. Do not add an invented entitlement or a developer token to the app.

## Validation and release gate

Unit tests exercise coalescing, contextual microphone use, cancellation, deadlines, backgrounding, account fences, durable matches/pending signatures, capacity, corrupted storage, deletion revisions, conservative catalog linking and explicit cloud opt-in. Deterministic UI fixtures cover Home access, recording/cancellation, matched and pending history, permission guidance and large text on both device families. These fixtures make no live Shazam or microphone calls.

Physical-device validation is still required: live recognition on iPhone and iPad; denied/revoked microphone permission; phone-call interruption; offline capture/retry; speaker, Bluetooth and AirPlay playback coexistence; locked/background cancellation; and optional Shazam/iCloud saving. Preserve the existing local-file playback and route while testing. Verify App ID service configuration before claiming a service failure is a network failure. Build 83 is internal-only preparation; external beta remains build 79.

## Apple sources

- [ShazamKit HIG](https://developer.apple.com/design/human-interface-guidelines/shazamkit) — microphone scope and explicit cloud-library opt-in.
- [SHManagedSession](https://developer.apple.com/documentation/shazamkit/shmanagedsession) — managed capture and cancellation.
- [WWDC23: Create a great ShazamKit experience](https://developer.apple.com/videos/play/wwdc2023/10051/) — preparation prerecords; modern library access is specific to the app's additions.
- [SHLibrary.addItems](https://developer.apple.com/documentation/shazamkit/shlibrary/additems(_:)) — numeric Shazam IDs and write failure behavior.
- [Enable ShazamKit for an App ID](https://developer.apple.com/help/account/services/shazamkit) — required App Services setup.
- [Home Screen quick actions HIG](https://developer.apple.com/design/human-interface-guidelines/home-screen-quick-actions) — short, predictable high-value actions.
- [Developer Program License Agreement, ShazamKit](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/) — corresponding Apple Music links.
