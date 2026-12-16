import XCTest
import AppIntents
import ArrifyCore
@testable import Arrify

extension PlaybackTransitionTests {
    @MainActor func testNamedDownloadedSongAndGenericSiriNextWorkWithNetworkingBlocked() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        let (downloads, _, root) = try await permanentDownloads(player)
        let model = AppModel(api: player.api, playback: player, musicDownloads: downloads, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { model.books.clear(); player.stop(); downloads.clear(); try? FileManager.default.removeItem(at: root) }
        let resolver = try await SiriContentResolver(api: player.api, downloadsRoot: root)
        await transport.setNetworkUnavailable(true)
        let original = player.player.currentItem
        let found = try await resolver.matching("song Saved song 1")
        let named = try XCTUnwrap(found.first)
        XCTAssertTrue(player.player.currentItem === original, "Name lookup cannot change playback")
        try await model.performSiri(.playNamed(named))
        XCTAssertEqual(player.currentTrackID, 1)
        try await model.performSiri(.transport(.nextSong))
        XCTAssertEqual(player.currentTrackID, 2)
        XCTAssertNotNil(player.downloadedQueue)
        let otherAccount = try XCTUnwrap(SiriContentReference(scope: String(repeating: "b", count: 64), kind: .song, contentId: "3", title: "Other account"))
        do { try await model.performSiri(.playNamed(otherAccount)); XCTFail("A stored shortcut cannot cross accounts") }
        catch { XCTAssertTrue(error is SiriPlaybackError) }
        XCTAssertEqual(player.currentTrackID, 2)
    }
    @MainActor func testSiriSleepTimerAndPauseUseOwnedCachedPlaybackWithoutNetwork() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        let model = AppModel(api: player.api, playback: player, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { model.books.clear(); player.stop() }
        await transport.setNetworkUnavailable(true)
        try await model.performSiri(.sleep(.twoAndHalf))
        XCTAssertEqual(player.sleepTimer.choice, .minutes(150))
        for choice in [SiriSleepDuration.fourHours, .fiveHours, .sixHours] {
            try await model.performSiri(.sleep(choice))
            XCTAssertEqual(player.sleepTimer.choice, .minutes(choice.minutes))
        }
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
        XCTAssertEqual(SiriSleepDuration.allCases.filter { $0 != .end }.map(\.minutes), [30, 60, 90, 120, 150, 180, 240, 300, 360])
        XCTAssertEqual(SiriNarrationSpeed.oneAndHalf.value, 1.5)
        XCTAssertTrue(SiriNarrationSpeed.allCases.allSatisfy { (0.5...3).contains($0.value) })
        XCTAssertEqual(ArrifyShortcuts.appShortcuts.count, 8)
    }
}
