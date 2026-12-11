import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

extension PlaybackTransitionTests {
    @MainActor func testSleepDeadlinePausesCachedAudioImmediatelyWhileOfflineAndCannotAutoResume() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        let file = try XCTUnwrap((item.asset as? AVURLAsset)?.url)
        await transport.setNetworkUnavailable(true)
        let now = Date()
        player.setSleepTimer(.minutes(30), now: now)
        XCTAssertTrue(player.checkSleepTimer(now: now.addingTimeInterval(1800)))
        XCTAssertEqual(player.player.rate, 0, "Stopping local audio cannot wait for the server")
        XCTAssertFalse(player.sleepTimer.isActive)
        XCTAssertFalse(player.checkSleepTimer(now: now.addingTimeInterval(1801)))
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Timer expiry must retain cached files")
    }
    @MainActor func testEndOfSongSleepTimerBlocksCachedAutoAdvanceAndRepeat() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        await transport.setNetworkUnavailable(true)
        player.setSleepTimer(.endOfSong)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<100 where player.sleepTimer.isActive { await Task.yield() }
        XCTAssertFalse(player.sleepTimer.isActive)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertTrue(player.player.currentItem === item)
    }
    @MainActor func testSleepDeadlineSurvivesNaturalCachedSongTransition() async throws {
        let (player, _) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        player.setSleepTimer(.minutes(90))
        let deadline = player.sleepTimer.deadline
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: try XCTUnwrap(player.player.currentItem))
        for _ in 0..<200 where player.state?.currentTrackId != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.state?.currentTrackId, 2)
        XCTAssertEqual(player.sleepTimer.deadline, deadline)
        XCTAssertTrue(player.sleepTimer.isActive)
    }
    @MainActor func testSleepCancellationHandoffAndStopNeverPauseANewerPlayback() async throws {
        let (player, _) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        let now = Date()
        player.setSleepTimer(.minutes(30), now: now)
        player.setSleepTimer(.off)
        XCTAssertFalse(player.checkSleepTimer(now: now.addingTimeInterval(1800)))
        XCTAssertTrue(player.isPlaying)
        player.setSleepTimer(.minutes(30), now: now)
        player.suspendForAudiobook()
        XCTAssertFalse(player.sleepTimer.isActive)
        XCTAssertFalse(player.checkSleepTimer(now: now.addingTimeInterval(1800)))
        XCTAssertFalse(player.canSetSleepTimer)
        player.stop()
        XCTAssertFalse(player.sleepTimer.isActive)
    }
    @MainActor func testExpiredTimerPauseCannotRunAfterImmediateAudiobookHandoff() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { player.stop() }
        let now = Date()
        player.setSleepTimer(.minutes(30), now: now)
        XCTAssertTrue(player.checkSleepTimer(now: now.addingTimeInterval(1800)))
        player.suspendForAudiobook()
        try await Task.sleep(for: .milliseconds(150))
        let playing = await transport.serverIsPlaying
        XCTAssertTrue(playing, "An unsent timer pause cannot mutate playback after a book takes over")
    }
}
