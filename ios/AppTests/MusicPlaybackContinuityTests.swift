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
