import XCTest
import AppIntents
import ArrifyCore
@testable import Arrify

extension PlaybackTransitionTests {
    @MainActor func testSiriSleepTimerAndPauseUseOwnedCachedPlaybackWithoutNetwork() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        let model = AppModel(api: player.api, playback: player, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { model.books.clear(); player.stop() }
        await transport.setNetworkUnavailable(true)
        try await model.performSiri(.sleep(.twoAndHalf))
        XCTAssertEqual(player.sleepTimer.choice, .minutes(150))
        try await model.performSiri(.cancelSleep)
        XCTAssertFalse(player.sleepTimer.isActive)
        try await model.performSiri(.transport(.pause))
        XCTAssertEqual(player.player.rate, 0)
        try await model.performSiri(.resumeMusic)
        XCTAssertTrue(player.isPlaying, "The shortcut's own playback intent must not cancel itself")
    }
    @MainActor func testSiriTransportAndTimerCannotTakeOverAnotherDevice() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        let model = AppModel(api: player.api, playback: player, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { model.books.clear(); player.stop() }
        await transport.setOwner("another-device")
        await player.reconcile(report: false)
        for _ in 0..<200 where player.ownsOutput { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.ownsOutput)
        for request in [SiriPlaybackRequest.transport(.nextSong), .transport(.pause), .sleep(.hour)] {
            do { try await model.performSiri(request); XCTFail("Generic Siri controls must not take over another device") }
            catch { XCTAssertTrue(error is SiriPlaybackError) }
        }
        XCTAssertFalse(player.sleepTimer.isActive)
    }
    @MainActor func testSiriBookCommandsRejectMusicWithoutMutatingQueue() async throws {
        let (player, _) = try await fixture(cachedNext: true, monitorNetwork: false)
        let model = AppModel(api: player.api, playback: player, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { model.books.clear(); player.stop() }
        let current = player.state?.currentTrackId
        for request in [SiriPlaybackRequest.bookmark, .speed(.oneAndHalf), .transport(.forward), .transport(.back)] {
            do { try await model.performSiri(request); XCTFail("Book-only commands require an active book") }
            catch { XCTAssertTrue(error is SiriPlaybackError) }
        }
        XCTAssertEqual(player.state?.currentTrackId, current)
        XCTAssertTrue(player.isPlaying)
    }
}

final class SiriPlaybackRegistrationTests: XCTestCase {
    func testShortcutParametersUseRequestedDurationsAndBoundedSpeeds() {
        XCTAssertEqual(SiriSleepDuration.allCases.filter { $0 != .end }.map(\.minutes), [30, 60, 90, 120, 150, 180])
        XCTAssertEqual(SiriNarrationSpeed.oneAndHalf.value, 1.5)
        XCTAssertTrue(SiriNarrationSpeed.allCases.allSatisfy { (0.5...3).contains($0.value) })
        XCTAssertEqual(ArrifyShortcuts.appShortcuts.count, 7)
    }
}
