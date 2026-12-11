# Player timers and Siri

Music: open the full player, More options, Sleep timer. Audiobooks: tap the labeled Sleep timer or Speed control below playback. Both use native selection sheets with checkmarks and full-width touch targets, with 30/60/90/120/150/180 minute presets. Music additionally offers End of song; books retain End of chapter.

Timer expiry pauses the local AVPlayer before attempting any network request. Music deadlines continue across pauses and song changes; End of song is attached to the current occurrence and is canceled if that occurrence is skipped. Ownership changes, sign-out, and audiobook handoff clear the music timer. Timers do not migrate to a different device, wake a terminated app, change volume, or choose AirPlay destinations.

Siri actions execute in the app process through the same AppRuntime model as phone and CarPlay. Cold launches restore authentication; normal ownership, queue, local-file validation, conflict and account revocation checks remain in force. Generic transport and timer actions cannot take over another device. Newer voice or direct playback intent cancels older pending Siri work. Bookmarks report failure if they cannot be saved.

App Shortcuts:

- Resume music / resume audiobook.
- Pause, next song, previous song; skip forward or back for the active audiobook.
- Set or cancel a sleep timer, including end of song/chapter.
- Set narration speed or save an audiobook bookmark.

These are app-specific phrases containing Arrify. Existing system Now Playing commands remain registered independently. This implementation does not change a user's preferred media service or implement named catalog search through Siri.

The app explicitly declares English as its development and supported language. Native qualification, archive and exported-payload checks require all seven shortcut definitions, app-specific phrases and nonempty compiled Siri language assets. A successful app build with only empty SSU training YAML is rejected.

References:

- [Audible timer guidance](https://help.audible.ca/s/article/use-timer?language=en_CA): player timer control and preset selection.
- [Spotify sleep timer guidance](https://newsroom.spotify.com/2022-08-02/how-to-make-spotifys-sleep-timer-part-of-any-bedtime-routine/): music timer under Now Playing's More menu and end-of-track option.
- [Apple AudioPlaybackIntent](https://developer.apple.com/documentation/appintents/audioplaybackintent) and [AppShortcutsProvider](https://developer.apple.com/documentation/appintents/appshortcutsprovider).

Simulator tests cover local expiry without connectivity, cached transitions, late pause fences, owner isolation, parameter registration, audiobook command routing, and real native option-sheet interaction on iPhone and iPad. Actual Siri speech recognition and physical receiver behavior must be checked by internal testers; simulator success is not evidence of those physical behaviors.
