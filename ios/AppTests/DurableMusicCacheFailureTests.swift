import XCTest
import ArrifyCore
@testable import Arrify

@MainActor final class DurableMusicCacheFailureTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func media(_ id: Int) throws -> MediaItem {
        let raw: [String: Any] = ["track_id": id, "source_revision": "fixture-v1", "profile": "original",
            "state": "ready", "size_bytes": 4, "mime_type": "audio/wav", "duration_seconds": 30]
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: raw))
    }
    private func state(corrupt key: String? = nil) throws -> PlaybackState {
        var raw: [String: Any] = ["partial": false, "current_track_id": 1, "position_seconds": 3,
            "server_time": 10, "queue_revision": 1, "owner_epoch": 1, "owner_device_id": "fixture-owner",
            "intent": 1, "playing": false, "observed": "paused", "seek_target_seconds": 3,
            "seek_intent": 1, "play_id": 1, "upcoming_track_ids": [2], "repeat_mode": "off"]
        if let key { raw[key] = Int.max }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: JSONSerialization.data(withJSONObject: raw))
    }
    private func seed(_ store: MusicCachePersistence, scope: String, id: Int = 1) async throws -> MusicCacheSnapshot.File {
        _ = await store.restore(scope: scope)
        let file = MusicCacheSnapshot.File(name: UUID().uuidString + ".wav", media: try media(id), bytes: 4)
        try Data([1, 2, 3, 4]).write(to: store.directory(scope: scope).appendingPathComponent(file.name))
        store.save(.init(files: [file], playback: nil), scope: scope)
        await store.waitForIdle()
        return file
    }

    func testMaximumIntegerCountersInTopAndNestedStatesDiscardOnlyPlayback() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MusicCachePersistence(root: root), scope = "counter-account"
        let file = try await seed(store, scope: scope)
        let good = try state()
        var command = PlaybackCommand(action: "next", deviceId: "fixture-owner")
        command.cachedTransitionId = "fixture-transition"
        let baseline = MusicCacheSnapshot.Playback(state: good, position: 3, duration: 30,
            transitions: [command], expected: ["fixture-transition": good],
            before: ["fixture-transition": good], submitted: [], reconcileRequired: true)
        store.save(.init(files: [file], playback: baseline), scope: scope)
        await store.waitForIdle()
        let validRestore = await store.restore(scope: scope)
        XCTAssertNotNil(validRestore?.playback, "Prove the fixture restores before corrupting one counter")
        for key in ["queue_revision", "owner_epoch", "intent", "seek_intent", "play_id"] {
            for location in ["top", "expected", "before"] {
                let corrupt = try state(corrupt: key)
                let playback = MusicCacheSnapshot.Playback(state: location == "top" ? corrupt : good,
                    position: 3, duration: 30, transitions: [command],
                    expected: ["fixture-transition": location == "expected" ? corrupt : good],
                    before: ["fixture-transition": location == "before" ? corrupt : good],
                    submitted: [], reconcileRequired: true)
                store.save(.init(files: [file], playback: playback), scope: scope)
                await store.waitForIdle()
                let restored = await store.restore(scope: scope)
                XCTAssertNotNil(restored, "A corrupt checkpoint must not destroy valid cached media")
                XCTAssertNil(restored?.playback, "Unsafe counter \(location).\(key) must never reach local arithmetic")
                XCTAssertEqual(restored?.files.map(\.name), [file.name])
                XCTAssertEqual(try Data(contentsOf: store.directory(scope: scope).appendingPathComponent(file.name)), Data([1, 2, 3, 4]))
            }
        }
    }

    func testSymlinkedAccountDirectoryCannotAdoptOrPruneOtherAccount() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MusicCachePersistence(root: root)
        let file = try await seed(store, scope: "account-b", id: 2)
        let other = store.directory(scope: "account-b")
        let indexBefore = try Data(contentsOf: other.appendingPathComponent("index.json"))
        let orphan = other.appendingPathComponent(UUID().uuidString + ".wav")
        try Data([9]).write(to: orphan)
        try FileManager.default.createSymbolicLink(at: store.directory(scope: "account-a"), withDestinationURL: other)
        let restored = await store.restore(scope: "account-a")
        XCTAssertNil(restored)
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("index.json")), indexBefore)
        XCTAssertEqual(try Data(contentsOf: orphan), Data([9]), "Rejected account must not prune another account's orphan")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent(file.name).path))
    }

    func testSymlinkedIndexCannotAdoptOtherAccountOrDeleteEitherAccountsFiles() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MusicCachePersistence(root: root)
        let file = try await seed(store, scope: "account-b", id: 2)
        _ = await store.restore(scope: "account-a")
        let other = store.directory(scope: "account-b"), own = store.directory(scope: "account-a")
        let index = other.appendingPathComponent("index.json")
        let original = try Data(contentsOf: index)
        let ownOrphan = own.appendingPathComponent(UUID().uuidString + ".wav")
        try Data([8]).write(to: ownOrphan)
        try FileManager.default.createSymbolicLink(at: own.appendingPathComponent("index.json"), withDestinationURL: index)
        let restored = await store.restore(scope: "account-a")
        XCTAssertNil(restored)
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(try Data(contentsOf: ownOrphan), Data([8]), "Suspicious index must fail closed without cleanup")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent(file.name).path))
    }

    func testMissingMalformedAndOversizedIndexesPruneOnlyKnownRegularOrphanBlobs() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MusicCachePersistence(root: root)
        for kind in ["missing", "malformed", "oversized"] {
            _ = await store.restore(scope: kind)
            let directory = store.directory(scope: kind)
            let orphan = directory.appendingPathComponent(UUID().uuidString + ".wav")
            let sentinel = directory.appendingPathComponent("keep.wav")
            let otherExtension = directory.appendingPathComponent(UUID().uuidString + ".txt")
            let nested = directory.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let nestedFile = nested.appendingPathComponent(UUID().uuidString + ".wav")
            for url in [orphan, sentinel, otherExtension, nestedFile] { try Data([7]).write(to: url) }
            let external = root.appendingPathComponent(UUID().uuidString + ".wav")
            try Data([6]).write(to: external)
            let linkedBlob = directory.appendingPathComponent(UUID().uuidString + ".wav")
            try FileManager.default.createSymbolicLink(at: linkedBlob, withDestinationURL: external)
            let index = directory.appendingPathComponent("index.json")
            if kind == "malformed" { try Data("{invalid-json".utf8).write(to: index) }
            if kind == "oversized" { try Data(repeating: 0, count: MusicCachePersistence.maximumBytes + 1).write(to: index) }
            let restored = await store.restore(scope: kind)
            XCTAssertNil(restored)
            XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "Unindexed completed blob must not leak indefinitely: \(kind)")
            for url in [sentinel, otherExtension, nestedFile] { XCTAssertEqual(try Data(contentsOf: url), Data([7])) }
            XCTAssertEqual(try Data(contentsOf: external), Data([6]))
            XCTAssertTrue(try linkedBlob.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        }
    }

    func testAccountReplacementDuringRestoreCannotAdoptOldAccountOrEraseItsFiles() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = MusicCachePersistence(root: root)
        let first = try await seed(store, scope: "account-a", id: 1)
        let second = try await seed(store, scope: "account-b", id: 2)
        let checkpoint = MusicCacheSnapshot.Playback(state: try state(), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        store.save(.init(files: [first], playback: checkpoint), scope: "account-a")
        await store.waitForIdle()
        let cache = AudioCache(persistence: store)
        var currentAccount = "account-a", checks = 0
        var replacement: Task<MusicCacheSnapshot.Playback?, Never>?
        let obsolete = await cache.restorePersistence(scope: "account-a", isCurrent: {
            checks += 1
            if checks == 1 {
                // Invalidate authority and enqueue replacement before the disk
                // await. No sleeps or assumption about disk completion order.
                currentAccount = "account-b"
                replacement = Task { await cache.restorePersistence(scope: "account-b", isCurrent: { currentAccount == "account-b" }) }
                return true
            }
            return currentAccount == "account-a"
        })
        XCTAssertNil(obsolete, "Revoked restore must not return the old account's valid playback checkpoint")
        XCTAssertNil(cache.completedMedia(1), "Old account must not become visible while the replacement is loading")
        let replacementTask = try XCTUnwrap(replacement)
        _ = await replacementTask.value
        XCTAssertNil(cache.completedMedia(1))
        XCTAssertEqual(cache.completedMedia(2)?.trackId, 2)
        XCTAssertEqual(cache.downloadedBytes, 4)
        XCTAssertNotNil(cache.file(for: try media(2)))
        for (scope, file) in [("account-a", first), ("account-b", second)] {
            XCTAssertEqual(try Data(contentsOf: store.directory(scope: scope).appendingPathComponent(file.name)), Data([1, 2, 3, 4]))
        }
    }
}
