import XCTest
import ArrifyCore
import UIKit
@preconcurrency import AVFoundation
@testable import Arrify

extension PlaybackTransitionTests {
    @MainActor func testDifferentCachedSongStartsOfflineThenReceiptsReconcileWithoutReinstall() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let targetMedia = try XCTUnwrap(player.cache.completedMedia(9))
        let fallback = try await fixtureTrack(9, player: player, transport: transport)
        let target = targetMedia.track ?? fallback
        await transport.setNetworkUnavailable(true)
        await player.play(target, in: [target])
        for _ in 0..<500 where !player.playbackProgressConfirmed || player.state?.currentTrackId != 9 {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNil(player.message)
        player.connectionInterrupted = true
        XCTAssertFalse(player.showsConnectionRecoveryNotice)
        let offlineCommits = await transport.cachedSelectionCommits
        XCTAssertEqual(offlineCommits, 0, "Audio must start while every server request fails")
        let item = player.player.currentItem, position = player.player.currentTime().seconds
        await transport.dropCachedSelectionAcknowledgement()
        await transport.setNetworkUnavailable(false)
        for _ in 0..<2000 {
            player.checkPlaybackProgress()
            XCTAssertTrue(player.player.currentItem === item, "Lost receipt retry must not replace audible local media")
            if await transport.cachedSelectionRequests >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await transport.cachedSelectionCommits
        XCTAssertEqual(commits, 1)
        let attempts = await transport.cachedSelectionRequests
        XCTAssertGreaterThanOrEqual(attempts, 2, "A lost ACK must cause an actual same-ID retry, not just one commit")
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, position)
        XCTAssertNil(player.message)
    }

    @MainActor func testCachedSelectionThenNextAndPauseRemainLocalWhileEarlierAcknowledgementIsHeld() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop(); Task { await transport.releaseCommittedSelection() } }
        try await settleSourceFixture(player)
        let seven = try await fixtureTrack(7, player: player, transport: transport), eight = try await fixtureTrack(8, player: player, transport: transport), nine = try await fixtureTrack(9, player: player, transport: transport)
        let tracks = [seven, eight, nine]
        await transport.holdCommittedSelection()
        await player.play(tracks[0], in: tracks)
        for _ in 0..<500 { if await transport.selectionResponseWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.selectionResponseWaiting
        XCTAssertTrue(waiting)
        XCTAssertTrue(player.playbackProgressConfirmed)
        await transport.allowTransitionsImmediately()
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 8 || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 8)
        let item = player.player.currentItem
        await player.send("pause")
        XCTAssertEqual(player.player.rate, 0)
        await transport.releaseCommittedSelection()
        for _ in 0..<1000 { if await transport.nextCommits == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertEqual(player.state?.currentTrackId, 8)
        XCTAssertEqual(player.state?.playing, false)
        XCTAssertEqual(player.player.rate, 0, "Older selection/Next receipts cannot undo the newer Pause")
        for _ in 0..<1000 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let serverPlaying = await transport.serverIsPlaying
        XCTAssertFalse(serverPlaying, "Pause must reach the actual server after the older receipts drain")
        let reads = await transport.stateRequests
        await player.foregrounded()
        for _ in 0..<500 { if await transport.stateRequests > reads { break }; try await Task.sleep(for: .milliseconds(10)) }
        let afterReads = await transport.stateRequests
        XCTAssertGreaterThan(afterReads, reads, "The journal and Pause overlay must drain back to ordinary reconciliation")
    }

    @MainActor func testCachedCollectionRetainsReadableTailAfterCurrentOnlyRecoveryAndEviction() async throws {
        for shuffle in [false, true] {
            let source = LibrarySource(kind: "albums", id: "known")
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12,
                extendedCache: true, currentOnlyStartup: true, source: source)
            defer { player.stop(); Task { await transport.releaseFutureManifest() } }
            try await settleSourceFixture(player)
            for _ in 0..<500 where (player.state?.upcomingTrackIds?.count ?? 0) < 11 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.upcomingTrackIds?.count, 11)
            await transport.holdFutureManifest()
            player.recoverServerRoute()
            for _ in 0..<1000 where player.recovering || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(player.playbackProgressConfirmed)
            let target = try await fixtureTrack(9, player: player, transport: transport)
            player.cache.invalidate(1); player.cache.invalidate(2)
            await transport.setNetworkUnavailable(true)
            await player.play(target, in: [target])
            for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            await player.play(source: source, shuffle: shuffle)
            for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(player.playbackProgressConfirmed)
            XCTAssertFalse([1,2].contains(player.state?.currentTrackId ?? 0))
            if !shuffle { XCTAssertEqual(player.state?.currentTrackId, 3) }
            XCTAssertGreaterThanOrEqual(player.state?.upcomingTrackIds?.count ?? 0, 9,
                "A current-only recovery must not erase the remembered full source")
            for _ in 0..<5 {
                let expected = try XCTUnwrap(player.state?.upcomingTrackIds?.first)
                await player.send("next")
                for _ in 0..<500 where player.state?.currentTrackId != expected || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(player.state?.currentTrackId, expected)
                XCTAssertTrue(player.playbackProgressConfirmed)
            }
            XCTAssertNil(player.message)
        }
    }

    @MainActor func testCachedSelectionOvertakesActualUncachedNextWithoutOldAcknowledgementReplacingIt() async throws {
        let (player, transport) = try await fixture(cachedNext: false, windowSize: 4, queueSize: 12,
                                                    extendedCache: true, restrictDownloadsAfterWarmup: true)
        defer { player.stop(); Task { await transport.releaseNext() } }
        try await settleSourceFixture(player)
        let seven = try await fixtureTrack(7, player: player, transport: transport), eight = try await fixtureTrack(8, player: player, transport: transport), nine = try await fixtureTrack(9, player: player, transport: transport)
        let target = seven
        let older = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.nextWaiting
        XCTAssertTrue(waiting, "Hold an actual mutating POST, not an unsent state read")
        await player.play(target, in: [seven,eight,nine])
        for _ in 0..<500 where player.state?.currentTrackId != 7 || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 7)
        XCTAssertTrue(player.playbackProgressConfirmed)
        await player.send("next")
        XCTAssertEqual(player.state?.currentTrackId, 8, "A represented older mutation must not block a readable successor")
        XCTAssertTrue(player.navigationPending)
        XCTAssertFalse(player.playbackProgressConfirmed, "Release the older ACK before this cold cached item progresses")
        let item = player.player.currentItem, clock = player.player.currentTime().seconds
        await transport.allowTransitionsImmediately()
        await transport.releaseNext(); await older.value
        for _ in 0..<1000 {
            XCTAssertTrue(player.player.currentItem === item)
            if await transport.nextCommits == 2, player.playbackProgressConfirmed, !player.navigationPending { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await transport.cachedSelectionCommits
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(player.state?.currentTrackId, 8)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, clock)
        XCTAssertFalse(player.navigationPending, "Counter retag must also retag the installed skip target")
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 9 || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 9, "A completed retagged skip must admit the following cached Next")
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNil(player.message)
    }

    @MainActor func testLostOlderNextAcknowledgementBindsOnlyTheNewUnsentCachedSelection() async throws {
        let (player, transport) = try await fixture(cachedNext: false, windowSize: 4, queueSize: 12,
                                                    extendedCache: true, restrictDownloadsAfterWarmup: true)
        defer { player.stop(); Task { await transport.releaseNext() } }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        await transport.dropNextAcknowledgement()
        let older = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.nextWaiting
        XCTAssertTrue(waiting)
        await player.play(target, in: [target])
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        let item = player.player.currentItem, clock = player.player.currentTime().seconds
        await transport.releaseNext(); await older.value
        for _ in 0..<1500 {
            XCTAssertTrue(player.player.currentItem === item)
            if await transport.cachedSelectionCommits == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await transport.cachedSelectionCommits, nexts = await transport.nextCommits
        XCTAssertEqual(commits, 1); XCTAssertEqual(nexts, 1, "The older ambiguous Next must never replay")
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, clock)
        XCTAssertNil(player.message)
    }

    @MainActor func testImmediatePauseAfterCachedSelectionCanDrainBeforeFirstProgress() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        await player.play(target, in: [target])
        await player.send("pause")
        XCTAssertEqual(player.player.rate, 0)
        for _ in 0..<1000 {
            let committed = await transport.cachedSelectionCommits, playing = await transport.serverIsPlaying
            if committed == 1 && !playing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let committed = await transport.cachedSelectionCommits, playing = await transport.serverIsPlaying
        XCTAssertEqual(committed, 1); XCTAssertFalse(playing)
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertEqual(player.state?.playing, false); XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testMediaResetDuringCachedSelectionBindingCannotManufactureCompletedPlayback() async throws {
        let (player, transport) = try await fixture(cachedNext: false, windowSize: 4, queueSize: 12,
                                                    extendedCache: true, restrictDownloadsAfterWarmup: true)
        defer { player.stop(); Task { await transport.releaseNext() } }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        let older = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.nextWaiting
        XCTAssertTrue(waiting)
        await player.play(target, in: [target])
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        XCTAssertNil(player.player.currentItem)
        XCTAssertEqual(player.player.rate, 0)
        await transport.allowTransitionsImmediately(); await transport.releaseNext(); await older.value
        for _ in 0..<1000 { if await transport.cachedSelectionCommits == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.player.rate, 0, "Binding an acknowledgement is not permission to reactivate reset audio")
        await player.send("resume")
        for _ in 0..<1000 where player.state?.currentTrackId != 9 || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 9, "Resume must play the selected file, never skip a fictional completed occurrence")
        XCTAssertTrue(player.playbackProgressConfirmed)
        let nexts = await transport.nextCommits
        XCTAssertEqual(nexts, 1)
        XCTAssertNil(player.message)
    }

    @MainActor func testCompletedCachedOccurrenceSurvivesEarlierCommandCounterRetagWithoutReplay() async throws {
        let (player, transport) = try await fixture(cachedNext: false, windowSize: 4, queueSize: 12,
                                                    extendedCache: true, restrictDownloadsAfterWarmup: true)
        defer { player.stop(); Task { await transport.releaseNext() } }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        let older = Task { await player.send("next") }
        for _ in 0..<500 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.nextWaiting
        XCTAssertTrue(waiting)
        await player.play(target, in: [target])
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        let ended = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: ended)
        XCTAssertFalse(player.showsPauseControl)
        let clock = ended.currentTime().seconds
        await transport.allowTransitionsImmediately(); await transport.releaseNext(); await older.value
        for _ in 0..<1500 {
            if player.state?.currentTrackId == nil { break }
            XCTAssertTrue(player.player.currentItem === ended, "A completed local occurrence must never be reinstalled or restarted by its receipt")
            XCTAssertLessThanOrEqual(ended.currentTime().seconds, clock + 0.1)
            try await Task.sleep(for: .milliseconds(10))
        }
        let selections = await transport.cachedSelectionCommits, nexts = await transport.nextCommits
        XCTAssertEqual(selections, 1); XCTAssertEqual(nexts, 2, "The accepted natural end must finish after selection reconciliation")
        XCTAssertNil(player.state?.currentTrackId)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertNil(player.message)
    }

    @MainActor func testOlderRejectedCachedSourceCannotStopNewerReadableSelection() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop(); Task { await transport.releaseCachedSelectionRejection() } }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        await transport.holdCachedSelectionRejection(404)
        await player.play(source: LibrarySource(kind: "albums", id: "removed"), trackId: 7)
        for _ in 0..<500 { if await transport.selectionRejectionWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.selectionRejectionWaiting
        XCTAssertTrue(held)
        await player.play(target, in: [target])
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        let item = player.player.currentItem, clock = player.player.currentTime().seconds
        await transport.releaseCachedSelectionRejection()
        for _ in 0..<1500 {
            XCTAssertTrue(player.player.currentItem === item)
            if await transport.cachedSelectionCommits == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await transport.cachedSelectionCommits
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, clock)
        XCTAssertNil(player.message)
    }

    @MainActor func testInvalidatedCacheEntryCannotTrapImmediatePauseBehindStartup() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop(); Task { await transport.releasePauseAcknowledgement() } }
        try await settleSourceFixture(player)
        let target = try await fixtureTrack(9, player: player, transport: transport)
        await player.play(target, in: [target])
        player.cache.invalidate(9)
        await transport.holdPauseAcknowledgement()
        let pausing = Task { await player.send("pause") }
        defer { pausing.cancel() }
        for _ in 0..<500 {
            if await transport.pauseAcknowledgementWaiting { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        let waiting = await transport.pauseAcknowledgementWaiting
        XCTAssertTrue(waiting,"Hold the server's Pause response after committing it")
        XCTAssertEqual(player.player.rate, 0)
        let pausedAtServer = await transport.serverIsPlaying
        XCTAssertFalse(pausedAtServer,"Server commit and client acknowledgement are separate boundaries")
        await transport.releasePauseAcknowledgement(); await pausing.value
        for _ in 0..<1500 {
            let committed = await transport.cachedSelectionCommits, playing = await transport.serverIsPlaying
            if committed == 1 && !playing && player.state?.playing == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let committed = await transport.cachedSelectionCommits, playing = await transport.serverIsPlaying
        XCTAssertEqual(committed, 1); XCTAssertFalse(playing)
        XCTAssertEqual(player.state?.playing, false)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertNil(player.message)
    }

    @MainActor func testUnplayableCachedSelectionCanAuthorizeItsHealthyStreamAfterLocalFailure() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let media = try XCTUnwrap(player.cache.completedMedia(9))
        let file = try XCTUnwrap(player.cache.file(for: media))
        let target = try await fixtureTrack(9, player: player, transport: transport)
        let length = try Data(contentsOf: file).count
        try Data(repeating: 0, count: length).write(to: file, options: .atomic)
        XCTAssertNotNil(player.cache.file(for: media), "Exercise a same-length unplayable asset, not a cache miss")
        await player.play(target, in: [target])
        for _ in 0..<3500 where player.state?.currentTrackId != 9 || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await transport.cachedSelectionCommits
        XCTAssertEqual(commits, 1, "Recovery must synchronize the original selection once, then repair its representation")
        XCTAssertEqual(player.state?.currentTrackId, 9)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNotEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertNil(player.message)
    }

    @MainActor func testRepeatedCachedSelectionsStayPlayableAcrossTwoJournalCompactions() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let seven = try await fixtureTrack(7, player: player, transport: transport), eight = try await fixtureTrack(8, player: player, transport: transport), nine = try await fixtureTrack(9, player: player, transport: transport)
        let choices = [seven,eight,nine]
        await transport.setNetworkUnavailable(true)
        for index in 0..<140 {
            let target = choices[index % choices.count]
            await player.play(target, in: [target])
            XCTAssertEqual(player.state?.currentTrackId, target.id, "A bounded journal must never reject a readable local Play")
        }
        for _ in 0..<1000 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNil(player.message)
        let item = player.player.currentItem
        await transport.setNetworkUnavailable(false)
        for _ in 0..<2500 {
            XCTAssertTrue(player.player.currentItem === item)
            let histories = await transport.acceptedCachedHistories
            if histories.contains(where: { $0.count >= 100 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let histories = await transport.acceptedCachedHistories
        XCTAssertTrue(histories.contains { $0.count >= 100 }, "Repeated coalescing must preserve inherited Previous occurrences")
        XCTAssertEqual(player.state?.currentTrackId, choices[139 % choices.count].id)
        XCTAssertTrue(player.playbackProgressConfirmed)
    }

    @MainActor func testPausedNinetyMinuteCacheResumesAndSkipsPastFourthSongWithoutService() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 32, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        for _ in 0..<500 where (player.state?.upcomingTrackIds?.count ?? 0) < 31 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.cache.readyPrefixCount(state: player.state), 32)
        XCTAssertGreaterThanOrEqual(player.cache.coverage(state: player.state, position: 0, currentDuration: 180), 90 * 60)
        let revision = player.state?.queueRevision
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let paused = await transport.serverIsPlaying
        XCTAssertFalse(paused, "Exercise a genuinely paused server, not just a silent local player")
        XCTAssertEqual(player.state?.queueRevision, revision)
        XCTAssertEqual(player.cache.readyPrefixCount(state: player.state), 32, "Connected Pause must preserve the whole verified cache window")
        await transport.setNetworkUnavailable(true)
        let old = try XCTUnwrap(player.player.currentItem)
        let position = old.currentTime().seconds
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed || old.currentTime().seconds <= position + 0.1 {
            player.checkPlaybackProgress()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.player.currentItem === old)
        XCTAssertGreaterThan(old.currentTime().seconds, position + 0.1)
        XCTAssertTrue(player.playbackProgressConfirmed, "Actual cached audio must progress with every network request failing")
        player.connectionInterrupted = true
        XCTAssertFalse(player.showsConnectionRecoveryNotice, "Reconnect quietly once cached audio is progressing")
        XCTAssertNil(player.message)
        for id in 2...7 {
            if id.isMultiple(of: 2) { await player.send("next") }
            else { NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: player.player.currentItem) }
            for _ in 0..<500 where player.state?.currentTrackId != id || !player.playbackProgressConfirmed {
                player.checkPlaybackProgress()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.state?.currentTrackId, id)
            XCTAssertTrue(player.playbackProgressConfirmed)
            let rows = player.cache.statusItems(state: player.state, profile: "original")
            XCTAssertEqual(Array(rows.prefix(4).map(\.id)), Array(id...(id + 3)), "Displayed Current/Next must follow the audible offline occurrence")
            XCTAssertTrue(rows.prefix(4).allSatisfy { $0.state == "ready" })
        }
        let commits = await transport.nextCommits
        let requests = await transport.offlineRequests
        XCTAssertEqual(commits, 0, "No server command can have authorized these offline transitions")
        XCTAssertGreaterThan(requests, 0, "Background reconciliation must actually encounter no service")
        let audible = player.player.currentItem
        let clock = player.player.currentTime().seconds
        await transport.allowTransitionsImmediately()
        await transport.setNetworkUnavailable(false)
        for _ in 0..<1500 {
            player.checkPlaybackProgress()
            XCTAssertTrue(player.player.currentItem === audible, "Reconnection must not reinstall or rewind already audible cached music")
            if await transport.nextCommits == 6 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let reconciled = await transport.nextCommits
        XCTAssertEqual(reconciled, 6)
        XCTAssertEqual(player.state?.currentTrackId, 7)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThan(player.player.currentTime().seconds, clock)
    }

    @MainActor func testPathLossAndRepeatedVPNStyleCallbacksPreserveAudioAcrossCachedSkips() async throws {
        let settings = NetworkResilienceSettings.current
        let invalidations = CachePathInvalidationProbe()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true,
            monitorNetwork: false, onNetworkInvalidation: { await invalidations.record() })
        defer { player.stop(); NetworkResilienceSettings.save(settings) }
        try await settleSourceFixture(player)
        let media = try (1...12).map { try XCTUnwrap(player.cache.completedMedia($0)) }
        let files = try media.map { try XCTUnwrap(player.cache.file(for: $0)) }
        var options = player.resilience.options
        options.cacheSize = .large; options.predictions = false
        player.resilience.options = options
        await transport.setNetworkUnavailable(true)
        player.start()
        var readyCallbacks = 0
        player.onNetworkAvailable = { readyCallbacks += 1 }
        let paths: [PlaybackNetworkSnapshot] = [
            .init(satisfied: true, wifi: true, path: .init(.wifi)),
            .init(satisfied: false, wifi: false, path: .init(.unavailable)),
            .init(satisfied: true, wifi: false, path: .init(.cellular, expensive: true)),
            .init(satisfied: false, wifi: false, path: .init(.unavailable)),
            .init(satisfied: true, wifi: true, path: .init(.wifi)),
            .init(satisfied: true, wifi: true, path: .init(.wifi)),
            .init(satisfied: true, wifi: true, path: .init(.wifi, constrained: true))
        ]
        var expectedReady = 0
        for (index, path) in paths.enumerated() {
            let current = try XCTUnwrap(player.player.currentItem), clock = current.currentTime().seconds
            player.receiveNetworkPath(path)
            if path.satisfied { expectedReady += 1 }
            for _ in 0..<400 {
                if await invalidations.count >= index, readyCallbacks >= expectedReady { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let count = await invalidations.count
            XCTAssertGreaterThanOrEqual(count, index, "Identical interface flags still represent a new VPN/gateway generation")
            XCTAssertTrue(player.player.currentItem === current, "A network callback must not replace the current cached player item")
            for _ in 0..<300 where current.currentTime().seconds <= clock + 0.05 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(current.currentTime().seconds, clock + 0.05)
            await player.send("next")
            let target = index + 2
            for _ in 0..<500 where player.state?.currentTrackId != target || !player.playbackProgressConfirmed {
                player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.state?.currentTrackId, target)
            XCTAssertTrue(player.playbackProgressConfirmed)
            XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, files[target - 1])
            XCTAssertEqual(player.cache.statusItems(state: player.state, profile: "original").first?.id, target)
        }
        for (item, file) in zip(media, files) { XCTAssertEqual(player.cache.file(for: item), file) }
        let failedRequests = await transport.offlineRequests, commits = await transport.nextCommits
        XCTAssertGreaterThan(failedRequests, 0, "The path workers must encounter actual failed server requests")
        XCTAssertEqual(commits, 0, "All \(paths.count) local skips must work before any server acknowledgement")
    }

    @MainActor func testStalePausedForegroundReadCannotUndoCachedResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releasePoll() } }
        try await settleSourceFixture(player)
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.delayPoll()
        let foreground = Task { await player.foregrounded() }
        for _ in 0..<300 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.pollWaiting
        XCTAssertTrue(held)
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed, "A held GET must not gate local Resume")
        await transport.releasePoll(); await foreground.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(player.playbackProgressConfirmed, "The older paused response must not overwrite the newer Play tap")
        XCTAssertEqual(player.state?.playing, true)
    }

    @MainActor func testNewPauseRevokesCachedResumeWaitingForAudioActivation() async throws {
        let audio = ReconciliationActivationSession()
        let (player, transport) = try await fixture(cachedNext: true, audioSession: audio)
        defer { audio.releaseAll(); player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        audio.hold = true
        let resume = Task { await player.send("resume") }
        for _ in 0..<300 where audio.waiting.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(audio.waiting.isEmpty)
        await player.send("pause")
        audio.releaseAll(); await resume.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.state?.playing, false)
        XCTAssertFalse(player.showsPauseControl)
    }

    @MainActor func testForegroundAloneDoesNotResumePausedCachedAudioOffline() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        await transport.setNetworkUnavailable(true)
        await player.foregrounded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }
    @MainActor func testCachedResumeRebuildsMissingPlayerItemWithoutManifestOrConnection() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        await transport.setNetworkUnavailable(true)
        player.player.removeAllItems()
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed {
            player.checkPlaybackProgress()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue((player.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1)
    }
    @MainActor func testWarmHomeScreenResumeStartsCachedAudioWithEveryNetworkRequestFailing() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        await transport.setNetworkUnavailable(true)
        let resumed = await player.resumeMusicFromQuickAction()
        XCTAssertTrue(resumed)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNil(player.message)
    }
    @MainActor func testCachedPauseAndResumeIgnoreOlderHeartbeatResponses() async throws {
        for oldPlaying in [false, true] {
            let (player, transport) = try await fixture(cachedNext: true)
            defer { player.stop(); Task { await transport.releaseHeartbeats() } }
            try await settleSourceFixture(player)
            if oldPlaying {
                await player.send("pause")
                for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
            }
            await transport.holdHeartbeat(oldPlaying ? "playing" : "paused")
            await player.send(oldPlaying ? "resume" : "pause")
            for _ in 0..<500 { player.checkPlaybackProgress(); if await transport.heartbeatWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let held = await transport.heartbeatWaiting
            XCTAssertTrue(held, "Hold the actual committed status response across a replacement tap")
            await player.send(oldPlaying ? "pause" : "resume")
            for _ in 0..<500 {
                player.checkPlaybackProgress()
                if await transport.serverIsPlaying == !oldPlaying { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            await transport.releaseHeartbeats()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(player.state?.playing, !oldPlaying)
            XCTAssertEqual(player.showsPauseControl, !oldPlaying)
            if oldPlaying { XCTAssertEqual(player.player.rate, 0) }
            else { XCTAssertTrue(player.playbackProgressConfirmed) }
        }
    }
    @MainActor func testCachedNextSupersedesHeldResumeHeartbeatWithoutRewinding() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop(); Task { await transport.releaseHeartbeats() } }
        try await settleSourceFixture(player)
        await transport.allowTransitionsImmediately()
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.holdHeartbeat("playing")
        await player.send("resume")
        for _ in 0..<500 { player.checkPlaybackProgress(); if await transport.heartbeatWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.heartbeatWaiting
        XCTAssertTrue(held)
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseHeartbeats()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.playbackProgressConfirmed)
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 1)
    }
    @MainActor func testCachedPauseRevokesOlderSelectionWaitingForSkipAcknowledgement() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop(); Task { await transport.releaseNext() } }
        try await settleSourceFixture(player)
        requireUncachedSelectionTargets([3], player: player)
        await player.send("next")
        for _ in 0..<300 { if await transport.nextWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "other"), trackId: 3) }
        for _ in 0..<300 where player.selectingTrackID != 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.selectingTrackID, 3)
        await player.send("pause")
        XCTAssertNil(player.selectingTrackID)
        await transport.releaseNext(); await selection.value
        try await Task.sleep(for: .milliseconds(200))
        let selections = await transport.selectedTracks
        XCTAssertTrue(selections.isEmpty, "An older queued Play must not be sent after the user's Pause")
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }
    @MainActor func testLostCachedResumeHeartbeatAcknowledgementRetriesWithoutPausingOrReplayingResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let mutations = await transport.resumeRequests
        let reportsBefore = await transport.observations.filter { $0.observed == "playing" }.count
        await transport.loseOneHeartbeatResponse()
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed { player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10)) }
        let item = player.player.currentItem, clock = player.player.currentTime().seconds
        for _ in 0..<450 { player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertGreaterThan(player.player.currentTime().seconds, clock + 1)
        XCTAssertTrue(player.playbackProgressConfirmed)
        let after = await transport.resumeRequests
        XCTAssertEqual(after, mutations, "Heartbeat recovery must not replay a Resume mutation")
        let serverPlaying = await transport.serverIsPlaying
        XCTAssertTrue(serverPlaying)
        let reportsAfter = await transport.observations.filter { $0.observed == "playing" }.count
        XCTAssertGreaterThanOrEqual(reportsAfter, reportsBefore + 2, "Observe the committed/lost report AND a real sequence-fenced retry")
        let reads = await transport.stateRequests
        await player.foregrounded()
        let readsAfter = await transport.stateRequests
        XCTAssertGreaterThan(readsAfter, reads, "A confirmed retry must drain the local overlay so ordinary reconciliation can run again")
    }
    @MainActor func testConfirmedAccountRevocationStopsCachedPlaybackAndBlocksAnotherOfflineStart() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await player.send("pause")
        player.connectionInterrupted = true
        await transport.setAccountForbidden(true)
        await player.send("resume")
        for _ in 0..<500 where player.message != "Playback access was denied. Check your account." {
            player.checkPlaybackProgress()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertFalse(player.showsConnectionRecoveryNotice, "Confirmed account denial is not a reconnecting server")
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0, "Known revocation must not be treated like an ordinary unavailable network")
        XCTAssertFalse(player.showsPauseControl)
        player.retry()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0, "Legacy Retry/recovery must honor the same known-revocation barrier")
    }
    @MainActor func testOrdinaryPlaybackPollRevocationBlocksLaterOfflineResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let before = await transport.stateRequests
        await transport.setAccountForbidden(true)
        await player.reconcile(report: false)
        let after = await transport.stateRequests
        XCTAssertGreaterThan(after, before, "Exercise the ordinary state polling boundary, not only the cached heartbeat")
        XCTAssertEqual(player.player.rate, 0)
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
    }
    @MainActor func testOlderAcceptedPlayCannotClearNewerConfirmedAccountRevocation() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop(); Task { await transport.releaseHeartbeats(); await transport.releaseCommittedSelection() } }
        try await settleSourceFixture(player)
        requireUncachedSelectionTargets([2], player: player)
        await transport.holdHeartbeat("paused")
        await player.send("pause")
        for _ in 0..<300 { if await transport.heartbeatWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.heartbeatWaiting
        XCTAssertTrue(held)
        await transport.holdCommittedSelection()
        let selection = Task { await player.play(source: LibrarySource(kind: "albums", id: "other"), trackId: 2) }
        for _ in 0..<300 { if await transport.selectionResponseWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let selected = await transport.selectionResponseWaiting
        XCTAssertTrue(selected)
        await transport.setAccountForbidden(true)
        await transport.releaseHeartbeats()
        for _ in 0..<300 where player.message != "Playback access was denied. Check your account." { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.message, "Playback access was denied. Check your account.")
        await transport.releaseCommittedSelection(); await selection.value
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0, "A late pre-revocation 200 must not authorize offline audio again")
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertFalse(player.cache.startupPending, "Revoked playback cannot keep supporting work behind an impossible startup")
    }
    @MainActor func testConfirmedOwnershipConflictRequiresFreshStateBeforeAnotherCachedResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await player.send("pause")
        for _ in 0..<300 { if !(await transport.serverIsPlaying) { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.setOwner(String(repeating: "b", count: 32))
        await transport.holdStateRequests()
        await player.send("resume")
        for _ in 0..<500 {
            player.checkPlaybackProgress()
            if await transport.stateRequestWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let held = await transport.stateRequestWaiting
        XCTAssertTrue(held, "The ownership denial must enter the canonical-state barrier")
        XCTAssertEqual(player.player.rate, 0)
        let retry = Task { await player.send("resume") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.player.rate, 0, "Known stale ownership cannot be reused while its fresh-state read is held")
        await transport.releaseStateRequests(); await retry.value
    }
    @MainActor func testCurrentOnlyRecoveryDoesNotHideCompletedFutureCacheFromOfflineSkips() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 8,
                                                   extendedCache: true, currentOnlyStartup: true)
        defer { player.stop(); Task { await transport.releaseFutureManifest() } }
        try await settleSourceFixture(player)
        for _ in 0..<500 where (player.state?.upcomingTrackIds?.count ?? 0) < 7 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.upcomingTrackIds?.count, 7)
        await transport.holdFutureManifest()
        player.recoverServerRoute()
        for _ in 0..<1000 where player.recovering || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        let hints = await transport.currentOnlyHints
        XCTAssertTrue(hints.contains(true))
        XCTAssertNotNil(player.cache.completedMedia(2))
        await transport.setNetworkUnavailable(true)
        for id in 2...6 {
            await player.send("next")
            for _ in 0..<500 where player.state?.currentTrackId != id || !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.currentTrackId, id)
            XCTAssertTrue(player.playbackProgressConfirmed, "Retained complete files remain usable beyond the latest current-only manifest")
        }
    }
    @MainActor func testCompleteLocalAudioResumesOfflineWhileServerRenditionIsPreparing() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await transport.usePreparingRepresentations()
        await player.send("shuffle")
        for _ in 0..<500 {
            if await transport.preparingManifestResponses > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let responses = await transport.preparingManifestResponses
        XCTAssertGreaterThan(responses, 0)
        XCTAssertEqual(player.cache.completedMedia(1)?.state, "ready", "Completed bytes retain their own ready representation metadata")
        let revision = player.state?.queueRevision
        await player.send("pause")
        XCTAssertEqual(player.state?.queueRevision, revision, "Readable local bytes must qualify independently of server rendering status")
        await transport.setNetworkUnavailable(true)
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertNil(player.message)
    }
    @MainActor func testUnavailableManifestStillAllowsResumeAndTwoCachedSkipsOffline() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let media = try [1, 2, 3].map { try XCTUnwrap(player.cache.completedMedia($0)) }
        let files = try media.map { try XCTUnwrap(player.cache.file(for: $0)) }
        await transport.useUnavailableRepresentations()
        await player.send("shuffle")
        for _ in 0..<500 {
            if await transport.preparingManifestResponses > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let responses = await transport.preparingManifestResponses
        XCTAssertGreaterThan(responses, 0, "The server must actually return unavailable placeholders")
        await player.send("pause")
        await transport.setNetworkUnavailable(true)
        for (index, id) in [1, 2, 3].enumerated() {
            await player.send(id == 1 ? "resume" : "next")
            for _ in 0..<500 where player.state?.currentTrackId != id || !player.playbackProgressConfirmed {
                player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.state?.currentTrackId, id)
            XCTAssertTrue(player.playbackProgressConfirmed, "Missing server media metadata must not block readable authorized local files")
            XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, files[index])
        }
    }

    @MainActor func testUnavailableManifestDoesNotBlockOfflineRecoveryOfCompletedCurrentAudio() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let media = try XCTUnwrap(player.cache.completedMedia(1)), file = try XCTUnwrap(player.cache.file(for: media))
        await transport.useUnavailableRepresentations()
        await player.send("shuffle")
        for _ in 0..<500 { if await transport.preparingManifestResponses > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let responses = await transport.preparingManifestResponses
        XCTAssertGreaterThan(responses, 0, "Replace the media window with actual unavailable placeholders")
        await transport.setNetworkUnavailable(true)
        player.recoverServerRoute()
        for _ in 0..<600 where player.recovering || !player.playbackProgressConfirmed {
            player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertFalse(player.playbackFailed)
        XCTAssertFalse(player.recovering)
        XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, file)
        XCTAssertEqual(player.cache.file(for: media), file)
    }

    @MainActor func testCachedNextAndNaturalEndPreserveUsefulPredictiveTransfer() async throws {
        for automatic in [false, true] {
            let probe = StartupCacheProbe()
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 8,
                                                       extendedCache: true, downloadProbe: probe)
            defer { player.stop(); Task { await probe.releaseDownloads() } }
            try await settleSourceFixture(player)
            await transport.allowTransitionsImmediately()
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", windowCount: 64)
            let later = try XCTUnwrap(manifest.items.last)
            XCTAssertEqual(later.trackId, 8)
            player.cache.invalidate(later.trackId)
            await probe.holdDownloads()
            let fill = Task { await player.cache.fill(manifest, api: player.api) }
            for _ in 0..<300 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let waiting = await probe.waiting, before = await probe.calls
            XCTAssertTrue(waiting)
            let oldItem = try XCTUnwrap(player.player.currentItem)
            if automatic { NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: oldItem) }
            else { await player.send("next") }
            for _ in 0..<300 where player.state?.currentTrackId != 2 || !player.playbackProgressConfirmed {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.state?.currentTrackId, 2)
            XCTAssertTrue(player.playbackProgressConfirmed, "Local audio must progress while the network transfer remains held")
            let stillWaiting = await probe.waiting, cancellations = await probe.cancellations
            XCTAssertTrue(stillWaiting)
            XCTAssertEqual(cancellations, 0, "A cached advance must not cancel useful future audio")
            await probe.releaseDownloads(); await fill.value
            for _ in 0..<100 where player.cache.file(for: later) == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(player.cache.file(for: later))
            let after = await probe.calls
            XCTAssertEqual(after, before, "The useful asset must complete with one GET, not restart after the transition")
        }
    }

    @MainActor func testTwoSkipsUseRetainedQueuedFilesAfterCurrentOnlyRefreshWithoutNetwork() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12,
                                                  extendedCache: true, preloadCachedAssets: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let full = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", windowCount: 64)
        let nextMedia = try [2, 3].map { id in try XCTUnwrap(full.items.first { $0.trackId == id }) }
        let nextFiles = try nextMedia.map { try XCTUnwrap(player.cache.file(for: $0)) }
        let currentFile = try XCTUnwrap((player.player.currentItem?.asset as? AVURLAsset)?.url)
        XCTAssertGreaterThanOrEqual(player.player.items().count, 3, "Exercise successors actually installed in AVQueuePlayer")
        var response = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(full)) as? [String: Any])
        let items = try XCTUnwrap(response["items"] as? [[String: Any]])
        response["items"] = Array(items.prefix(1)); response["queueTrackIds"] = [1]
        let currentOnly = try JSONDecoder().decode(Manifest.self, from: JSONSerialization.data(withJSONObject: response))
        await player.cache.fill(currentOnly, api: player.api)
        var plan = player.cache.plan; plan.allowDownloads = false
        player.cache.configure(plan, cellular: false)
        await transport.setNetworkUnavailable(true)
        // Releasing queued items must not release their completed cache files.
        for item in player.player.items().dropFirst() { player.player.remove(item) }
        player.cache.protect([currentFile])
        XCTAssertTrue(nextFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        for (index, id) in [2, 3].enumerated() {
            await player.send("next")
            for _ in 0..<500 where player.state?.currentTrackId != id || !player.playbackProgressConfirmed {
                player.checkPlaybackProgress(); try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.state?.currentTrackId, id)
            XCTAssertTrue(player.playbackProgressConfirmed, "Each skip must reach real local playback while every server request fails")
            XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, nextFiles[index])
            XCTAssertEqual(player.cache.file(for: nextMedia[index]), nextFiles[index])
        }
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0, "Playback must not depend on a successful server skip")
    }

    @MainActor func testShortCacheRefreshRetainsMusicWithoutReplacingThePlayingItem() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        let expanded = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", windowCount: 64)
        let files = try expanded.items.map { try XCTUnwrap(player.cache.file(for: $0)) }
        XCTAssertEqual(files.count, 12)
        let bytes = player.cache.downloadedBytes
        let current = try XCTUnwrap(player.player.currentItem)
        let position = player.player.currentTime().seconds
        let commits = await transport.nextCommits

        // The server really returns four items here. Reusing the expanded
        // fixture would miss the original completed-file eviction bug.
        let short = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        XCTAssertEqual(short.items.count, 4)
        player.cache.configure(PredictiveCachePlan(), cellular: false)
        await player.cache.fill(short, api: player.api)
        XCTAssertEqual(player.cache.downloadedBytes, bytes)
        XCTAssertEqual(player.cache.items.count, 4, "Retained bytes must not fabricate a larger authorized queue")
        for (media, url) in zip(expanded.items, files) {
            XCTAssertEqual(player.cache.file(for: media), url)
        }
        XCTAssertTrue(player.player.currentItem === current)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        for _ in 0..<200 where player.player.currentTime().seconds <= position {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(player.player.currentTime().seconds, position, "Local media time must continue through the short refresh")
        let commitsAfter = await transport.nextCommits
        XCTAssertEqual(commitsAfter, commits)
    }

    @MainActor func testCancelledActivationCannotClearReplacementDuringConflictRecovery() async throws {
        let audio = ReconciliationActivationSession()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3, audioSession: audio)
        defer { audio.releaseAll(); player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        audio.hold = true
        player.player.pause()
        await player.reconcile(report: false)
        for _ in 0..<500 where audio.waiting.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(audio.waiting.count, 1)
        let retiredActivation = audio.calls
        await transport.conflictNextWithAuthority(current: 2, revision: 2)
        // Establish the conflict's paused verification boundary before allowing
        // confirmation to create the replacement activation. A cached advance
        // calls play() immediately; AVFoundation settles its time-control state
        // asynchronously, independently of this fixture's immediate HTTP reply.
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let verifying = await transport.stateRequestWaiting
        XCTAssertTrue(verifying)
        for _ in 0..<500 where player.player.timeControlStatus != .paused { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.player.timeControlStatus, .paused)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(audio.waiting.count, 1, "Verification cannot activate output before confirming authorization")
        XCTAssertEqual(audio.calls, retiredActivation)
        await transport.releaseStateRequests()
        for _ in 0..<500 where audio.waiting.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(audio.waiting.count, 2)
        let before = audio.calls
        audio.releaseFirst()
        for _ in 0..<500 where !audio.completed.contains(retiredActivation) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(audio.cancelled.contains(retiredActivation), "Exercise the cancelled task's defer, not an unrelated activation")
        XCTAssertFalse(audio.completed.contains(before), "The replacement activation must remain held while the retired task returns")
        XCTAssertEqual(audio.waiting.count, 1)
        player.handleAudioSessionLifecycle(.inactive(.system))
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(audio.calls, before, "Cancelled activation must not clear the replacement task reference")
        audio.releaseAll()
        for _ in 0..<500 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
    }

    @MainActor func testConflictVerificationProtectionExpiresWithoutResumingOrLeakingAssertion() async throws {
        let assertions = ReconciliationAssertions()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3, backgroundTasks: assertions)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await transport.conflictNextWithAuthority(current: 2, revision: 2)
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(assertions.hasVerification)
        assertions.expireVerification()
        XCTAssertFalse(assertions.hasVerification)
        await transport.releaseStateRequests()
        for _ in 0..<500 where player.message != "The queue changed. Tap Play to continue." { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        player.stop()
        XCTAssertTrue(assertions.active.isEmpty)
        XCTAssertEqual(assertions.duplicateEnds, 0)
    }

    @MainActor func testConflictReadConfirmsCachedItemWithoutReplayingSkipOrReplacingAudio() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await transport.conflictNextWithAuthority(current: 2, revision: 2)
        await transport.holdStateRequests()
        await player.send("next")
        let cachedItem = player.player.currentItem
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.stateRequestWaiting
        XCTAssertTrue(waiting)
        XCTAssertEqual(player.player.rate, 0, "Unverified ownership/queue must block playback")
        XCTAssertFalse(player.showsPauseControl)
        await transport.releaseStateRequests()
        for _ in 0..<500 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertTrue(player.player.currentItem === cachedItem, "Confirmation must preserve the prepared local item")
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 1, "A 409 permits a read, never a repeated Next")
    }

    @MainActor func testConflictReadAdoptsNewerSameOwnerPlaybackWithoutAnExtraNext() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop() }
        try await settleSourceFixture(player)
        await transport.conflictNextWithAuthority(current: 3, revision: 3)
        await player.send("next")
        for _ in 0..<500 where player.state?.currentTrackId != 3 || !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 3)
        XCTAssertTrue(player.isPlaying)
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 1)
    }

    @MainActor func testSameSongAndOptimisticCountersWithoutReceiptCannotResumeOldPosition() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        // Concurrent remote Play of the same target can produce identical
        // optimistic counters without committing this device's cached Next.
        await transport.conflictNextWithAuthority(current: 2, revision: 2, committed: false)
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        await transport.releaseStateRequests()
        for _ in 0..<500 where player.message != "The queue changed. Tap Play to continue." { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.message, "The queue changed. Tap Play to continue.")
    }

    @MainActor func testNewNextDuringConflictReadReactivatesAndAdvancesOnlyOnce() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await transport.allowTransitionsImmediately()
        await transport.conflictNextWithAuthority(current: 2, revision: 2)
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let verifying = await transport.stateRequestWaiting
        XCTAssertTrue(verifying, "Exercise the held conflict verification read")
        let next = Task { await player.send("next") }
        for _ in 0..<100 where !player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.navigationPending)
        await transport.releaseStateRequests(); await next.value
        for _ in 0..<500 where player.state?.currentTrackId != 3 || !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 3)
        XCTAssertTrue(player.isPlaying)
        // Cached audio starts before its asynchronous journal POST. Wait for
        // the actual transport observation before asserting the exact count.
        for _ in 0..<500 {
            if await transport.nextRequests >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await transport.nextRequests
        let commits = await transport.nextCommits
        XCTAssertEqual(requests, 2, "The rejected Next plus exactly one new explicit Next")
        XCTAssertEqual(commits, 1, "Only the new explicit Next commits after verification")
    }

    @MainActor func testRetryDuringConflictReadWaitsForVerificationThenHonorsExplicitPlay() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await transport.conflictNextWithAuthority(current: 2, revision: 2, committed: false)
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        player.retry()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        await transport.releaseStateRequests()
        for _ in 0..<500 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 1)
    }

    @MainActor func testConflictReadCannotResumePausedOrTransferredPlayback() async throws {
        for transfer in [false, true] {
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
            defer { player.stop() }
            try await settleSourceFixture(player)
            await transport.conflictNextWithAuthority(current: 3, revision: 3, owner: transfer ? "other" : nil, playing: transfer)
            await player.send("next")
            for _ in 0..<500 where player.state?.queueRevision != 3 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.queueRevision, 3)
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertFalse(player.isPlaying)
            if !transfer { XCTAssertFalse(player.showsPauseControl) }
        }
    }

    @MainActor func testPauseWhileConflictReadWaitsCannotBeUndoneByPlayingResponse() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releaseStateRequests() } }
        try await settleSourceFixture(player)
        await transport.conflictNextWithAuthority(current: 2, revision: 2)
        await transport.holdStateRequests()
        await player.send("next")
        for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let pause = Task { await player.send("pause") }
        for _ in 0..<20 { await Task.yield() }
        await transport.releaseStateRequests(); await pause.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.state?.playing, false)
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 1)
        await player.send("resume")
        for _ in 0..<500 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying, "A completed barrier must not block later explicit Play")
    }

    @MainActor func testInterruptionOrAudiobookHandoffDuringConflictReadRevokesAutomaticResume() async throws {
        for audiobook in [false, true] {
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
            defer { player.stop(); Task { await transport.releaseStateRequests() } }
            try await settleSourceFixture(player)
            await transport.conflictNextWithAuthority(current: 2, revision: 2)
            await transport.holdStateRequests()
            await player.send("next")
            for _ in 0..<500 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            if audiobook { player.suspendForAudiobook() }
            else {
                player.handleAudioSessionLifecycle(.inactive(.system))
                player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
            }
            await transport.releaseStateRequests()
            for _ in 0..<100 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertFalse(player.showsPauseControl)
            let readsBeforeResume = await transport.stateRequests
            await player.send("resume")
            let sample = player.player.currentTime().seconds
            let baseline = sample.isFinite ? sample : 0
            for _ in 0..<500 where !player.playbackProgressConfirmed || player.player.currentTime().seconds <= baseline + 0.1 {
                player.checkPlaybackProgress()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(player.playbackProgressConfirmed, audiobook ? "Explicit music Resume must survive a cancelled audiobook-handoff verification" : "Explicit Resume must survive an interruption")
            XCTAssertGreaterThan(player.player.currentTime().seconds, baseline + 0.1)
            if audiobook {
                let readsAfterResume = await transport.stateRequests
                XCTAssertGreaterThan(readsAfterResume, readsBeforeResume, "The new request must expedite a fresh canonical ownership read")
            }
        }
    }

    @MainActor private func settleSourceFixture(_ player: PlaybackCoordinator) async throws {
        for _ in 0..<500 where player.reconciling || player.historyRevision == 0 {
            if !player.reconciling { await player.reconcile() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.reconciling); XCTAssertGreaterThan(player.historyRevision, 0)
    }

    @MainActor func testCurrentSourceResumeAndShuffleSupersedeUnsentSelectionWithoutRestartingQueue() async throws {
        for shuffle in [false, true] {
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
            defer { player.stop(); Task { await transport.releasePoll() } }
            try await settleSourceFixture(player)
            let current = LibrarySource(kind: "channels", id: "current")
            let other = LibrarySource(kind: "playlists", id: "other")
            await transport.setContext(current, playing: shuffle, shuffled: true)
            await player.reconcile(report: false)
            XCTAssertTrue(player.isCurrentSource(current))
            await transport.delayPoll()
            let first = Task { await player.toggleSource(other) }
            for _ in 0..<300 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let waiting = await transport.pollWaiting
            XCTAssertTrue(waiting)
            let latest = Task {
                if shuffle { await player.shuffleSource(current) } else { await player.toggleSource(current) }
            }
            if shuffle {
                for _ in 0..<100 where !player.isSourceActionPending(current) { await Task.yield() }
                XCTAssertTrue(player.isSourceActionPending(current))
            } else {
                for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(player.playbackProgressConfirmed, "Resuming the cached current source must finish before the older selection GET")
            }
            await transport.releasePoll(); await first.value; await latest.value
            let selections = await transport.selectedSources
            XCTAssertTrue(selections.isEmpty, "Resume/Shuffle of the still-current source must not rebuild its queue")
            let actions = await transport.genericSourceCommands.filter { $0.1 == current }.map(\.0)
            XCTAssertEqual(actions, shuffle ? ["shuffle"] : [], "Cached Resume must not require a mutating server command")
            XCTAssertTrue(player.isCurrentSource(current)); XCTAssertEqual(player.state?.currentTrackId, 1)
            XCTAssertEqual(player.state?.upcomingTrackIds, [2,3])
        }
    }

    @MainActor func testCachedResumeSupersedesUnsentShufflePreflight() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releasePoll() } }
        try await settleSourceFixture(player)
        let source = LibrarySource(kind: "albums", id: "current")
        await transport.setContext(source, playing: false)
        await player.reconcile(report: false)
        let before = await transport.genericSourceCommands.count
        await transport.delayPoll()
        let obsolete = Task { await player.send("shuffle", expectedSource: source) }
        for _ in 0..<300 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.pollWaiting
        XCTAssertTrue(waiting)
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackProgressConfirmed, "Local audio must not await an older unsent control")
        await transport.releasePoll(); await obsolete.value
        let after = await transport.genericSourceCommands.count
        XCTAssertEqual(after, before, "An older unsent command cannot apply its stale paused state after Resume")
        XCTAssertEqual(player.state?.playing, true)
        XCTAssertTrue(player.playbackProgressConfirmed)
    }

    @MainActor func testCurrentSourceActionCannotMutateASelectionThatAlreadyCommitted() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releaseCommittedSelection() } }
        try await settleSourceFixture(player)
        let current = LibrarySource(kind: "albums", id: "current"), other = LibrarySource(kind: "playlists", id: "other")
        await transport.setContext(current, playing: false)
        await player.reconcile(report: false)
        let before = await transport.genericSourceCommands.count
        await transport.holdCommittedSelection()
        let first = Task { await player.toggleSource(other) }
        for _ in 0..<300 { if await transport.selectionResponseWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.selectionResponseWaiting
        XCTAssertTrue(waiting)
        let latest = Task { await player.toggleSource(current) }
        for _ in 0..<100 where !player.isSourceActionPending(current) { await Task.yield() }
        await transport.releaseCommittedSelection(); await first.value; await latest.value
        let after = await transport.genericSourceCommands.count
        XCTAssertEqual(after, before, "A current-source command must not be silently redirected to another collection")
        XCTAssertTrue(player.isCurrentSource(other))
        XCTAssertEqual(player.message, "Playback changed. Choose Play on this collection again.")
    }

    @MainActor func testLaterCollectionInvalidatesQueuedCurrentSourceResume() async throws {
        let audio = ReconciliationActivationSession()
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3, audioSession: audio)
        defer { audio.releaseAll(); player.stop() }
        try await settleSourceFixture(player)
        let current = LibrarySource(kind: "albums", id: "current"), latestSource = LibrarySource(kind: "favorites", id: "liked")
        await transport.setContext(current, playing: false)
        await player.reconcile(report: false)
        audio.hold = true
        let resume = Task { await player.toggleSource(current) }
        for _ in 0..<300 where audio.waiting.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(audio.waiting.isEmpty, "Hold the actual local activation; cached Resume must never issue a state preflight")
        let latest = Task { await player.toggleSource(latestSource) }
        for _ in 0..<100 where !player.isSourceActionPending(latestSource) { await Task.yield() }
        audio.releaseAll(); await resume.value; await latest.value
        let commands = await transport.genericSourceCommands.filter { $0.1 == current }
        XCTAssertTrue(commands.isEmpty)
        let sources = await transport.selectedSources
        XCTAssertEqual(sources, [latestSource])
        XCTAssertTrue(player.isCurrentSource(latestSource))
    }

    @MainActor func testAudiobookReturnStartsRetainedMusicOfflineAndSkipsItsCachedQueue() async throws {
        for action in ["resume", "channel", "shortcut"] {
            let source = LibrarySource(kind: "channels", id: "spectrum")
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, extendedCache: true, source: source)
            defer { player.stop() }
            try await settleSourceFixture(player)
            // Collection Play needs the ordered queue metadata returned by the
            // current server, not the fixture's legacy manifest without it.
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", windowCount: 4)
            XCTAssertNotNil(AuthorizedQueueWindow(manifest: manifest, state: try XCTUnwrap(player.state)))
            let files = try (1...4).map { id in
                let media = try XCTUnwrap(player.cache.completedMedia(id))
                return try XCTUnwrap(player.cache.file(for: media))
            }
            let bytes = player.cache.downloadedBytes
            player.suspendForAudiobook()
            await player.reconcile(report: false)
            await transport.setNetworkUnavailable(true)
            var musicIntent = false
            player.onExplicitMusic = { musicIntent = true }
            if action == "channel" { await player.play(source: source) }
            else if action == "shortcut" {
                let resumed = await player.resumeMusicFromQuickAction()
                XCTAssertTrue(resumed)
            } else { await player.send("resume") }
            for id in 1...3 {
                if id > 1 { await player.send("next") }
                for _ in 0..<500 where !player.playbackProgressConfirmed || player.state?.currentTrackId != id {
                    player.checkPlaybackProgress()
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(player.state?.currentTrackId, id)
                XCTAssertTrue(player.playbackProgressConfirmed, "\(action), track \(id): returning from a book must play retained music with the server unavailable")
                XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, files[id - 1])
                XCTAssertNil(player.message)
            }
            XCTAssertTrue(musicIntent)
            XCTAssertEqual(player.cache.downloadedBytes, bytes)
            let selections = await transport.cachedSelectionCommits
            let nexts = await transport.nextCommits
            XCTAssertEqual(selections, 0)
            XCTAssertEqual(nexts, 0, "Playback and repeated skips must precede server acknowledgement")
        }
    }

    @MainActor func testMusicCacheSurvivesAudiobookSuspensionAndExplicitMusicResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
        defer { player.stop() }
        await transport.allowTransitionsImmediately()
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
        let files = try manifest.items.map { try XCTUnwrap(player.cache.file(for: $0)) }
        let bytes = player.cache.downloadedBytes
        let current = try XCTUnwrap(player.player.currentItem)
        player.suspendForAudiobook() // Production music side of book installation.
        await player.reconcile(report: false)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertTrue(player.player.currentItem === current)
        XCTAssertEqual(player.cache.downloadedBytes, bytes)
        for (media, url) in zip(manifest.items, files) {
            XCTAssertEqual(player.cache.file(for: media), url)
        }
        var musicIntent = false
        player.onExplicitMusic = { musicIntent = true }
        await player.send("resume")
        for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(musicIntent)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertTrue(player.player.currentItem === current, "Same-queue resumption should preserve the installed music item")
        XCTAssertEqual(player.cache.downloadedBytes, bytes)
    }

    @MainActor func testNewCollectionPlaySupersedesBlockedCollectionWithoutDroppingTheTap() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 3)
        defer { player.stop(); Task { await transport.releasePoll() } }
        try await settleSourceFixture(player)
        let earlier = LibrarySource(kind: "albums", id: "earlier")
        let middle = LibrarySource(kind: "playlists", id: "middle")
        let latest = LibrarySource(kind: "favorites", id: "liked")
        await transport.delayPoll()
        let first = Task { await player.toggleSource(earlier) }
        for _ in 0..<300 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.pollWaiting
        XCTAssertTrue(waiting)
        XCTAssertTrue(player.isSourceActionPending(earlier))
        XCTAssertFalse(player.isSourceActionPending(latest), "Another section's control must remain available")
        let second = Task { await player.shuffleSource(middle) }
        for _ in 0..<100 where !player.isSourceActionPending(middle) { await Task.yield() }
        let third = Task { await player.toggleSource(latest) }
        for _ in 0..<100 where !player.isSourceActionPending(latest) { await Task.yield() }
        XCTAssertTrue(player.isSourceActionPending(latest))
        await player.toggleSource(latest) // Duplicate tap on the pending source is coalesced.
        await transport.releasePoll(); await first.value; await second.value; await third.value
        let sources = await transport.selectedSources
        XCTAssertEqual(sources, [latest], "Only the latest unsent collection selection should reach the server")
        XCTAssertFalse(player.isSourceActionPending(latest))
    }

    @MainActor func testCacheResizeProtectsNewlyEnqueuedFilesAndReclaimsRetiredItems() async throws {
        for off in [true, false] {
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 4)
            defer { player.stop(); Task { await transport.allowTransitionsImmediately(); await transport.releaseNext() } }
            await transport.allowTransitionsImmediately()
            let current = try XCTUnwrap(player.player.currentItem)
            let firstURL = try XCTUnwrap((current.asset as? AVURLAsset)?.url)
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
            // Replace future files after the current item's KVO has settled. This
            // exercises real coordinator insertion without manually protecting URLs.
            for id in 2...4 { player.cache.invalidate(id) }
            await player.cache.fill(manifest, api: player.api)
            try await player.refreshCachedSuccessors(manifest, expectedRevision: try XCTUnwrap(player.state?.queueRevision))
            XCTAssertTrue(player.player.currentItem === current)
            let installed = player.player.items().compactMap { ($0.asset as? AVURLAsset)?.url }
            XCTAssertEqual(installed.count, 4)
            let smallerLimit = off ? 0 : player.cache.downloadedBytes / 4
            player.cache.configure(PredictiveCachePlan(mode: off ? .off : .baseline, byteLimit: smallerLimit,
                                                       windowCount: off ? 0 : 4, allowDownloads: !off), cellular: false)
            for url in installed {
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Every installed future asset must survive resizing")
                let frames = try autoreleasepool { try AVAudioFile(forReading: url).length }
                XCTAssertGreaterThan(frames, 0, "Installed media must remain reopenable")
            }
            await player.send("next")
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.currentTrackId, 2)
            XCTAssertTrue(player.playbackProgressConfirmed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path), "Uninstalled audio must be reclaimed under the smaller budget")
            XCTAssertEqual((player.player.currentItem?.asset as? AVURLAsset)?.url, installed[1])
        }
    }

    @MainActor func testExpandedCacheSkipsRemainLocalWhileFirstServerAcknowledgementIsHeld() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true, preloadCachedAssets: true)
        defer { player.stop(); Task { await transport.allowTransitionsImmediately(); await transport.releaseNext() } }
        for _ in 0..<300 where (player.state?.upcomingTrackIds?.count ?? 0) < 11 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(player.state?.upcomingTrackIds?.count, 11)
        try await settleSourceFixture(player)
        let beforeHeartbeat = await transport.observations.count
        await player.reconcile()
        let afterHeartbeat = await transport.observations.count
        XCTAssertGreaterThan(afterHeartbeat, beforeHeartbeat, "Exercise a full heartbeat reply before navigating")
        XCTAssertEqual(player.state?.upcomingTrackIds, Array(2...12), "A matching full heartbeat must retain the authorized extended queue")
        var measurements: [Double] = []
        var progressMeasurements: [Double] = []
        // The real AVPlayer advances using local audio; the first POST remains
        // deliberately unresolved throughout seven successive navigations.
        for next in 2...8 {
            let started = ProcessInfo.processInfo.systemUptime
            var commandMilliseconds: Double?
            let navigation = Task {
                await player.send("next")
                commandMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
            }
            for _ in 0..<500 where commandMilliseconds == nil { try await Task.sleep(for: .milliseconds(10)) }
            guard let commandMilliseconds else {
                navigation.cancel(); XCTFail("Cached Next to fixture item \(next) waited for the held server acknowledgement; completed command milliseconds: \(measurements)"); return
            }
            measurements.append(commandMilliseconds)
            XCTAssertEqual(player.state?.currentTrackId, next)
            for _ in 0..<500 where player.navigationPending { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(player.navigationPending)
            XCTAssertTrue(player.playbackProgressConfirmed)
            progressMeasurements.append((ProcessInfo.processInfo.systemUptime - started) * 1000)
            XCTAssertTrue((player.player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true)
        }
        let commitsBeforeRelease = await transport.nextCommits
        XCTAssertEqual(commitsBeforeRelease, 0, "Local transitions must not wait for acknowledgement")
        // Emit simulator observations, not physical-device performance claims.
        print("Expanded cache local navigation milliseconds: \(measurements)")
        print("Expanded cache observed media-progress milliseconds: \(progressMeasurements)")
        await transport.allowTransitionsImmediately(); await transport.releaseNext()
        for _ in 0..<500 { if await transport.nextCommits == 7 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 7); XCTAssertEqual(player.state?.currentTrackId, 8)
        XCTAssertEqual(player.state?.upcomingTrackIds, [9,10,11,12])
    }

    @MainActor func testFullHeartbeatInvalidatesEditedAuthorizedQueue() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, queueSize: 12, extendedCache: true)
        defer { player.stop() }
        try await settleSourceFixture(player)
        XCTAssertEqual(player.state?.upcomingTrackIds, Array(2...12))
        // Retain the files and installed player while preventing a later manifest
        // from granting a new window during this heartbeat-only regression.
        var plan = player.cache.plan; plan.allowDownloads = false
        player.cache.configure(plan, cellular: false)
        await transport.overrideHeartbeatUpcoming([2,3,99])
        await player.reconcile()
        XCTAssertEqual(player.state?.upcomingTrackIds, [2,3,99], "A changed prefix must revoke the manifest's authorization")
        await transport.overrideHeartbeatUpcoming(nil)
        await player.reconcile()
        XCTAssertEqual(player.state?.upcomingTrackIds, [2,3,4], "A later matching prefix cannot revive a revoked window without a new manifest")
    }

    @MainActor func testNewPlaybackFromEachSourceDoesNotWaitForPredictiveDownloads() async throws {
        // Start each case with a fresh, actively held transfer. A prior play's
        // cancellation must not accidentally remove contention for later cases.
        for kind in ["channels", "playlists", "favorites", "albums", "catalog"] {
            let probe = StartupCacheProbe()
            let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, downloadProbe: probe)
            defer { player.stop(); Task { await probe.releaseDownloads() } }
            await transport.allowTransitionsImmediately()
            player.cache.invalidate(4)
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original")
            await probe.holdDownloads()
            let speculative = Task { await player.cache.fill(manifest, api: player.api) }
            for _ in 0..<300 { if await probe.waiting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let waiting = await probe.waiting
            XCTAssertTrue(waiting, "Establish active speculative work before each \(kind) selection")
            let started = ProcessInfo.processInfo.systemUptime
            await player.play(source: LibrarySource(kind: kind, id: "fixture"), trackId: 2)
            let commandMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
            for _ in 0..<500 where !player.playbackProgressConfirmed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(player.state?.currentTrackId, 2)
            XCTAssertTrue(player.playbackProgressConfirmed, "Explicit playback must outrank speculative cache work from \(kind)")
            print("SOURCE_LATENCY kind=\(kind) command_ms=\(commandMilliseconds) progress_ms=\((ProcessInfo.processInfo.systemUptime-started)*1000)")
            speculative.cancel()
            await probe.releaseDownloads(); await speculative.value
        }
    }
}

private actor CachePathInvalidationProbe {
    private(set) var count = 0
    func record() { count += 1 }
}

@MainActor private final class ReconciliationAssertions: PlaybackBackgroundTasks {
    private var sequence = 0
    private(set) var active: Set<UIBackgroundTaskIdentifier> = []
    private var verification: (UIBackgroundTaskIdentifier, @MainActor @Sendable () -> Void)?
    private(set) var duplicateEnds = 0
    var hasVerification: Bool { verification.map { active.contains($0.0) } ?? false }
    func begin(_ name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        sequence += 1
        let id = UIBackgroundTaskIdentifier(rawValue: sequence)
        active.insert(id)
        if name == "Verify playback transition" { verification = (id, expiration) }
        return id
    }
    func end(_ identifier: UIBackgroundTaskIdentifier) {
        if active.remove(identifier) == nil { duplicateEnds += 1 }
    }
    func expireVerification() { verification?.1() }
}

@MainActor private final class ReconciliationActivationSession: PlaybackAudioSession {
    var hold = false
    private(set) var calls = 0
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var completed: Set<Int> = []
    private(set) var cancelled: Set<Int> = []
    func activate() async throws {
        calls += 1
        let call = calls
        if hold { await withCheckedContinuation { waiting.append($0) } }
        completed.insert(call)
        if Task.isCancelled { cancelled.insert(call) }
    }
    func deactivate() async throws {}
    func releaseFirst() { if !waiting.isEmpty { waiting.removeFirst().resume() } }
    func releaseAll() { hold = false; while !waiting.isEmpty { releaseFirst() } }
}
