import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

@MainActor final class MusicCachePersistenceTests: XCTestCase {
    func testYearRefreshForExistingBytesPersistsWithoutDownloadingOrChangingIdentity() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let writes = DiskWriteTestCounter(), scope = "server/account-a"
        let disk = MusicCachePersistence(root: directory, beforeCommit: { writes.record() })
        let original = try media(), record = try await install(disk, scope: scope, media: original)
        disk.save(.init(files: [record], playback: nil), scope: scope); await disk.waitForIdle()
        let cache = AudioCache(persistence: disk)
        _ = await cache.restorePersistence(scope: scope)
        let url = try XCTUnwrap(cache.file(for: original))
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        func remember(_ item: MediaItem) throws {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
            let raw: [String: Any] = ["ownerEpoch": 1, "queueRevision": 1,
                                     "retryAfterSeconds": 1, "items": [object]]
            let manifest = try JSONDecoder().decode(Manifest.self, from: JSONSerialization.data(withJSONObject: raw))
            cache.rememberCoverage(manifest, state: try state(owner: "owner"))
        }
        var refreshed = try media(title: "A changed server title")
        refreshed.track?.releaseYear = 1985
        try remember(refreshed); await disk.waitForIdle()
        XCTAssertEqual(cache.completedMedia(1)?.track?.playbackTitle, "Local song (1985)")
        XCTAssertEqual(cache.completedMedia(1)?.track?.title, original.track?.title)
        XCTAssertEqual(cache.completedMedia(1)?.sourceRevision, original.sourceRevision)
        XCTAssertEqual(cache.file(for: original), url)
        XCTAssertEqual(cache.downloadedBytes, 4)
        let savedWrites = writes.count
        for _ in 0..<20 { try remember(refreshed) }
        await disk.waitForIdle()
        XCTAssertEqual(writes.count, savedWrites, "Unchanged year metadata must not rewrite the completed-file index")
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: scope)
        XCTAssertEqual(restarted.completedMedia(1)?.track?.playbackTitle, "Local song (1985)")
        XCTAssertEqual(restarted.file(for: original), url)
        var wrongRevision = try media(revision: "replacement")
        wrongRevision.track?.releaseYear = 2005
        try remember(wrongRevision)
        var wrongSize = try media(bytes: 5)
        wrongSize.track?.releaseYear = 2005
        try remember(wrongSize)
        var wrongTrack = original
        wrongTrack.track = try media(id: 2).track
        wrongTrack.track?.releaseYear = 2005
        try remember(wrongTrack)
        XCTAssertEqual(cache.completedMedia(1)?.track?.releaseYear, 1985, "Other recordings cannot relabel cached bytes")
        var omittedTrack = original
        omittedTrack.track = nil
        try remember(omittedTrack)
        XCTAssertEqual(cache.completedMedia(1)?.track?.releaseYear, 1985, "An old payload without track metadata must remain usable")
        refreshed.track?.releaseYear = 1984
        try remember(refreshed)
        XCTAssertEqual(cache.completedMedia(1)?.track?.playbackTitle, "Local song (1984)")
        refreshed.track?.releaseYear = nil
        try remember(refreshed); await disk.waitForIdle()
        let cleared = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await cleared.restorePersistence(scope: scope)
        XCTAssertEqual(cleared.completedMedia(1)?.track?.playbackTitle, "Local song")
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3, 4]))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, modified)
        let raw = try String(contentsOf: disk.directory(scope: scope).appendingPathComponent("index.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("SECRET"))
    }

    func testExactLegacyCacheMigratesToStableVersionWithoutDownloadingAndSurvivesRelaunch() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "server/account-a"
        let original = try media(), record = try await install(disk, scope: scope, media: original)
        disk.save(.init(files: [record], playback: nil), scope: scope); await disk.waitForIdle()
        let cache = AudioCache(persistence: disk)
        _ = await cache.restorePersistence(scope: scope)
        let url = try XCTUnwrap(cache.file(for: original))
        var stable = try media(revision: "stable-v1"); stable.legacySourceRevision = original.sourceRevision
        XCTAssertEqual(cache.file(for: stable), url)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data("""
            {"ownerEpoch":1,"queueRevision":1,"retryAfterSeconds":1,"items":[
                {"trackId":1,"sourceRevision":"stable-v1","legacySourceRevision":"v1","profile":"original","state":"ready","sizeBytes":4}
            ]}
            """.utf8))
        cache.rememberCoverage(manifest, state: try state(owner: "owner"))
        await disk.waitForIdle()
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: scope)
        stable.legacySourceRevision = "inode-changed-again"
        XCTAssertEqual(restarted.file(for: stable), url, "Migration must persist the stable version, not just permit one lookup")
        XCTAssertEqual(restarted.completedMedia(1)?.sourceRevision, "stable-v1")
        XCTAssertEqual(restarted.file(for: original), url, "An older offline checkpoint must still open the migrated local bytes")
        XCTAssertEqual(try Data(contentsOf: url), Data([1,2,3,4]))
    }

    func testLegacyMigrationRequiresExactVersionSizeAndQuality() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "server/account-a"
        let original = try media(), record = try await install(disk, scope: scope, media: original)
        disk.save(.init(files: [record], playback: nil), scope: scope); await disk.waitForIdle()
        let cache = AudioCache(persistence: disk); _ = await cache.restorePersistence(scope: scope)
        var wrongVersion = try media(revision: "stable-v1"); wrongVersion.legacySourceRevision = "other"
        XCTAssertNil(cache.file(for: wrongVersion))
        var wrongSize = try media(bytes: 5, revision: "stable-v1"); wrongSize.legacySourceRevision = "v1"
        XCTAssertNil(cache.file(for: wrongSize))
        let wrongQuality = try JSONDecoder().decode(MediaItem.self, from: Data("""
            {"trackId":1,"sourceRevision":"stable-v1","legacySourceRevision":"v1","profile":"aac","state":"ready","sizeBytes":4}
            """.utf8))
        XCTAssertNil(cache.file(for: wrongQuality))
        XCTAssertNotNil(cache.file(for: original), "A mismatch must preserve the existing readable file")
    }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func media(id: Int = 1, bytes: Int = 4, revision: String = "v1", title: String = "Local song") throws -> MediaItem {
        let raw: [String: Any] = ["track_id": id, "source_revision": revision, "profile": "original",
            "state": "ready", "size_bytes": bytes, "mime_type": "audio/wav", "duration_seconds": 30,
            "url": "/api/v1/stream/1?native_grant=SECRET", "url_expires": 999999999,
            "track": ["id": id, "title": title, "artist": "Artist", "album": "Album",
                      "artwork": "/cover?grant=SECRET"]]
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: raw))
    }
    private func state(owner: String) throws -> PlaybackState {
        let raw: [String: Any] = ["partial": false, "current_track_id": 1, "position_seconds": 3,
            "server_time": 10, "queue_revision": 1, "owner_epoch": 1, "owner_device_id": owner,
            "intent": 1, "playing": true, "observed": "playing", "seek_target_seconds": 3,
            "seek_intent": 1, "play_id": 1, "upcoming_track_ids": [2, 3], "repeat_mode": "off"]
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: JSONSerialization.data(withJSONObject: raw))
    }
    private func install(_ store: MusicCachePersistence, scope: String, media: MediaItem,
                         payload: Data = Data([1, 2, 3, 4])) async throws -> MusicCacheSnapshot.File {
        if !FileManager.default.fileExists(atPath: store.directory(scope: scope).path) {
            _ = await store.restore(scope: scope)
        }
        let name = UUID().uuidString + ".wav"
        try payload.write(to: store.directory(scope: scope).appendingPathComponent(name))
        return .init(name: name, media: media.localCacheMetadata(), bytes: payload.count)
    }
    func testIdenticalIndexesDoNotRewriteButChangedCheckpointStillCommits() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let writes = DiskWriteTestCounter(), scope = "fixture"
        let disk = MusicCachePersistence(root: directory, beforeCommit: { writes.record() })
        let file = try await install(disk, scope: scope, media: media())
        for _ in 0..<20 {
            disk.save(.init(files: [file], playback: nil), scope: scope); await disk.waitForIdle()
        }
        XCTAssertEqual(writes.count, 1, "Identical completed-file indexes should not replace the same JSON")
        let playback = MusicCacheSnapshot.Playback(state: try state(owner: "owner"), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        disk.save(.init(files: [file], playback: playback), scope: scope); await disk.waitForIdle()
        XCTAssertEqual(writes.count, 2)
        let restored = await MusicCachePersistence(root: directory).restore(scope: scope)
        XCTAssertEqual(restored?.playback?.position, 3); XCTAssertEqual(restored?.files.count, 1)
    }
    func testIdenticalCheckpointAfterInvalidationMustCommitUnderNewFence() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let writes = DiskWriteTestCounter(), scope = "fixture"
        let disk = MusicCachePersistence(root: directory, beforeCommit: { writes.record() })
        let file = try await install(disk, scope: scope, media: media())
        let playback = MusicCacheSnapshot.Playback(state: try state(owner: "owner"), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        let snapshot = MusicCacheSnapshot(files: [file], playback: playback)
        disk.save(snapshot, scope: scope); await disk.waitForIdle()
        XCTAssertTrue(disk.invalidatePlayback(scope: scope))
        let marker = disk.directory(scope: scope).appendingPathComponent("resume-invalid")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        disk.save(snapshot, scope: scope); await disk.waitForIdle()
        XCTAssertEqual(writes.count, 2, "Matching bytes cannot skip a new handoff/account barrier")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testFailedIdenticalIndexCommitCanRetryAndEncodingSortsSubmittedIDs() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let scope = "fixture", writes = DiskWriteTestCounter()
        let disk = MusicCachePersistence(root: directory, beforeCommit: { writes.record() })
        let file = try await install(disk, scope: scope, media: media())
        let index = disk.directory(scope: scope).appendingPathComponent("index.json")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        let snapshot = MusicCacheSnapshot(files: [file], playback: nil)
        disk.save(snapshot, scope: scope); await disk.waitForIdle()
        try FileManager.default.removeItem(at: index)
        disk.save(snapshot, scope: scope); await disk.waitForIdle()
        XCTAssertEqual(writes.count, 2)
        let restored = await MusicCachePersistence(root: directory).restore(scope: scope)
        XCTAssertEqual(restored?.files.count, 1)
        let submitted: Set<String> = ["third", "first", "second"]
        let playback = MusicCacheSnapshot.Playback(state: try state(owner: "owner"), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: submitted, reconcileRequired: false)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(playback)) as? [String: Any])
        XCTAssertEqual(object["submitted"] as? [String], submitted.sorted())
    }
    func testCompletedFilesSurviveNewCacheInstanceWithoutNetworkAndExcludeCapabilities() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory)
        let original = try media(), record = try await install(disk, scope: "server/account-a", media: original)
        disk.save(.init(files: [record], playback: nil), scope: "server/account-a")
        await disk.waitForIdle()
        let raw = try String(contentsOf: disk.directory(scope: "server/account-a").appendingPathComponent("index.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("SECRET")); XCTAssertFalse(raw.contains("native_grant"))
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: "server/account-a")
        XCTAssertEqual(restarted.downloadedBytes, 4)
        let url = try XCTUnwrap(restarted.file(for: original))
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3, 4]))
        XCTAssertNil(restarted.completedMedia(1)?.url)
        XCTAssertNil(restarted.completedMedia(1)?.track?.artwork)
        XCTAssertNil(restarted.file(for: try media(revision: "replacement")))
    }
    func testUnavailableManifestCannotDeleteOrRelabelCompletedRepresentationAcrossRelaunch() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "server/account-a"
        let original = try media(), record = try await install(disk, scope: scope, media: original)
        disk.save(.init(files: [record], playback: nil), scope: scope); await disk.waitForIdle()
        let cache = AudioCache(persistence: disk)
        defer { cache.reset() }
        _ = await cache.restorePersistence(scope: scope)
        let url = try XCTUnwrap(cache.file(for: original))
        let client = APIClient(transport: UITestTransport(), store: UITestStore())
        try await client.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let unavailable = try JSONDecoder().decode(Manifest.self, from: Data("""
            {"ownerEpoch":1,"queueRevision":1,"retryAfterSeconds":1,"items":[
                {"trackId":1,"state":"unavailable","profile":"original"}
            ]}
            """.utf8))
        await cache.fill(unavailable, api: client)
        XCTAssertNil(cache.file(for: try media(revision: "replacement")), "Different source revisions remain cache misses")
        XCTAssertEqual(cache.file(for: original), url, "A lookup miss must not destroy the readable completed representation")
        XCTAssertEqual(cache.completedMedia(1)?.sourceRevision, original.sourceRevision)
        cache.rememberPlayback(nil); await disk.waitForIdle()
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: scope)
        XCTAssertEqual(restarted.file(for: original), url, "Disk metadata must describe the bytes actually downloaded")
        XCTAssertNil(restarted.file(for: try media(revision: "replacement")))
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3, 4]))
    }

    func testAccountAndServerScopesCannotAdoptEachOthersFiles() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory)
        let record = try await install(disk, scope: "server-a/account-a", media: media())
        disk.save(.init(files: [record], playback: nil), scope: "server-a/account-a")
        await disk.waitForIdle()
        let otherAccount = await disk.restore(scope: "server-a/account-b")
        let otherServer = await disk.restore(scope: "server-b/account-a")
        XCTAssertNil(otherAccount); XCTAssertNil(otherServer)
        let original = await disk.restore(scope: "server-a/account-a")
        XCTAssertEqual(original?.files.count, 1)
    }
    func testRestoreDropsTruncatedMissingAndUnversionedFilesIndividually() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "fixture"
        let good = try await install(disk, scope: scope, media: media())
        let truncated = try await install(disk, scope: scope, media: media(id: 2))
        try Data([1]).write(to: disk.directory(scope: scope).appendingPathComponent(truncated.name))
        let missing = MusicCacheSnapshot.File(name: UUID().uuidString + ".wav", media: try media(id: 3).localCacheMetadata(), bytes: 4)
        let unversioned = try await install(disk, scope: scope, media: media(id: 4, revision: ""))
        disk.save(.init(files: [good, truncated, missing, unversioned], playback: nil), scope: scope)
        await disk.waitForIdle()
        let restored = await disk.restore(scope: scope)
        XCTAssertEqual(restored?.files.map(\.media.trackId), [1])
    }
    func testSignOutClearsPendingSavesBeforeSameAccountCanBeReused() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "fixture"
        let record = try await install(disk, scope: scope, media: media())
        for _ in 0..<30 { disk.save(.init(files: [record], playback: nil), scope: scope) }
        disk.clear(scope: scope)
        let afterSignOut = await disk.restore(scope: scope)
        XCTAssertNil(afterSignOut)
        let replacement = try await install(disk, scope: scope, media: media(id: 2))
        disk.save(.init(files: [replacement], playback: nil), scope: scope)
        await disk.waitForIdle()
        let signedBackIn = await disk.restore(scope: scope)
        XCTAssertEqual(signedBackIn?.files.map(\.media.trackId), [2])
    }
    func testKnownAccessDenialSurvivesRestartButTimeoutDoesNotRevokeFiles() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "fixture"
        let record = try await install(disk, scope: scope, media: media())
        let checkpoint = MusicCacheSnapshot.Playback(state: try state(owner: "owner"), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        disk.save(.init(files: [record], playback: checkpoint), scope: scope)
        await disk.waitForIdle()
        disk.revoke(scope: scope)
        // Even an older queued snapshot cannot undo the separate denial fence.
        disk.save(.init(files: [record], playback: checkpoint), scope: scope)
        await disk.waitForIdle()
        let denied = await MusicCachePersistence(root: directory).restore(scope: scope)
        XCTAssertTrue(denied?.denied == true); XCTAssertNil(denied?.playback)
        XCTAssertEqual(denied?.files.count, 1)
        disk.confirm(scope: scope); await disk.waitForIdle()
        let confirmed = await disk.restore(scope: scope)
        XCTAssertNotNil(confirmed?.playback)
    }
    func testMalformedAndOversizedIndexesDoNotRestorePlaybackOrFollowTraversal() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "fixture"
        _ = await disk.restore(scope: scope)
        let index = disk.directory(scope: scope).appendingPathComponent("index.json")
        try Data("{broken".utf8).write(to: index)
        let malformed = await disk.restore(scope: scope); XCTAssertNil(malformed)
        try Data(repeating: 0, count: MusicCachePersistence.maximumBytes + 1).write(to: index)
        let oversized = await disk.restore(scope: scope); XCTAssertNil(oversized)
        let traversal = MusicCacheSnapshot.File(name: "../" + UUID().uuidString + ".wav", media: try media().localCacheMetadata(), bytes: 4)
        XCTAssertFalse(MusicCachePersistence.valid(traversal))
    }
    func testColdOfflineResumeUsesRealLocalAudioWithoutWaitingForServer() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let payloadURL = try UITestAudiobookAudio.make(seconds: 30)
        defer { try? FileManager.default.removeItem(at: payloadURL) }
        let payload = try Data(contentsOf: payloadURL), transport = ColdCacheTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let disk = MusicCachePersistence(root: directory)
        let cache = AudioCache(persistence: disk)
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), cache: cache, monitorNetwork: false)
        defer { player.stop() }
        let record = try await install(disk, scope: "fixture", media: media(bytes: payload.count), payload: payload)
        let checkpoint = MusicCacheSnapshot.Playback(state: try state(owner: player.deviceId).withLocalPlayback(playing: false),
            position: 3, duration: 30, transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        disk.save(.init(files: [record], playback: checkpoint), scope: "fixture")
        await disk.waitForIdle()
        await transport.goOffline()
        await player.restoreMusicCache(scope: "fixture")
        XCTAssertEqual(player.state?.currentTrackId, 1)
        XCTAssertFalse(player.isPlaying, "Cold restoration must never autoplay")
        let before = await transport.stateAttempts
        await player.send("resume")
        for _ in 0..<300 {
            if player.playbackProgressConfirmed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.playbackProgressConfirmed, "Real AVPlayer must consume restored disk bytes offline")
        let after = await transport.stateAttempts
        XCTAssertEqual(after, before, "Explicit cached Resume must not wait for preliminary server state")
        XCTAssertNil(player.message)
    }
    func testProductionFillCommitsCompletedFilesForNextInstance() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory)
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let cache = AudioCache(download: { url in
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data([1, 2, 3, 4]).write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, freeSpace: { 2 << 30 }, persistence: disk)
        _ = await cache.restorePersistence(scope: "fixture")
        let item = try media()
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
        let manifest = try JSONDecoder().decode(Manifest.self, from: JSONSerialization.data(withJSONObject:
            ["ownerEpoch": 1, "queueRevision": 1, "retryAfterSeconds": 1, "items": [raw]]))
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.downloadedBytes, 4)
        await disk.waitForIdle()
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        _ = await restarted.restorePersistence(scope: "fixture")
        XCTAssertEqual(restarted.downloadedBytes, 4)
        XCTAssertNotNil(restarted.file(for: item))
    }
    func testKnownOwnershipHandoffCannotReviveOldLocalResumeAfterRestart() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), transport = MusicCacheOwnershipTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(),
            cache: AudioCache(persistence: disk), monitorNetwork: false)
        defer { player.stop() }
        await transport.setInitialOwner(player.deviceId)
        let original = try await api.state()
        XCTAssertEqual(original.ownerDeviceId, player.deviceId)
        let file = try await install(disk, scope: "fixture", media: media())
        let checkpoint = MusicCacheSnapshot.Playback(state: original.withLocalPlayback(playing: false),
            position: 3, duration: 30, transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        disk.save(.init(files: [file], playback: checkpoint), scope: "fixture")
        await disk.waitForIdle(); await player.restoreMusicCache(scope: "fixture")
        XCTAssertEqual(player.state?.ownerDeviceId, player.deviceId, "Prove the local checkpoint was admitted before handoff")
        await transport.transferOwnership(to: "another-device")
        await player.reconcile(report: false)
        XCTAssertEqual(player.state?.ownerDeviceId, "another-device", "The handoff must be observed before testing its durable fence")
        XCTAssertGreaterThan(player.state?.ownerEpoch ?? 0, original.ownerEpoch)
        XCTAssertGreaterThan(player.state?.queueRevision ?? 0, original.queueRevision)
        XCTAssertGreaterThan(player.state?.serverTime ?? 0, original.serverTime)
        await disk.waitForIdle()
        let restarted = AudioCache(persistence: MusicCachePersistence(root: directory))
        let restored = await restarted.restorePersistence(scope: "fixture")
        XCTAssertNil(restored, "Already observed ownership loss must survive relaunch")
        XCTAssertEqual(restarted.downloadedBytes, 4, "Ownership loss retains useful completed music")
    }
    func testHandoffDuringHeldCommitPreservesFilesWithoutRestoringOldPlayback() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let entered = expectation(description: "Index commit is held on the disk worker")
        let gate = MusicCacheCommitGate(entered: entered)
        defer { gate.release() }
        let disk = MusicCachePersistence(root: directory, beforeCommit: { gate.hold() }), scope = "fixture"
        let file = try await install(disk, scope: scope, media: media())
        let checkpoint = MusicCacheSnapshot.Playback(state: try state(owner: "owner"), position: 3, duration: 30,
            transitions: [], expected: [:], before: [:], submitted: [], reconcileRequired: false)
        disk.save(.init(files: [file], playback: checkpoint), scope: scope)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(disk.invalidatePlayback(scope: scope), "Tiny handoff fence must not wait behind bulk storage")
        gate.release(); await disk.waitForIdle()
        let restored = await MusicCachePersistence(root: directory).restore(scope: scope)
        XCTAssertEqual(restored?.files.count, 1)
        XCTAssertNil(restored?.playback)
        XCTAssertFalse(gate.ranOnMainThread)
    }
    func testProtectedOrTransientIndexReadDoesNotClaimEmptyScopeOrDeleteRecoverableFiles() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let disk = MusicCachePersistence(root: directory), scope = "fixture"
        let file = try await install(disk, scope: scope, media: media())
        disk.save(.init(files: [file], playback: nil), scope: scope); await disk.waitForIdle()
        let inaccessible = MusicCachePersistence(root: directory, readIndex: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        let cache = AudioCache(persistence: inaccessible)
        _ = await cache.restorePersistence(scope: scope)
        XCTAssertFalse(inaccessible.canAdopt(scope: scope))
        XCTAssertEqual(cache.downloadedBytes, 0)
        let recovered = await disk.restore(scope: scope)
        XCTAssertEqual(recovered?.files.count, 1)
    }
    func testOldCacheFailureCannotInvalidateReplacementLogin() async throws {
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "first", password: "fixture", deviceName: "Test")
        let firstAuthority = await api.cachedPlaybackAuthority()
        let first = try XCTUnwrap(firstAuthority)
        try await api.login(endpoint: "https://fixture.invalid", username: "second", password: "fixture", deviceName: "Test")
        let second = await api.cachedPlaybackAuthority()
        XCTAssertNotEqual(first, second)
        await api.invalidateCachedPlaybackPersistence(authority: first)
        let remaining = await api.cachedPlaybackAuthority()
        XCTAssertEqual(remaining, second)
        _ = try await api.sessionScope()
    }
}

/// A real ownership transfer advances the server's epoch/revision/time fences.
/// Keep this local to the persistence test instead of changing shared transport
/// helpers whose setOwner intentionally models only an identity replacement.
private actor MusicCacheOwnershipTransport: HTTPTransport {
    private let base = CallResumeTransitionTransport()
    private var handoffs = 0
    func setInitialOwner(_ owner: String) async { await base.setOwner(owner) }
    func transferOwnership(to owner: String) async {
        await base.setOwner(owner)
        handoffs += 1
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let response = try await base.send(request)
        guard handoffs > 0, request.url?.path == "/api/v1/native/playback",
              request.httpMethod != "POST", response.status == 200 else { return response }
        var state = try JSONSerialization.jsonObject(with: response.data) as! [String: Any]
        for key in ["owner_epoch", "queue_revision", "intent", "server_time"] {
            state[key] = (state[key] as! Int) + handoffs
        }
        return HTTPResult(status: response.status, data: try JSONSerialization.data(withJSONObject: state))
    }
}

private final class MusicCacheCommitGate: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let entered: XCTestExpectation
    private var released = false
    private var onMain = false
    var ranOnMainThread: Bool { lock.lock(); defer { lock.unlock() }; return onMain }
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() {
        lock.lock(); onMain = onMain || Thread.isMainThread; let wait = !released; lock.unlock()
        entered.fulfill()
        if wait { _ = gate.wait(timeout: .now() + 10) }
    }
    func release() {
        lock.lock(); let signal = !released; released = true; lock.unlock()
        if signal { gate.signal() }
    }
}

private actor ColdCacheTransport: HTTPTransport {
    private let fixture = CallResumeTransitionTransport()
    private var offline = false
    private(set) var stateAttempts = 0
    func goOffline() { offline = true }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path == "/api/v1/native/playback", request.httpMethod == "GET" { stateAttempts += 1 }
        if offline { throw URLError(.notConnectedToInternet) }
        return try await fixture.send(request)
    }
}
