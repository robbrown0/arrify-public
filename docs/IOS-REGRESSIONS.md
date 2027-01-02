# iOS release regression register

Every TestFlight upload must pass the complete app and UI test suites on both
an iPhone and an iPad simulator. `.github/workflows/ios-testflight.yml` enforces
this with parallel qualification jobs and a dependent distribution job. A focused
prototype run is useful during development but cannot replace this release gate.
Existing tests stay in the suite when adding features; do not remove a failing
regression to obtain a release. Record new user-reported regressions here.

| Reported issue | Required automated coverage | Device acceptance |
| --- | --- | --- |
| Build 90 aborts while toggling Shuffle during downloaded music playback; CarPlay cannot list a saved playlist without server access | `testDownloadedShuffleTogglesLocallyWhileServerReadRemainsHeld` starts real local audio, holds an unanswered server read, toggles collection/default/explicit Shuffle and preserves the player, current occurrence and progress. `testDownloadedMusicListsUseSavedMetadataWithoutServerReadsAndClearWithAccount` lists only completed local songs without catalog requests and clears them with the account. Downloaded-start stages must survive the diagnostic sanitizer without titles or capabilities. | On iPhone and iPad, play a completed download, toggle Shuffle repeatedly, pause/resume and skip with poor coverage and airplane mode. In CarPlay, open Library → Downloads and a previously downloaded playlist; browse and select a saved song without restarting. The matching January 1 crash is identified independently of the earlier unretained startup delay. |
| iPhone freezes and exits while rotating the Songs list toward landscape (build 89/iOS 27.3.1, confirmed 10-second scene-update watchdog, 28 December 2026) | `CatalogRotationTests`: portrait/left/right transitions in Songs, Albums grid/list, Artists → Albums and Artists → All songs; idle/playing/manual-scroll, populated rows, foreground return and phone/tablet search keyboards. Require working favorite/menu controls, collection actions, distinct selection and Back navigation; hosted layout tests retain one native menu, target size, accessibility and RTL placement | Repeat on the affected iPhone with the user's catalog and current TestFlight build, including playback and manual browsing. iPad impact is unconfirmed. A simulator pass alone does not identify or resolve the reported crash; correlate the new Apple crash submission or locally exported diagnostic. |
| Queue final occurrence has no usable accessibility activation point or its blank center ignores a tap | `testLargeQueueLoadsEveryOccurrenceAtVisiblePageBoundaries`: preserve paged/repeated occurrence identity, settle row/list/window/live footer together above footer padding, strict `isHittable`, then independent center touch and ordinary `element.tap()` with verified occurrence250 selection and drained queue | On phone/tablet, tap row text, blank center and icon, activate with VoiceOver and context menu, then check scrolling, reorder and delete. A visible frame alone does not prove interaction. |
| Home audiobook Play or menu Continue opens a paused player and needs another Play | `AudiobookSessionTests.testHomeContinueResumesCurrentBookWithoutReopeningOrPausingIt`, `testColdHomeAndMenuContinueStartOnFirstAction`, `testHomeContinueAdoptsPreparingBookWhenOlderShortcutIsCancelled`, `testRepeatedContinueCannotDismissEditionReviewAfterMetadataRefresh`; `LaunchTests.testHomeAudiobookPlayAndMenuContinueStartWithoutSecondPlay` | On phone and tablet, Home Play and menu Continue must start audible playback from the saved cursor with one action. A current paused book retains its player/lease; repeated Continue does not pause it. A genuine book-update/place conflict requires an explicit Review choice and retains saved history. The reported screenshot shows an edition conflict; its cause still needs the matching diagnostic. |
| Native-control failure leaves custom fallback selected even after explicit Retry | `RemotePresentationCompatibilityTests`: deliberate retry, failed/cancelled discovery, existing-session preservation and changed-owner status | Both ownership directions: recover without toggling settings or force-quitting when native setup becomes eligible. A session or successful presentation request does not prove Apple's card is visible. Initial extension networking and physical Apple-native presentation/volume remain separate unresolved acceptance gates. |
| iPad player shows a full scrubber and −0:00 while audio continues | `PlaybackTimelineTests`; `PlaybackTransitionTests.testTimelineReplacesPreviousItemClockWithCurrentItemTimeAndLength`, `testPlayingBeyondEstimatedDurationDoesNotClaimCompletionOrAdvance`: pair the current item clock and duration, require actual completion, preserve ongoing playback, round positive remaining fractions up | Let songs finish and transition on the iPad speaker and AirPlay; check the full player, mini-player and Lock Screen. Unknown or overrun duration must not claim the audio has ended. Simulator tests do not verify receiver timing. |
| Build 35 catalog startup errors, wrong album / trapped Back, and exhausted pagination | `testCatalogRetryKeepsFailedPageForEveryKind`; `testSongsInitialFailureAndVisiblePageRetry`, `testAlbumsSelectDistinctItemsAndVisiblePageRetry`, `testArtistsSelectDistinctItemsAndVisiblePageRetry`: 120-item catalogs, first/later page failures, idle no-prefetch, distinct selections and Back, final-page reachability | Fresh launch on cellular/local; Songs, Albums grid/list and Artists; choose several distinct albums; Back once; scroll multiple pages; Retry retains loaded rows. |
| Lock-screen Next waits until foreground; repeated taps stall | `PlaybackTransitionTests`, including background protection before removal, buffered transition protection, synchronous expiration, failed-next gate release, interruption/pause ordering and slow metadata | With phone locked, Next while local and AirPlay playback are active; repeated taps; automatic track end. Simulator cannot prove iOS background scheduling or receiver behavior. |
| Volume jumps or loses alignment; iPad compact player regressed in builds 27/28 | `testNativeVolumeGeometryFollowsContainerWithoutTrackOffsets`, `testTabletVolumeUsesNativeHeightCenteredInControlRow`; asymmetric real slider fixture, repeated sizing, late native layout, unchanged internal slider frame | iPad mini-player portrait, landscape and narrow window. Drag without a jump. Preserve build 29 whole-control alignment. Simulator omits the actual system-volume slider, so geometry tests are not physical visual proof. |
| Excess bottom space in iPad full-screen player | `testLastChannelClearsMiniPlayerAndRepeatControls` (16–100 point bottom-clearance assertion) | Inspect full-screen player in portrait/landscape, including long titles. |
| Play-here banner hides Settings/Library content | `testTakeoverFooterClearsAllDestinations`, `testSettingsClearsPlaybackFooterWithLargeText`, `testLastChannelClearsMiniPlayerAndRepeatControls` | Home, Library/details, Channels, Search, Settings; banner and reconnect states; Dynamic Type. |
| Search keyboard obscures content or leaves footer misplaced | `testTabletSearchKeepsHeaderAndPlayerVisible`, `testLongTitlePlayerDismissalRestoresSearchResponsiveness` | Open/close keyboard, open/dismiss full-screen player, rotate. |
| Connection status wraps awkwardly or misrepresents route | Connection sheet coverage in `testHomeRecentSongsAndFullScreenSongActions`; core route selection/fallback tests | Verify live local/public changes without starting playback; long addresses remain readable. |
| iPad mini-player empty metadata area does not open full screen | `testCurrentTrackIsMarkedInListAndQueue` taps the trailing open area and verifies Pause does not expand | Tap blank space beside title; playback, volume, AirPlay and Queue remain independent. |
| Collection Shuffle does not start playback or indicate state | `testCollectionShuffleStartsPlaybackAndReflectsState` on phone and tablet | Start shuffled collection, pause/resume without losing shuffle, toggle off while playing, synchronize with full-screen control. Only the matching collection shows active shuffle. |
| Current song cannot be spotted in lists | `testTrackRowStatusFollowsIdentityAndPlayback`, `testCurrentTrackIsMarkedInListAndQueue` on phone and tablet | Playlist, album, mood, station, search, liked songs and recent songs; Next, pause/resume, remote playback. Upcoming duplicates must not appear current. Static icon plus text supports Reduce Motion and differentiation without color. |
| Internal release reports failure immediately after Apple processing | `tests.test_testflight_internal` | Confirm exact build is VALID, INTERNAL_ONLY and IN_BETA_TESTING. Never submit external review without user authorization. |
| App/cache growth | Bundle-size artifact on every upload; existing cache bounds and lifecycle tests | Review payload delta before distribution; exported IPA size is not App Store thinned installed size. |

## Build 30 design and scope

A restrained green current-row background, green title and a small native speaker
or pause symbol with a text status make the track identifiable without an animated
analyzer or audio processing. VoiceOver receives the status as the row value.
Only the current Queue section receives this treatment; upcoming occurrences are
not marked by matching their song ID. Detail navigation titles use the collection
name instead of “Details.” No automatic scrolling or changed song-row tap behavior. The iPad mini-player metadata button includes its open space using a rectangular content shape; adjacent controls remain separate.

References reviewed:
- [Apple shuffle behavior](https://support.apple.com/en-la/109332)
- [Apple Music symbols](https://support.apple.com/en-jo/guide/music/mus131245dbe/mac)
- [Apple accessibility guidance](https://developer.apple.com/design/human-interface-guidelines/accessibility)
- [Apple motion guidance](https://developer.apple.com/design/human-interface-guidelines/motion)
- [Spotify Play Queue](https://support.spotify.com/pg/article/play-queue/)

Build 30 is authorized for internal TestFlight only. Prior fixes remain included.
A passing automated suite does not substitute for the device acceptance cases
above. Record any unverified physical behavior explicitly in release reports.

## Library navigation and responsiveness (next internal build)

- Keep the visible Shuffle label constant; expose on/off through color and VoiceOver.
- Open the active song list around its current song; follow changes only until the
  user scrolls, searches, changes sorting/filtering, or edits. Collection lists retain
  Show playing song to resume following; Songs now uses navigation to return to the
  playing track (see Songs scrolling below). Queue current entry remains at the top, with occurrence-based
  upcoming entries; do not mark matching upcoming duplicates current.
- Direct server windows are bounded to 50 rows. Test earlier/later paging, overlap,
  duplicate playlist entries, missing songs, stale revisions, account-scoped liked
  filters, and old search responses arriving after a new query.
- Songs playback expands the full server selection, never just the downloaded page.
- Preserve all existing regression suites and physical acceptance above.
- New automated coverage: `NativeNavigationTests`, `PopularityReadCostTests`,
  `testLibraryWindowPrependsWithoutDuplicatesAndKeepsRowIdentity`,
  `testSlowPreviousSearchCannotReplaceNewSelection`, and
  `testLongSongsListCentersCurrentAndManualBrowsingSuspendsFollowing`.

Performance review: retain command-state ownership checks, exact nonzero resume
seeks, pause/cancellation ordering, background leases, and progress confirmation.
Avoid re-sorting each catalog page, repeated per-artist database commits when
reopening a playlist within a minute, and seeking to zero when a newly installed
ready item is already exactly at zero. Apple notes exact seeking can add decoding
delay: https://developer.apple.com/documentation/avfoundation/avplayer/seek(to:tolerancebefore:toleranceafter:completionhandler:)
Library-load diagnostics add duration and cancellation only, no song/account data.
Recently added uses stable catalog insertion order (track IDs), not file modification
times; a rescan that updates metadata must not make an old song appear newly added.
- `testSelectionFeedbackAppearsBeforeSlowStateRequestAndClearsOnStop` holds a
  state response and checks immediate row feedback, unchanged confirmed playback,
  and sign-out cleanup before releasing the response.

Synthetic benchmark (Linux, 50,000 songs, 100 first-page calls): previous per-call
sorting averaged 14.19 ms; indexed response averaged 0.02 ms. This isolates server
catalog work and does not measure network latency, SwiftUI rendering or audio start.
Popularity page enrichment batches newly viewed artists in one transaction
(`test_new_playlist_batches_view_records_in_one_commit` verifies 50 artists,
unchanged row order, refresh scheduling and no extra commit on immediate reopen).

PR Apple qualification runs iPhone and iPad as parallel jobs on separate macOS
runners, with fail-fast disabled so a failure does not hide the other device's
results. `apple-build` aggregates both results and fails if either fails or is
cancelled. The generic physical-device build runs once. All app/UI tests and
screenshots remain included. TestFlight qualification already uses the same
parallel device matrix and distribution still depends on both passing.

Qualification caught a user-scroll regression in the initial navigation change:
the long Songs list moved, but the phase callback did not suspend following on
iPad. Lists now also observe the native scroll view pan recognizer from the current
row, without adding a competing gesture or replacing its delegate. A first
simultaneous-gesture attempt interfered with a song menu; retain menu tests as
well as scroll tests. The same safeguard applies to the queue. Keep
the long-list test's actual drag and recenter assertion; its old return-button
assertion is replaced by absence of that bar and navigation back to Songs. Initial
positioning alone is insufficient evidence that manual browsing works.
The native scroll observer must remain hidden from accessibility. The queue's
current row explicitly retains its combined accessibility element and playback
value after the observer background is applied; `testCurrentTrackIsMarkedInListAndQueue`
checks the paused value as well as visible highlighting.

Account deletion dismisses password focus before presenting confirmation, so
keyboard restoration does not compete with the alert or error state. Keep cancel,
wrong-password, successful deletion and sign-out assertions. UI cases stop after
the first failed assertion to avoid cascading missing-element waits; the suite
still executes the remaining cases.

## Player actions and handoff sprint (internal only)

- Menus must stay open and retain scroll position through playback ticks; album
  navigation must work with one tap. `testEmptyPlayerAndSingleTapAlbumActions`
  covers both device families, including original album navigation. Test manually
  with large Dynamic Type and sustained physical playback.
- Empty player: meaningful Browse music action, no transport controls until a
  selection exists; reserve footer height on every tab, tablet and keyboard layout.
- Saved addresses are separate from tokens. Test normal TestFlight upgrade followed
  by expired-session sign-in; retain the private address and allow explicit removal.
  `testSavedAddressesSurviveCredentialRemovalAndCanBeClearedExplicitly` covers preferences.
- One active output per account remains authoritative. Native explicit Play/Resume
  can claim paused, failed or expired owners, never a newly refreshed live owner.
  Server tests cover atomic claims, late heartbeats and existing epoch fences.
  Native tests `testExplicitResumeClaimsInactiveOutputAfterFreshState` and
  `testFreshActiveOwnerBlocksImplicitResumeWithoutActivatingAudio` check activation order.
- Native AirPlay routing is unavailable on non-owner devices. Full-screen takeover
  uses the same banner as compact playback. Verify phone/tablet and VoiceOver.
- Original album: preserve identity/version/official-release verification, skip
  later candidates only when they cannot improve the verified album year, retain
  metadata cache/rate limiting, bound cold album lookup budget to 12 seconds, and
  cancel client retry tasks with their presentation. External service availability
  remains outside Arrify's control; an error must allow retry without stopping audio.
- Keep every prior regression and native volume geometry test. Do not publish an
  external build; internal device acceptance is still required after qualification.

Qualification notes: give full-screen takeover its own `fullScreenTakeOverPlayback` identifier
because the compact banner remains in the underlying view hierarchy. Its button
must be hittable after presentation and AirPlay must be unavailable. The slow-state
feedback test holds all state reads during its assertion so a concurrent background
refresh cannot consume a single-use delay intended for the selection.

## Open: intermittent Show playing song crash (2026-11-15)

Reported sequence: open Songs, tap Show playing song, app terminates. After relaunch,
a temporary unavailable/retry message appears on repeated visits; the earlier item
then returns and Show playing song works repeatedly. Device, build and timestamp
awaiting confirmation. Recovery does not close this regression.

Investigate initial/around-track loading, list identity changes and centering during
layout updates, overlapping refreshes, and restoration after termination. Extend
coverage beyond the existing already-loaded-list centering test to cold/off-page
loads and failed-load retry. Do not identify a root cause or claim a fix without
crash evidence or reproduction. Track the post-launch error separately until linked.

## Open acceptance: action menu refresh and original-album latency (#37)

Confirmed on iPhone 0.3.0 (32): playlist and full-player action menus refresh roughly every ten seconds; the lower menu item is clipped and scrolling can reset. Original-album lookup for Hold Me Now / Thompson Twins failed after about thirty seconds. iPad not yet retested by user.

Regression coverage must keep the menu open across background refresh cycles, retain its scroll position, reach the last item, and execute album navigation once. Menu contents are captured per opening so selection targets cannot change during playback refresh. Album browsing must retain artist/version/release verification, avoid redundant recording fetches, bound the interactive helper wait, and show provider failures without disrupting playback. Simulator success does not replace the reported real-device acceptance. Retain #35 separately; its crash remains unconfirmed.

## Unified search and relevance

- iPad Songs/Albums/Artists reuse the top search field with a persistent All/Songs/Albums/Artists scope selector. Scope changes preserve the query; sidebar navigation starts a fresh section search. Global search includes all three entity types.
- Nonempty queries use relevance ordering, including catalog playback expansion; clearing restores the saved browsing sort. Exact normalized titles rank first.
- Search debounce is 150 ms; the tablet navigation stack resets when starting a search session, not on every keystroke. Existing cancellation/generation guards remain.
- Snapshot-local search caches retain at most 16 ranked ID lists per entity index (maximum 50,000 IDs per entry). They contain no account filters; liked filtering remains outside the cache. New snapshots invalidate cached results.
- Regression coverage: native exact-match paging/playback order, repeated query paging/cache bounds/snapshot isolation, single iPad search field and query retention across scope changes, existing delayed-search cancellation tests, and `testReturningToPreviousQueryAfterCancellationReloadsClearedWindow`. Search resets invalidate the last successful timestamp before clearing rows.
- Device acceptance: search “Take on me” on a large library; confirm A-ha ranks above “Take A Chance On Me,” change scopes, clear, open an album then start another search, and compare local/public network responsiveness.

Build 34 is authorized for internal testers and external beta users. Run both complete device suites before upload; verify Apple processing and external review state before claiming beta availability.


## Songs scrolling and entry behavior

- Songs loads preceding rows automatically when scrolling upward; no Earlier items
  button. Preserve the visible song position when prepending, stable row identities,
  and existing cancellation/revision guards. A later drag must win over a slow
  previous-page response. Section initials follow server casefold ordering, including
  ß and Kelvin-sign titles (`testCatalogSectionTitlesFollowUnicodeCasefoldOrder`).
  Do not fetch the entire library at entry.
- Remove the Show playing song bar from Songs. Opening Songs while playback is
  active starts around the playing track; paused/stopped playback starts at the
  normal sorted/filtered view. Searches and explicit sorting/filtering remain in
  control and must not snap to the playing track.
- Manual browsing suspends following, including when earlier/later pages arrive or
  the playing track changes. Returning through Songs navigation resumes positioning
  for active playback. Other collection and queue behavior remains covered.
- `testLongSongsListCentersCurrentAndManualBrowsingSuspendsFollowing` retains real
  scrolling and centering assertions, reaches song 1 outside the initial window,
  verifies that Next does not disturb manual browsing, reopens Songs at the new
  playing track, and verifies normal entry after pausing. It also checks that both
  obsolete Songs buttons are absent. Retain app paging/identity and delayed-response
  tests, plus all menu tests; do not introduce a competing scroll gesture.
- Physical acceptance: iPhone/iPad portrait and landscape, slowly cross several
  previous-page boundaries with local/public connections, verify no visible jump,
  test search and saved sort/filter choices, and reopen Songs during local/remote
  playback and while paused/stopped. The unresolved crash report above remains open;
  removing its former button does not establish a root cause or crash fix.


## Home position after minimizing the player

- Preserve Home's scroll position when presenting and dismissing the full-screen
  player. The clarified report concerns this overlay transition; it does not request
  resetting Home when selecting or reselecting its navigation item.
- `testHomeScrollPositionSurvivesFullScreenPlayerDismissal` scrolls Home by more than 100 points, records a visible playlist card's position, and verifies the
  same position after opening/minimizing the player twice. Both iPhone and iPad run
  this regression with a personal playlist and remote-playback footer.
- Physical acceptance: scroll down Home, expand the player, minimize it, and verify
  the same content remains at the same position with uninterrupted playback.

### Build 35 qualification crash

- The continuous Songs UI test terminated on both devices while loading earlier
  rows. The iPad crash stack records UICollectionView rejecting a scrolling target
  during UpdateCoalescingCollectionView.updateContent. Previous-page completion
  must not call ScrollViewProxy.scrollTo against a changing list snapshot. Let
  native insertion handling preserve the stable rows and the user's drag.
- Keep the full previous-page traversal test as a release gate. This reproduced
  crash is separate from unconfirmed physical-device issue #35.
- The Home preservation fixture uses larger text for real overflow on large iPads.
  Verify displacement geometrically: UIKit may report a clipped heading as hittable.
  Avoid rotating this test, which produced inconsistent simulator window geometry
  in the following test. Keep both player-dismissal and exact-position assertions.

- A sheet return with the same loaded catalog query must preserve rows regardless
  of elapsed time. Fresh navigation, query changes and pull-to-refresh still load.
  The menu stability test remains enabled to catch native-menu dismissal.
- Hosted-runner evidence showed Shuffle already highlighted while accessibility
  snapshots took 5–15 seconds. The test now waits for player dismissal and allows
  20 seconds for the two post-dismissal state observations; state, enabled, tap,
  and continued-playback assertions are unchanged. This is not a user latency target.

### Catalog paging accessibility selectors

- Build 36 qualification found duplicate artist text labels: artwork placeholders
  and row titles share the same name. Select stable catalog button identifiers,
  not the first matching text, to test actual row visibility and navigation.
- Retain initial failure, next-page retry, distinct destination, Back, and final
  visible-row assertions on both devices. Attach final-page screenshots.
- Center taps on artist rows must navigate, including the blank trailing area.
  Plain catalog buttons need a full-width interaction shape inside their label;
  text-only taps hid this bug. Keep button-level taps in the destination test.

### Chart refresh and iPad music destinations

- Remove the permanent Refresh chart button on both devices. Entering a chart or
  changing its genre loads it; Browse pull-to-refresh must await both overview
  and active-chart loading, not merely refresh categories. Preserve current rows
  during same-chart refresh and reject responses from superseded requests.
- `testBrowseCategoriesChartsAndRequests` checks that Refresh chart is absent and
  pull-to-refresh changes the fixture response from chart 1 to chart 2.
- iPad song-menu album, artist, radio and original-album browsing fills the window.
  Retain explicit Done dismissal, returning to the originating player/list.
  iPhone keeps its existing sheet behavior; queue and add-to-playlist remain sheets.
- `testEmptyPlayerAndSingleTapAlbumActions` checks full iPad navigation-bar width
  and top placement, usable Done, and return from player and song-list origins.
  Physically verify portrait, landscape, narrow iPad windows and nested destinations.

- Browse must use its enclosing Library navigation stack on iPhone; category Back returns to Browse, then Library. Standalone iPad Browse owns its stack. Covered by `testBrowseCategoriesChartsAndRequests`.

## Cached continuity and web catalog (2026-11-21, #47)

The car diagnostic report establishes an end-of-song gap after three failed state
requests; the successor was cached when a manual Next succeeded 33 seconds later.
Proxy started uncached, stalled at 54.5 seconds, and had no complete cached file
for recovery. The earlier fix fenced ended items against replay but intentionally
required a server acknowledgement before advancing. That is insufficient for
connection-loss resilience.

User-approved policy: the active device may continue through its verified downloaded
window during an outage. An unreachable device cannot immediately learn of takeover;
brief overlapping playback is accepted. On reconnect, ownership/conflict responses
must stop local continuation. Never claim an unknown queue item is cached or invent
station rotation decisions. Keep the three-successor and storage bounds.

Required coverage: cached natural end and manual Next without a state GET, immediate
local Pause, duplicate tap coalescing, lost acknowledgement with the same transition
ID, stale polls, owner/queue conflicts, uncached fallback, background protection,
cache cancellation/adoption and byte validation. Existing no-cache transition tests
retain the no-replay fence. Native volume geometry and every prior release check
remain required. Physical car/network-loss and AirPlay acceptance remain separate
from simulator results.

Web: Songs, Albums, Artists use the indexed catalog with category-scoped search,
sorting and revision-fenced pagination. Test stale search responses, page failures
and retry, signed-out access, full-selection playback beyond the visible page,
correct album/artist destination and responsive controls. Internal release only.

Architecture references: Apple AVQueuePlayer and preferredForwardBufferDuration
(https://developer.apple.com/documentation/avfoundation/avplayeritem/preferredforwardbufferduration),
and Media3's prioritization of nearby items
(https://developer.android.com/media/media3/exoplayer/preloading-media/preloadmanager).
Buffer tuning is not a substitute for local transitions and completed cache files.
A future shared streaming/cache data path could avoid downloading the active audio
twice. An optional cellular AAC profile would reduce bandwidth needs; do not silently
change a user's Original quality preference. Neither can guarantee playback after
the downloaded window is exhausted during a sustained outage.

Additional resilience qualification: three consecutive downloaded skips must stay local and reconcile in order; rapid repeated taps coalesce until actual playback progress; rejection stops local audio without replaying the old song. Exhausted current-song recovery may restart after a successful connection and a 15-second cooldown, but Pause and interruptions always prevent that restart. Manifest metadata accompanies the cached window so offline song titles do not depend on a separate request. Web Songs playback expands the complete filtered/sorted source beyond the visible page; Shuffle starts that source atomically.

Owner Next/Previous commands use the existing revision/song fences directly instead of a redundant state GET. `testUncachedNextDoesNotWaitForStatePreflight` holds state reads and requires the skip command to reach the server anyway. Uncached audio still needs media data; the cached path is the only offline/near-instant guarantee.

After the downloaded window is exhausted, a successful control connection can retry a previously failed end transition after a cooldown, using the same transition ID and ended-song fence. `testEndedTrackContinuesAfterConnectionReturnsWithoutManualNext` preserves silence instead of replaying the finished song, then requires automatic continuation after reconnection.

### Qualification hang prevention (2026-11-21)

Owner Next no longer does a state preflight. The stale-current regression now uses a fake server with the production revision/current/owner fences: it verifies one rejected attempt, zero committed skips, and reconciliation to the externally advanced track. Server-path fixtures retain queued audio bytes after removing verified cache eligibility, avoiding nondeterministic lazy AVPlayer file-open failures. Playback transition tests have a 60-second execution allowance; Apple workflows enable per-test timeouts so a leaked continuation produces a test failure instead of consuming the entire job. All existing app/UI tests remain enabled.

Playback app tests now run before the UI suite on both Apple workflows. This preserves every test while reporting playback failures before spending time on UI automation. The server-path fixture restores verified audio when its held command is acknowledged, modeling a download completing in flight; it does not stream a fake fixture URL. Both app and UI result bundles are retained.
