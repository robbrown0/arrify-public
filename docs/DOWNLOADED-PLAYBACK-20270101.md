# Downloaded playback and poor coverage: candidate correction

The user reported needing to restart Arrify before a downloaded playlist would
play, both on iPhone and in CarPlay. The CarPlay screenshot shows a failed song
list while system playback controls remain present. These are separate signals;
neither alone identifies the shared playback failure.

The supplied build 90 diagnostic export contains a MetricKit crash collected on
January 1 at 19:57:36 Eastern. It records signal 6 and exception type 10. The exact
retained build 90 dSYM matches the crash's app UUID and its original retained
SHA-256. Local Mach-O symbol-table resolution and DWARF line resolution identify
`PlaybackCoordinator.shuffleEnabled` at line 57, called from `downloadedControl`
at line 3918 and the collection `shuffleSource` path. These refer to the original
distributed source, `1bd00a8fce4162cf101b1ff828f48681dc7898d4`.

The default downloaded Shuffle argument read `shuffleEnabled`, which reads
`downloadedQueue`, during a mutating access to `downloadedQueue.setShuffle`.
Compute the requested toggle first, then mutate. This removes the overlapping
access without changing the queue, current occurrence, file or player. The shared
path serves phone, tablet and system controls.

CarPlay independently fetched every playlist's song list from the server and had
no music Downloads destination. The candidate adds local download browsing and
opens fully downloaded collections from their saved snapshot before remote reads.
It keeps the existing local playback implementation, completed-file receipts,
account isolation, receiver row limits and ownership synchronization.

Additional sanitized downloaded-start events distinguish selection, local storage,
system audio activation, file readiness and failure. No song/account identifiers,
titles, paths, URLs or grants are added to diagnostics.

The detailed playback ring retained approximately 21:37–22:12 Eastern, after the
reported failed attempt. Its later successful token refresh cannot establish the
earlier startup cause. The separately retained crash confirms the Shuffle defect;
the earlier start delay remains unproven. Core, hosted app and UI qualification
must finish on both iPhone and iPad before a new TestFlight build. A backend restart
cannot install these client changes. Physical poor-coverage acceptance remains
necessary after distribution.
