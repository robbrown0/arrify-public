import XCTest
import UIKit
@preconcurrency import AVFoundation
@testable import Arrify

@MainActor final class HomeScreenQuickActionTests: XCTestCase {
    private func item(_ action: HomeScreenQuickAction) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: action.rawValue, localizedTitle: "Resume")
    }
    private func drain(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Shortcut delivery did not reach its expected state")
    }
    func testColdShortcutWaitsForAuthenticatedRestoreAndInFlightDuplicateExecutesOnce() async throws {
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID(), shortcut = item(.music)
        var actions: [HomeScreenQuickAction] = [], results: [Bool] = []
        inbox.receive(shortcut) { results.append($0) }
        inbox.bind(authentication: authentication, executor: { action, ticket in
            XCTAssertEqual(ticket, authentication); actions.append(action); return true
        }, report: { _ in XCTFail("Unexpected sign-in error") })
        inbox.receive(shortcut) { results.append($0) }
        await Task.yield(); XCTAssertTrue(actions.isEmpty)
        inbox.restored(authentication: authentication, signedIn: true)
        try await drain { results.count == 2 }
        XCTAssertEqual(actions, [.music]); XCTAssertEqual(results, [true, true])
        inbox.receive(shortcut) { results.append($0) }
        try await drain { results.count == 3 }
        XCTAssertEqual(actions, [.music, .music]); XCTAssertEqual(results, [true, true, true])
    }
    func testSameWarmItemCanExecuteAgainAndAfterAccountChanges() async throws {
        let inbox = HomeScreenQuickActionInbox(), first = UUID(), second = UUID(), shortcut = item(.music)
        var accounts: [UUID] = [], results: [Bool] = []
        inbox.bind(authentication: first, executor: { action, ticket in
            XCTAssertEqual(action, .music); accounts.append(ticket); return true
        }, report: { _ in })
        inbox.restored(authentication: first, signedIn: true)
        inbox.receive(shortcut) { results.append($0) }
        try await drain { results.count == 1 }
        inbox.receive(shortcut) { results.append($0) }
        try await drain { results.count == 2 }
        inbox.authenticationChanged(second)
        inbox.restored(authentication: second, signedIn: true)
        inbox.receive(shortcut) { results.append($0) }
        try await drain { results.count == 3 }
        XCTAssertEqual(accounts, [first, first, second])
        XCTAssertEqual(results, [true, true, true])
    }

    func testWarmLatestShortcutSupersedesHeldDeliveryAndOwnPlayDoesNotCancelItself() async throws {
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID()
        let held = QuickActionLatch()
        var actions: [HomeScreenQuickAction] = [], results: [Bool] = []
        inbox.bind(authentication: authentication, executor: { action, _ in
            actions.append(action)
            inbox.userPlaybackIntent() // The shortcut's own explicit play.
            if action == .music { await held.wait() }
            return true
        }, report: { _ in })
        inbox.restored(authentication: authentication, signedIn: true)
        inbox.receive(item(.music)) { results.append($0) }
        try await drain { held.waiting }
        inbox.receive(item(.audiobook)) { results.append($0) }
        try await drain { results.count == 2 }
        held.open(); await Task.yield()
        XCTAssertEqual(actions, [.music, .audiobook]); XCTAssertEqual(results, [false, true])
        XCTAssertFalse(inbox.hasPendingAction)
    }
    func testRestoreFailureAndAccountChangeNeverCarryShortcutIntoLaterLogin() async throws {
        for signOut in [false, true] {
            let inbox = HomeScreenQuickActionInbox(), first = UUID(), second = UUID()
            var count = 0, messages: [String] = [], results: [Bool] = []
            inbox.bind(authentication: first, executor: { _, _ in count += 1; return true }, report: { messages.append($0) })
            inbox.receive(item(.audiobook)) { results.append($0) }
            if signOut { inbox.authenticationChanged(second) }
            else { inbox.restored(authentication: first, signedIn: false); inbox.authenticationChanged(second) }
            inbox.restored(authentication: second, signedIn: true)
            await Task.yield()
            XCTAssertEqual(count, 0); XCTAssertEqual(results, [false])
            XCTAssertEqual(messages.count, signOut ? 0 : 1)
            inbox.receive(item(.music)) { results.append($0) }
            try await drain { count == 1 && results.count == 2 }
            XCTAssertEqual(results, [false, true])
        }
    }
    func testUserPauseCancelsActiveShortcutAndLateCompletionCannotRestartDelivery() async throws {
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID(), held = QuickActionLatch()
        var results: [Bool] = [], count = 0
        inbox.bind(authentication: authentication, executor: { _, _ in count += 1; await held.wait(); return true }, report: { _ in })
        inbox.restored(authentication: authentication, signedIn: true)
        inbox.receive(item(.music)) { results.append($0) }
        try await drain { held.waiting }
        inbox.userPlaybackIntent()
        XCTAssertEqual(results, [false]); XCTAssertFalse(inbox.hasPendingAction)
        held.open(); await Task.yield()
        XCTAssertEqual(results, [false]); XCTAssertEqual(count, 1)
    }
    func testOrdinaryLaunchDoesNotAutoplayAndUnknownActionIsRejected() async {
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID()
        var count = 0, results: [Bool] = []
        inbox.bind(authentication: authentication, executor: { _, _ in count += 1; return true }, report: { _ in })
        inbox.restored(authentication: authentication, signedIn: true)
        inbox.receive(UIApplicationShortcutItem(type: "unknown", localizedTitle: "Unknown")) { results.append($0) }
        await Task.yield()
        XCTAssertEqual(count, 0); XCTAssertEqual(results, [false])
    }
    func testHistoryKeepsIndependentAccountBookAndDoesNotContainRawAccountInFilename() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = HomeScreenResumeHistory(directory: directory)
        await history.installedBook("first-book", scope: "first-account")
        await history.installedBook("other-book", scope: "other-account")
        await history.installedBook("latest-book", scope: "first-account")
        let first = await history.lastBook(scope: "first-account"), other = await history.lastBook(scope: "other-account")
        let missing = await history.lastBook(scope: "missing-account")
        XCTAssertEqual(first, "latest-book"); XCTAssertEqual(other, "other-book"); XCTAssertNil(missing)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.allSatisfy { $0.deletingPathExtension().lastPathComponent.count == 64 && !$0.lastPathComponent.contains("account") })
        for file in files { try Data("unreadable".utf8).write(to: file) }
        let invalid = await history.lastBook(scope: "first-account")
        XCTAssertNil(invalid, "Unreadable history must not select another account's book")
    }
    func testHomeMenuExposesGenericIdentificationMusicAndBookActions() throws {
        let items = try XCTUnwrap(Bundle.main.infoDictionary?["UIApplicationShortcutItems"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["UIApplicationShortcutItemType"] as? String },
            [HomeScreenQuickAction.identify.rawValue, HomeScreenQuickAction.music.rawValue, HomeScreenQuickAction.audiobook.rawValue])
        XCTAssertEqual(items.compactMap { $0["UIApplicationShortcutItemTitle"] as? String }, ["Identify song", "Resume Music", "Resume Audiobook"])
        XCTAssertTrue(items.allSatisfy { $0["UIApplicationShortcutItemUserInfo"] == nil })
    }
    func testIdentifyStartsAfterLocalIdentityWhilePlaybackStillWaitsForCacheRestore() async throws {
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID()
        var actions: [HomeScreenQuickAction] = []
        inbox.receive(item(.identify))
        inbox.bind(authentication: authentication, executor: { action, _ in actions.append(action); return true }, report: { _ in XCTFail("Unexpected sign-in error") })
        inbox.canIdentify(authentication: authentication)
        try await drain { actions == [.identify] }
        inbox.receive(item(.music))
        await Task.yield()
        XCTAssertEqual(actions, [.identify], "Music must keep its cache restoration fence")
        inbox.restored(authentication: authentication, signedIn: true)
        try await drain { actions == [.identify, .music] }
    }
    func testIdentifyDoesNotUseAnOldAccountOrStartWhenSignedOut() async throws {
        let inbox = HomeScreenQuickActionInbox(), first = UUID(), second = UUID()
        var count = 0, messages: [String] = []
        inbox.bind(authentication: first, executor: { _, _ in count += 1; return true }, report: { messages.append($0) })
        inbox.receive(item(.identify))
        inbox.authenticationChanged(second)
        inbox.canIdentify(authentication: first)
        inbox.restored(authentication: second, signedIn: false)
        inbox.receive(item(.identify))
        await Task.yield()
        XCTAssertEqual(count, 0); XCTAssertEqual(messages, ["Sign in to identify and save songs."])
    }
}

@MainActor private final class QuickActionLatch {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func open() { continuation?.resume(); continuation = nil }
}

extension PlaybackTransitionTests {
    @MainActor func testColdShortcutRestoresAuthenticationThroughAppModelBeforeResumingMusic() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // Production establishes the authenticated disk scope before filling.
        let (player, transport) = try await fixture(cachedNext: true, musicCacheDirectory: directory.appendingPathComponent("music"))
        let completedBytes = player.cache.downloadedBytes
        XCTAssertGreaterThan(completedBytes, 0)
        let inbox = HomeScreenQuickActionInbox()
        defer { player.stop(); try? FileManager.default.removeItem(at: directory) }
        await player.send("pause")
        var result: Bool?, completions = 0
        inbox.receive(UIApplicationShortcutItem(type: HomeScreenQuickAction.music.rawValue, localizedTitle: "Resume Music")) { result = $0; completions += 1 }
        let model = AppModel(api: player.api, playback: player, quickActions: inbox,
            resumeHistory: HomeScreenResumeHistory(directory: directory))
        defer { model.books.clear() }
        let before = await transport.resumeRequests
        await Task.yield()
        XCTAssertNil(result); XCTAssertFalse(model.signedIn)
        let waiting = await transport.resumeRequests
        XCTAssertEqual(waiting, before, "A cold shortcut cannot play before AppModel restores credentials")
        await model.restore()
        for _ in 0..<500 where result == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.signedIn); XCTAssertFalse(model.restoring)
        XCTAssertEqual(result, true)
        XCTAssertTrue(player.playbackProgressConfirmed)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let resumed = await transport.resumeRequests
        XCTAssertEqual(resumed, before, "Restored authentication must not turn a warm cached Resume into a server mutation")
        XCTAssertEqual(player.cache.downloadedBytes, completedBytes, "Restoring the same authenticated scope must retain warm completed files")
        XCTAssertEqual(completions, 1, "Authenticated restoration executes the pending shortcut once")
    }

    @MainActor func testReplacementMusicPriorityBeginsBeforeExplicitBookHandoff() async throws {
        let (player, _) = try await fixture(cachedNext: true)
        defer { player.stop() }
        var priorities: Set<UUID> = [], protectedHandoff = false
        player.onPlaybackPriority = { token, enabled in
            if enabled { priorities.insert(token) } else { priorities.remove(token) }
        }
        player.onExplicitMusic = { protectedHandoff = !priorities.isEmpty }
        await player.send("resume")
        XCTAssertTrue(protectedHandoff, "The replacement token must already protect the handoff that releases the previous book token")
    }

    @MainActor func testHomeResumeMusicRestoresItsQueueAndPositionAfterAudiobookMode() async throws {
        let (player, transport) = try await fixture(cachedNext: true)
        defer { player.stop() }
        await player.send("pause")
        let sought = await player.player.seek(to: CMTime(seconds: 31.25, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(sought)
        await transport.setPosition(31.25)
        player.suspendForAudiobook()
        let resumed = await player.resumeMusicFromQuickAction()
        XCTAssertTrue(resumed, player.message ?? "Music did not resume")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 31.20)
        let selected = await transport.selectedTracks
        XCTAssertTrue(selected.isEmpty, "Resuming music must not select or replace its independent queue")
    }
}
