import XCTest
import ShazamKit
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

@MainActor final class SongIdentificationTests: XCTestCase {
    private let song = TaggedSong(id: "12345", title: "First Light", artist: "Arrify Studio", artworkURL: nil,
        appleMusicURL: URL(string: "https://music.apple.com/us/song/12345"), shazamURL: URL(string: "https://www.shazam.com/track/12345"), discovered: Date())
    private func fixture() async -> (SongIdentificationStore, IdentifierFixture, TaggedSongsFiles, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = TaggedSongsFiles(directory: directory), identifier = IdentifierFixture()
        let store = SongIdentificationStore(identifier: identifier, files: files)
        await store.configure(scope: "account-one")
        return (store, identifier, files, directory)
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Identification did not reach its expected state")
    }
    func testOrdinaryLaunchDoesNotRecordAndRepeatedIdentifyCoalesces() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(identifier.captures, 0)
        store.start(); store.start()
        try await wait { identifier.captures == 1 }
        XCTAssertTrue(store.presented); XCTAssertEqual(store.phase, .listening)
        store.close(); identifier.finish(.cancelled)
        await Task.yield()
        XCTAssertFalse(store.presented); XCTAssertTrue(store.songs.isEmpty)
    }
    func testMatchStopsCaptureAndIsDurableWithoutLibraryOptInOrBackendCall() async throws {
        let (store, identifier, files, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.captures == 1 }
        let cancellations = identifier.cancellations
        identifier.finish(.match(song))
        try await wait { if case .match(_, saved: true) = store.phase { return true }; return false }
        XCTAssertGreaterThan(identifier.cancellations, cancellations)
        XCTAssertEqual(store.songs.map(\.id), [song.id]); XCTAssertEqual(identifier.libraryWrites, 0)
        let durable = try await files.load(scope: "account-one")
        XCTAssertEqual(durable.songs.map(\.id), [song.id])
        store.start(); try await wait { identifier.captures == 2 }; identifier.finish(.match(song))
        try await wait { if case .match(_, saved: true) = store.phase { return true }; return false }
        XCTAssertEqual(store.songs.count, 1, "Tagging the same recording refreshes its discovery date")
        await store.addToShazam(song)
        XCTAssertEqual(identifier.libraryWrites, 1)
        await store.addToShazam(song)
        XCTAssertEqual(identifier.libraryWrites, 1, "Repeated taps must not duplicate the explicit write")
    }
    func testPendingSignatureSurvivesRelaunchAndRetryNeverStartsMicrophone() async throws {
        let (store, identifier, files, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.captures == 1 }
        identifier.finish(.failed(signature: Data([1, 2, 3])))
        try await wait { store.pending.count == 1 && store.phase != .listening }
        let pending = try XCTUnwrap(store.pending.first)
        store.close()
        let nextIdentifier = IdentifierFixture(), next = SongIdentificationStore(identifier: nextIdentifier, files: files)
        await next.configure(scope: "account-one")
        XCTAssertEqual(next.pending, [pending]); XCTAssertEqual(nextIdentifier.captures, 0)
        nextIdentifier.retryResult = .match(song)
        next.retryPending(pending.id)
        try await wait { next.songs.count == 1 && next.pending.isEmpty }
        XCTAssertEqual(nextIdentifier.captures, 0); XCTAssertEqual(nextIdentifier.retries, [pending.signature])
        XCTAssertEqual(next.songs.first?.discovered, pending.discovered)
        let durable = try await files.load(scope: "account-one")
        XCTAssertEqual(durable.songs.count, 1); XCTAssertTrue(durable.pending.isEmpty)
        next.clear()
    }
    func testLateCaptureCannotPublishAfterCancellationOrAccountSwitch() async throws {
        let (store, identifier, files, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.captures == 1 }
        store.close(); identifier.finish(.match(song))
        await Task.yield(); await Task.yield()
        XCTAssertTrue(store.songs.isEmpty)
        store.start(); try await wait { identifier.captures == 2 }
        await store.configure(scope: "account-two")
        identifier.finish(.match(song)); await Task.yield(); await Task.yield()
        XCTAssertTrue(store.songs.isEmpty)
        let first = try await files.load(scope: "account-one"), second = try await files.load(scope: "account-two")
        XCTAssertTrue(first.songs.isEmpty); XCTAssertTrue(second.songs.isEmpty)
    }
    func testBackgroundStopsMicrophoneAndForegroundDoesNotAutomaticallyRecord() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.captures == 1 }
        store.setForeground(false); identifier.finish(.cancelled)
        XCTAssertEqual(store.phase, .cancelled)
        store.setForeground(true); await Task.yield()
        XCTAssertEqual(identifier.captures, 1)
    }
    func testWarmQuickActionWaitsForForegroundThenStartsExactlyOnce() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.setForeground(false)
        XCTAssertTrue(store.startFromQuickAction()); XCTAssertTrue(store.startFromQuickAction())
        await Task.yield()
        XCTAssertEqual(identifier.captures, 0); XCTAssertFalse(store.presented)
        store.setForeground(true)
        try await wait { identifier.waiting }
        store.setForeground(true); await Task.yield()
        XCTAssertEqual(identifier.captures, 1); XCTAssertTrue(store.presented)
        store.close(); identifier.finish(.cancelled)
    }
    func testQueuedQuickActionIsDiscardedByCancellationOrAccountChange() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.setForeground(false); XCTAssertTrue(store.startFromQuickAction())
        store.stop(); store.setForeground(true); await Task.yield()
        XCTAssertEqual(identifier.captures, 0)
        store.setForeground(false); XCTAssertTrue(store.startFromQuickAction())
        await store.configure(scope: "other-account")
        store.setForeground(true); await Task.yield()
        XCTAssertEqual(identifier.captures, 0)
    }
    func testExpiredQuickActionCannotStartTheMicrophoneOnALaterAppVisit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let identifier = IdentifierFixture()
        var uptime: TimeInterval = 100
        let store = SongIdentificationStore(identifier: identifier, files: TaggedSongsFiles(directory: directory), uptime: { uptime })
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        await store.configure(scope: "one")
        store.setForeground(false); XCTAssertTrue(store.startFromQuickAction())
        uptime += 31
        store.setForeground(true); await Task.yield()
        XCTAssertEqual(identifier.captures, 0); XCTAssertFalse(store.presented)
    }
    func testCaptureDeadlineCancelsMicrophoneAndCannotAcceptLateMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let identifier = IdentifierFixture(), deadline = IdentificationDeadline()
        let store = SongIdentificationStore(identifier: identifier, files: TaggedSongsFiles(directory: directory), deadline: { await deadline.wait() })
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        await store.configure(scope: "one")
        store.start(); try await wait { identifier.captures == 1 && deadline.waiting }
        deadline.finish(); try await wait { store.phase == .timedOut }
        identifier.finish(.match(song)); await Task.yield()
        XCTAssertTrue(store.songs.isEmpty)
    }
    func testDeniedPermissionAndNoMatchDoNotCreateFakeTags() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        for result in [SongIdentificationResult.microphoneDenied, .noMatch, .failed(signature: nil)] {
            store.start(); try await wait { identifier.waiting }
            identifier.finish(result); try await wait { store.phase != .listening }
            XCTAssertTrue(store.songs.isEmpty); XCTAssertTrue(store.pending.isEmpty)
        }
    }
    func testPendingCapacityDoesNotEvictExistingCapturesAndDoesNotClaimSaved() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        for _ in 0..<TaggedSongsFiles.maximumPending {
            store.start(); try await wait { identifier.waiting }
            identifier.finish(.failed(signature: Data([1])))
            try await wait { store.phase != .listening }
        }
        let before = store.pending
        store.start(); try await wait { identifier.waiting }; identifier.finish(.failed(signature: Data([2])))
        try await wait { store.phase == .failed }
        XCTAssertEqual(store.pending, before); XCTAssertNotNil(store.storageError)
    }
    func testNoMatchPendingTagIsRetainedButNotAutomaticallyRetriedInALoop() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.waiting }; identifier.finish(.failed(signature: Data([1])))
        try await wait { store.pending.count == 1 && store.phase != .listening }
        identifier.retryResult = .noMatch
        store.retryPending(); try await wait { store.pending.first?.noMatch == true && store.retrying == nil }
        store.retryPending(); await Task.yield()
        XCTAssertEqual(identifier.retries.count, 1)
        store.retryPending(store.pending[0].id); try await wait { identifier.retries.count == 2 }
    }
    func testUnreadableHistoryIsPreservedAndNewMatchDoesNotClaimToBeSaved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = TaggedSongsFiles(directory: directory)
        try await files.save(TaggedSongsSnapshot(songs: [song]), scope: "one", revision: 0)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let corrupt = Data("unreadable history".utf8); try corrupt.write(to: file)
        let identifier = IdentifierFixture(), store = SongIdentificationStore(identifier: identifier, files: files)
        await store.configure(scope: "one")
        XCTAssertNotNil(store.storageError)
        store.start(); try await wait { identifier.waiting }; identifier.finish(.match(song))
        try await wait { if case .match(_, saved: false) = store.phase { return true }; return false }
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
        XCTAssertTrue(store.songs.isEmpty); store.clear()
    }
    func testDeletionRejectsAnOlderWriteAndDoesNotExposeRawAccountInFilename() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = TaggedSongsFiles(directory: directory), snapshot = TaggedSongsSnapshot(songs: [song])
        try await files.save(snapshot, scope: "private-user@example.com", revision: 1)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(file.deletingPathExtension().lastPathComponent.count, 64)
        XCTAssertFalse(file.lastPathComponent.contains("private"))
        try await files.remove(scope: "private-user@example.com", revision: 3)
        let accepted = try await files.save(snapshot, scope: "private-user@example.com", revision: 2)
        XCTAssertFalse(accepted)
        let restored = try await files.load(scope: "private-user@example.com")
        XCTAssertTrue(restored.songs.isEmpty)
    }
    func testExplicitShazamFailureKeepsArrifyTagAndAllowsRetry() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.waiting }; identifier.finish(.match(song))
        try await wait { store.songs.count == 1 && store.phase != .listening }
        identifier.failLibrary = true
        await store.addToShazam(song)
        XCTAssertNotNil(store.shazamError); XCTAssertEqual(store.songs.count, 1); XCTAssertTrue(store.shazamSaved.isEmpty)
        identifier.failLibrary = false
        await store.addToShazam(song)
        XCTAssertNil(store.shazamError); XCTAssertTrue(store.shazamSaved.contains(song.id))
    }
    func testFailedRemovalKeepsTheSavedSongVisible() async throws {
        let (store, identifier, _, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.waiting }; identifier.finish(.match(song))
        try await wait { if case .match(_, saved: true) = store.phase { return true }; return false }
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try Data([1]).write(to: file.appendingPathComponent("block-write"))
        await store.removeSong(song.id)
        XCTAssertEqual(store.songs.map(\.id), [song.id]); XCTAssertNotNil(store.storageError)
    }
    func testAccountDeletionErasesDurableHistoryAndRejectsAnInFlightCapture() async throws {
        let (store, identifier, files, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.waiting }; identifier.finish(.match(song))
        try await wait { if case .match(_, saved: true) = store.phase { return true }; return false }
        store.start(); try await wait { identifier.waiting }
        try await store.eraseAccountFiles()
        identifier.finish(.match(song)); await Task.yield(); await Task.yield()
        XCTAssertTrue(store.songs.isEmpty); XCTAssertFalse(store.presented)
        let restored = try await files.load(scope: "account-one")
        XCTAssertTrue(restored.songs.isEmpty)
    }
    func testDeletingPendingTagWhileRetryIsInFlightCannotResurrectIt() async throws {
        let (store, identifier, files, directory) = await fixture()
        defer { store.clear(); try? FileManager.default.removeItem(at: directory) }
        store.start(); try await wait { identifier.waiting }; identifier.finish(.failed(signature: Data([1])))
        try await wait { store.pending.count == 1 && store.phase != .listening }
        let id = store.pending[0].id
        identifier.holdRetries = true
        store.retryPending(id); try await wait { identifier.retryWaiting }
        await store.removePending(id)
        identifier.finishRetry(.match(song)); try await wait { store.retrying == nil }
        XCTAssertTrue(store.songs.isEmpty); XCTAssertTrue(store.pending.isEmpty)
        let restored = try await files.load(scope: "account-one")
        XCTAssertTrue(restored.songs.isEmpty); XCTAssertTrue(restored.pending.isEmpty)
    }
    func testInvalidSavedSignatureIsRejectedWithoutMicrophoneOrNetwork() async {
        let result = await ShazamSongIdentifier().retry(signature: Data([1, 2, 3]))
        XCTAssertEqual(result, .noMatch)
    }
    func testCatalogMatchRequiresTitleAndArtistAndPreservesRecordingQualifiers() throws {
        let data = Data(#"[{"id":1,"title":"FIRST LIGHT","artist":"Arrify Studio","album":"One"},{"id":2,"title":"First Light (Live)","artist":"Arrify Studio","album":"Two"},{"id":3,"title":"First Light","artist":"Cover Artist","album":"Three"}]"#.utf8)
        let tracks = try JSONDecoder().decode([Track].self, from: data)
        XCTAssertEqual(TaggedSongCatalog.candidates(for: song, in: tracks).map(\.id), [1])
    }
}

extension PlaybackTransitionTests {
    @MainActor func testIdentificationFlowPreservesCachedPlaybackWhenArrifyBackendIsUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        let identifier = IdentifierFixture(), store = SongIdentificationStore(identifier: identifier, files: TaggedSongsFiles(directory: directory))
        let model = AppModel(api: player.api, playback: player, quickActions: HomeScreenQuickActionInbox(), songIdentification: store)
        defer { model.books.clear(); store.clear(); player.stop(); try? FileManager.default.removeItem(at: directory) }
        await store.configure(scope: "local-account")
        let item = try XCTUnwrap(player.player.currentItem)
        XCTAssertTrue((item.asset as? AVURLAsset)?.url.isFileURL == true)
        let requests = await transport.cachedSelectionRequests
        let position = item.currentTime().seconds
        await transport.setNetworkUnavailable(true)
        model.songIdentification.start()
        for _ in 0..<100 where !identifier.waiting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(identifier.waiting)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(player.player.currentItem === item); XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(item.currentTime().seconds, position)
        identifier.finish(.noMatch)
        for _ in 0..<100 where store.phase == .listening { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(player.player.currentItem === item); XCTAssertTrue(player.isPlaying)
        let after = await transport.cachedSelectionRequests
        XCTAssertEqual(after, requests, "Identification must not issue a playback ownership command")
    }
}

@MainActor private final class IdentifierFixture: SongIdentifying {
    private var continuation: CheckedContinuation<SongIdentificationResult, Never>?
    private var retryContinuation: CheckedContinuation<SongIdentificationResult, Never>?
    var captures = 0, cancellations = 0, libraryWrites = 0
    var retries: [Data] = []
    var retryResult: SongIdentificationResult = .failed(signature: nil)
    var failLibrary = false
    var holdRetries = false
    var waiting: Bool { continuation != nil }
    var retryWaiting: Bool { retryContinuation != nil }
    func identify() async -> SongIdentificationResult {
        captures += 1
        return await withCheckedContinuation { continuation = $0 }
    }
    func finish(_ result: SongIdentificationResult) { continuation?.resume(returning: result); continuation = nil }
    func retry(signature: Data) async -> SongIdentificationResult {
        retries.append(signature)
        if holdRetries { return await withCheckedContinuation { retryContinuation = $0 } }
        return retryResult
    }
    func finishRetry(_ result: SongIdentificationResult) { retryContinuation?.resume(returning: result); retryContinuation = nil }
    func cancel() { cancellations += 1 } // Deliberately uncooperative to prove late-result fences.
    func addToShazam(_ song: TaggedSong) async throws {
        libraryWrites += 1
        if failLibrary { throw URLError(.notConnectedToInternet) }
    }
}

@MainActor private final class IdentificationDeadline {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func finish() { continuation?.resume(); continuation = nil }
}
