import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

@MainActor private struct ContinuityAirPlaySession: PlaybackAudioSession {
    var usesAirPlay: Bool { true }
    func activate() async throws {}
    func deactivate() async throws {}
}

extension PlaybackTransitionTests {
    @MainActor func testDownloadedShuffleTogglesLocallyWhileServerReadRemainsHeld() async throws {
        let (player, transport) = try await fixture(monitorNetwork: false)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer {
            player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root)
            Task { await transport.releaseStateRequests() }
        }
        await transport.holdStateRequests()
        let refresh = Task { await player.reconcile(report: false) }
        for _ in 0..<200 {
            if await transport.stateRequestWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let held = await transport.stateRequestWaiting
        XCTAssertTrue(held)
        await player.playDownloaded(collection, shuffled: true)
        for _ in 0..<500 where !player.isPlaying || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.isPlaying && player.playbackProgressConfirmed,
                      "A request that never responds must not prevent downloaded audio from progressing")
        let engine = player.player, item = try XCTUnwrap(engine.currentItem)
        let queue = try XCTUnwrap(player.downloadedQueue)
        XCTAssertTrue(player.shuffleEnabled)

        // This is the same Shuffle action used by the collection, full player,
        // system controls and CarPlay. Build 90 trapped while evaluating its
        // default argument inside a mutating access to downloadedQueue.
        await player.shuffleSource(collection.source)
        XCTAssertFalse(player.shuffleEnabled)
        await player.send("shuffle")
        XCTAssertTrue(player.shuffleEnabled)
        await player.send("shuffle", shuffle: false)
        XCTAssertFalse(player.shuffleEnabled)
        await player.send("shuffle", shuffle: false)
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(player.downloadedQueue?.id, queue.id)
        XCTAssertEqual(player.downloadedQueue?.occurrence, queue.occurrence)
        XCTAssertEqual(player.currentTrackID, queue.current?.id)
        XCTAssertTrue(player.player === engine && engine.currentItem === item)
        XCTAssertTrue(player.isPlaying)
        let stillHeld = await transport.stateRequestWaiting
        XCTAssertTrue(stillHeld, "Local controls must finish before the held server response is released")
        let nextRequests = await transport.nextRequests
        XCTAssertEqual(nextRequests, 0)
        await transport.releaseStateRequests(); await refresh.value
    }

    @MainActor func testPrematureEOFRecreatesEngineBeforeRetryingHealthyCachedAudio() async throws {
        let (player, transport) = try await fixture(cachedNext: true, restrictDownloadsAfterWarmup: true, monitorNetwork: false)
        defer { player.stop() }
        let engine = player.player, original = try XCTUnwrap(engine.currentItem)
        let media = try XCTUnwrap(player.cache.completedMedia(1))
        let file = try XCTUnwrap(player.cache.file(for: media))
        engine.pause()
        let sought = await engine.seek(to: CMTime(seconds: 47, preferredTimescale: 600))
        XCTAssertTrue(sought); XCTAssertTrue(player.updatePlaybackTimeline())
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: original)
        for _ in 0..<1000 where player.player.currentItem === original || player.recovering || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.player === engine, "A ready item can still belong to an engine that ended prematurely")
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 47)
        XCTAssertEqual(player.cache.file(for: media), file, "One early EOF must not condemn a healthy offline file")
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
    }

    @MainActor func testRepeatedPrematureEOFFallsThroughPromptlyAndBypassesExactCacheAfterRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let streamingFile = directory.appendingPathComponent("stream.wav")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try UITestAudiobookAudio.data(seconds: 180).write(to: streamingFile)
        var requestedURLs: [URL] = []
        let (player, transport) = try await fixture(cachedNext: true, makePlayerItem: { url in
            requestedURLs.append(url)
            return AVPlayerItem(url: url.isFileURL ? url : streamingFile)
        }, restrictDownloadsAfterWarmup: true, musicCacheDirectory: directory, monitorNetwork: false)
        defer { player.stop(); try? FileManager.default.removeItem(at: directory) }
        let original = try XCTUnwrap(player.player.currentItem)
        let media = try XCTUnwrap(player.cache.completedMedia(1))
        let file = try XCTUnwrap(player.cache.file(for: media))
        let playID = player.state?.playId, epoch = player.state?.ownerEpoch
        player.player.pause()
        let sought = await player.player.seek(to: CMTime(seconds: 47, preferredTimescale: 600))
        XCTAssertTrue(sought); XCTAssertTrue(player.updatePlaybackTimeline())
        player.setSleepTimer(.endOfSong)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: original)
        let repair = try await prematureEOFReplacement(player, replacing: original)
        XCTAssertEqual((repair.asset as? AVURLAsset)?.url, file, "First try the local bytes with a fresh engine")
        // Reproduce the field trace: readyToPlay, but another EOF long before
        // duration. The notification must terminate this attempt immediately.
        player.player.pause()
        let started = ProcessInfo.processInfo.systemUptime
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: repair)
        for _ in 0..<400 where !requestedURLs.contains(where: { !$0.isFileURL }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(requestedURLs.contains(where: { !$0.isFileURL }), "Do not wait for the eight-second no-progress timeout after a terminal EOF")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
        for _ in 0..<1000 where player.recovering || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1); XCTAssertEqual(player.state?.playId, playID)
        XCTAssertEqual(player.state?.ownerEpoch, epoch)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 47)
        XCTAssertTrue(player.sleepTimer.isActive)
        XCTAssertNil(player.cache.file(for: media))
        XCTAssertNotNil(player.cache.completedMedia(2), "Do not bypass the successor or clear the cache")
        let scopeValue = await player.api.musicCacheScope(), scope = try XCTUnwrap(scopeValue)
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: scope)
        XCTAssertNil(restarted.completedMedia(1), "Relaunch must not restore the instance that failed a fresh-engine retry")
        XCTAssertNotNil(restarted.completedMedia(2))
        let playing = player.player.currentItem, requests = requestedURLs.count
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: repair)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(player.player.currentItem === playing)
        XCTAssertFalse(player.recovering); XCTAssertEqual(requestedURLs.count, requests, "A late retired-item EOF cannot restart recovery")
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
    }

    @MainActor func testPrematureEOFOnStreamingRecoveryRetriesWithoutProgressTimeoutOrQueueAdvance() async throws {
        let streamingFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try UITestAudiobookAudio.data(seconds: 180).write(to: streamingFile)
        var remoteRequests = 0
        let (player, transport) = try await fixture(cachedNext: true, makePlayerItem: { url in
            if !url.isFileURL { remoteRequests += 1 }
            return AVPlayerItem(url: url.isFileURL ? url : streamingFile)
        }, restrictDownloadsAfterWarmup: true, monitorNetwork: false)
        defer { player.stop(); try? FileManager.default.removeItem(at: streamingFile) }
        let original = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        let sought = await player.player.seek(to: CMTime(seconds: 47, preferredTimescale: 600))
        XCTAssertTrue(sought); XCTAssertTrue(player.updatePlaybackTimeline())
        player.cache.invalidate(1)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: original)
        let repair = try await prematureEOFReplacement(player, replacing: original)
        XCTAssertEqual(remoteRequests, 1)
        player.player.pause()
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: repair)
        for _ in 0..<400 where remoteRequests < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(remoteRequests, 2, "Streaming EOF must end its attempt just as a cached EOF does")
        for _ in 0..<1000 where player.recovering || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 47)
        XCTAssertNotNil(player.cache.completedMedia(2))
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
    }

    @MainActor private func prematureEOFReplacement(_ player: PlaybackCoordinator, replacing original: AVPlayerItem) async throws -> AVPlayerItem {
        for _ in 0..<1000 {
            if let item = player.player.currentItem, item !== original, item.status == .readyToPlay { return item }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Recovery must install a real ready replacement before simulating its EOF")
        return try XCTUnwrap(player.player.currentItem)
    }

    @MainActor func testEOFClockRollbackDoesNotReplayAnAlreadyCompletedSong() async throws {
        let (player, _) = try await fixture(cachedNext: true, audioSession: ContinuityAirPlaySession(), monitorNetwork: false)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        let end = item.duration.seconds - 1
        let landed = await player.player.seek(to: CMTime(seconds: end, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(landed); XCTAssertTrue(player.updatePlaybackTimeline())
        // Simulate the same item's clock moving backward around an AirPlay EOF.
        let rolledBack = await player.player.seek(to: CMTime(seconds: end - 12, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(rolledBack); XCTAssertTrue(player.updatePlaybackTimeline())
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<500 where player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 2, "A completed occurrence must advance instead of replaying its earlier tail")
        XCTAssertFalse(player.player.currentItem === item)
        XCTAssertFalse(player.recovering)
    }

    @MainActor func testPrematureEOFRecoveryResumesAtLastConfirmedPosition() async throws {
        let (player, transport) = try await fixture(cachedNext: true, audioSession: ContinuityAirPlaySession(), monitorNetwork: false)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        player.player.pause()
        let forward = await player.player.seek(to: CMTime(seconds: 40, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(forward); XCTAssertTrue(player.updatePlaybackTimeline())
        let backward = await player.player.seek(to: CMTime(seconds: 24, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(backward); XCTAssertTrue(player.updatePlaybackTimeline())
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<1000 where player.player.currentItem === item || player.recovering || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 1, "A genuinely early EOF must still repair this song")
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 40, "Recovery must not replay an earlier confirmed portion")
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
    }

    @MainActor func testIntentionalBackwardSeekStillRecoversTheEarlierSection() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        player.player.pause()
        let forward = await player.player.seek(to: CMTime(seconds: 179, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(forward); XCTAssertTrue(player.updatePlaybackTimeline())
        await player.send("seek", seek: 24)
        for _ in 0..<1000 where !player.playbackProgressConfirmed || player.player.currentTime().seconds > 40 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertLessThan(player.player.currentTime().seconds, 40)
        let item = try XCTUnwrap(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<1000 where player.player.currentItem === item || player.recovering || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.state?.currentTrackId, 1, "An intentional rewind must retire the old end checkpoint")
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 24)
        XCTAssertLessThan(player.player.currentTime().seconds, 40)
        let commits = await transport.nextCommits
        XCTAssertEqual(commits, 0)
    }

    @MainActor func testDownloadedPlaybackDuringRefreshBindsUnchangedLocalOwner() async throws {
        try await checkDownloadedStartDuringRefresh(change: "none")
    }
    @MainActor func testDownloadedPlaybackDuringRefreshPreservesChangedLocalOwnerConflict() async throws {
        try await checkDownloadedStartDuringRefresh(change: "selection")
    }
    @MainActor func testDownloadedPlaybackDuringRefreshPreservesOtherOwnerConflict() async throws {
        try await checkDownloadedStartDuringRefresh(change: "owner")
    }
    @MainActor private func checkDownloadedStartDuringRefresh(change: String) async throws {
        let (player, transport) = try await fixture(monitorNetwork: false)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer {
            player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root)
            Task { await transport.releaseStateRequests() }
        }
        await transport.enableDownloadedReconciliation()
        await transport.holdStateRequests()
        let refresh = Task { await player.reconcile(report: false) }
        for _ in 0..<200 { if await transport.stateRequestWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.stateRequestWaiting
        XCTAssertTrue(waiting, "Hold a real background read while the downloaded playlist starts")
        await player.playDownloaded(collection)
        let item = try XCTUnwrap(player.player.currentItem)
        XCTAssertTrue((item.asset as? AVURLAsset)?.url.isFileURL == true)
        // AVPlayer starts asynchronously. Keep the server read held until the
        // local file has actually progressed, rather than checking one tick early.
        for _ in 0..<500 where !player.isPlaying || !player.playbackProgressConfirmed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.isPlaying && player.playbackProgressConfirmed,
                      "A synchronization read must not block local file playback")
        if change == "selection" { await transport.advanceExternally() }
        if change == "owner" { await transport.setOwner("other-device") }
        await transport.releaseStateRequests(); await refresh.value
        for _ in 0..<500 {
            if player.downloadedSyncConflict || player.state?.downloadedPlaybackReceipt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let registrations = await transport.downloadedRegistrationCount
        if change == "none" {
            XCTAssertFalse(player.downloadedSyncConflict, "An unchanged owner on this phone is not another device")
            XCTAssertEqual(registrations, 1, "Bind the downloaded queue using the checked server baseline")
            XCTAssertNotNil(player.state?.downloadedPlaybackReceipt, "The response must pass the real receipt validator")
        } else {
            XCTAssertTrue(player.downloadedSyncConflict, "Preserve a genuinely changed selection or owner")
            XCTAssertEqual(registrations, 0, "Never overwrite a newer controller intent or take over another owner")
        }
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(player.isPlaying, "Showing or clearing the conflict must not restart local audio")
    }
}
