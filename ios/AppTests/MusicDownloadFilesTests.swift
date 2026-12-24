import XCTest
import ArrifyCore
@testable import Arrify

@MainActor final class MusicDownloadFilesTests: XCTestCase {
    private func song() throws -> DownloadedSong {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DownloadedSong.self, from: Data(#"{"track":{"id":17,"title":"Saved song","artist":"Artist","album":"Album"},"source_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size_bytes":3,"mime_type":"audio/mpeg"}"#.utf8))
    }
    private func collection(_ id: String, song: DownloadedSong) -> MusicDownloadCollection {
        MusicDownloadCollection(id: String(repeating: id, count: 64), source: LibrarySource(kind: "albums", id: id),
            item: LibraryEntry(id: id, kind: "albums", name: "Saved album", trackCount: 1), revision: "snapshot", songs: [song])
    }
    private func staging(_ root: URL, data: Data = Data("abc".utf8)) throws -> URL {
        let value = root.appending(path: "staging/" + UUID().uuidString + ".tmp")
        try data.write(to: value); return value
    }
    func testCompletedFileReopensOutsideTemporaryCacheWithBoundedReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()); _ = try await files.load()
        let song = try song(); let saved = collection("a", song: song)
        try await files.save(saved)
        let receipt = try await files.publish(staging(root), song: song)
        XCTAssertEqual(receipt.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertTrue(receipt.matches(song, at: files.file(song)))
        let reopened = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority())
        let loaded = try await reopened.load()
        XCTAssertEqual(loaded.collections.map(\.id), [saved.id]); XCTAssertEqual(loaded.receipts.count, 1)
        let receiptPath = root.appending(path: "receipts/" + song.key + ".json")
        let bytes = try Data(contentsOf: receiptPath)
        XCTAssertLessThan(bytes.count, 2048)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("grant"))
    }
    func testSharedFilesAndActivePlaybackLeasesSurviveCollectionRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = MusicDownloadAuthority(); let files = MusicDownloadFiles(root: root, authority: authority)
        _ = try await files.load(); let song = try song()
        try await files.save(collection("a", song: song)); try await files.save(collection("b", song: song))
        let first = try await files.publish(staging(root), song: song)
        let reused = try await files.publish(staging(root), song: song)
        XCTAssertEqual(first.sha256, reused.sha256)
        try await files.removeCollection(String(repeating: "a", count: 64))
        try await files.prune(keeping: [song.key], protected: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.file(song).path))
        try await files.removeCollection(String(repeating: "b", count: 64))
        authority.protect([song.key]); try await files.prune(keeping: [], protected: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.file(song).path))
        authority.protect([]); try await files.prune(keeping: [], protected: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.file(song).path))
    }
    func testRevokedAuthorityCannotPublishOrSaveAnOldAccountsDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = MusicDownloadAuthority(); let files = MusicDownloadFiles(root: root, authority: authority)
        _ = try await files.load(); let song = try song(); let temp = try staging(root)
        authority.invalidate()
        do { _ = try await files.publish(temp, song: song); XCTFail("Published after account revocation") } catch is CancellationError {}
        do { try await files.save(collection("a", song: song)); XCTFail("Saved after account revocation") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.file(song).path))
    }
    func testPruningUsesLiveSelectionsWhenItsQueuedSnapshotIsOld() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = MusicDownloadAuthority(), song = try song()
        let files = MusicDownloadFiles(root: root, authority: authority); _ = try await files.load()
        _ = try await files.publish(staging(root), song: song)
        authority.retain([song.key])
        try await files.prune(keeping: [], protected: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.file(song).path), "A new selection supersedes an old prune snapshot")
        authority.retain([]); authority.protect([song.key])
        try await files.prune(keeping: [song.key], protected: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.file(song).path))
        authority.protect([])
        try await files.prune(keeping: [song.key], protected: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.file(song).path), "An old retained snapshot cannot leave removed files behind")
    }
    func testPartialOrChangedFilesCannotBeMarkedReadyOrReplaceAnActiveFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = MusicDownloadAuthority(); let files = MusicDownloadFiles(root: root, authority: authority)
        _ = try await files.load(); let song = try song()
        do { _ = try await files.publish(staging(root, data: Data("ab".utf8)), song: song); XCTFail("Accepted partial bytes") } catch {}
        let receipt = try await files.publish(staging(root), song: song)
        try Data("truncated".utf8).write(to: files.file(song))
        XCTAssertFalse(receipt.matches(song, at: files.file(song)))
        authority.protect([song.key])
        do { _ = try await files.publish(staging(root), song: song); XCTFail("Replaced an active file") }
        catch MusicDownloadStorageError.fileInUse {}
        XCTAssertEqual(try Data(contentsOf: files.file(song)), Data("truncated".utf8))
    }
    func testDownloadedQueueCheckpointKeepsSmallCursorAndRestoresPaused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()); _ = try await files.load()
        let song = try song(), collection = collection("a", song: song)
        var queue = try DownloadedMusicQueue(collection: collection, readySongs: [song]); queue.setPlaying(true)
        try await files.rememberPlayback(try XCTUnwrap(DownloadedMusicCheckpoint(queue: queue, position: 42)), version: 1)
        let queuePath = root.appending(path: "playback-queue.json")
        let first = try queuePath.resourceValues(forKeys: [.contentModificationDateKey])
        for position in 43...45 {
            try await files.rememberPlayback(try XCTUnwrap(DownloadedMusicCheckpoint(queue: queue, position: Double(position))), version: 1)
        }
        XCTAssertEqual(try queuePath.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, first.contentModificationDate)
        XCTAssertLessThan(try Data(contentsOf: root.appending(path: "playback-cursor.json")).count, 2048)
        let restored = try await MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()).savedPlayback()
        XCTAssertEqual(restored?.position, 45); XCTAssertFalse(restored?.queue.playing ?? true)
        XCTAssertEqual(restored?.queue.id, queue.id)
        var track = song.track; track.releaseYear = 1985
        let fresh = DownloadedSong(track: track, sourceRevision: song.sourceRevision,
            sizeBytes: song.sizeBytes, mimeType: song.mimeType, durationSeconds: song.durationSeconds)
        let refreshed = try XCTUnwrap(queue.refreshingReleaseYears(from: [song.key: fresh]))
        try await files.rememberPlayback(try XCTUnwrap(DownloadedMusicCheckpoint(queue: refreshed, position: 45)), version: 1)
        let updated = try await MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()).savedPlayback()
        XCTAssertEqual(updated?.queue.current?.track.playbackTitle, "Saved song (1985)")
        XCTAssertEqual(updated?.queue.id, queue.id); XCTAssertEqual(updated?.queue.occurrence, queue.occurrence)
        XCTAssertEqual(updated?.position, 45)
        let metadataWrite = try queuePath.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try await files.rememberPlayback(try XCTUnwrap(DownloadedMusicCheckpoint(queue: refreshed, position: 46)), version: 1)
        XCTAssertEqual(try queuePath.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, metadataWrite)
        // A crash between the two atomic publications must not bind an old
        // cursor to an unrelated queue file.
        try Data("{}".utf8).write(to: queuePath)
        let corrupt = try await files.savedPlayback()
        XCTAssertNil(corrupt)
    }
    func testIndividualHTTPDownloadsCompleteSurviveRelaunchAndPreserveSharedPlayingFiles() async throws {
        let api = APIClient(transport: IndividualDownloadTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let page = try await api.musicDownloads(ids: [1, 2])
        XCTAssertEqual(page.items.map(\.trackId), [1, 2])
        let root = URL.applicationSupportDirectory.appending(path: "Music HTTP Downloads/" + UUID().uuidString)
        let config: @MainActor (String) -> URLSessionConfiguration = { _ in
            let value = URLSessionConfiguration.ephemeral; value.protocolClasses = [IndividualDownloadProtocol.self]; return value
        }
        let downloads = MusicDownloads(api: api, root: root, configuration: config)
        defer { downloads.clear(); try? FileManager.default.removeItem(at: root) }
        let tracks = try [1, 2].map { id in
            try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject:
                ["id":id,"title":"Song \(id)","artist":"Artist","album":"Album"]))
        }
        async let first: Void = downloads.download(tracks[0])
        async let second: Void = downloads.download(tracks[1])
        _ = await (first, second)
        for _ in 0..<1000 where !downloads.isDownloaded(1) || !downloads.isDownloaded(2) { try await Task.sleep(for: .milliseconds(10)) }
        if !downloads.isDownloaded(1) || !downloads.isDownloaded(2),
           let report = try? await PlaybackDiagnostics.writer.export(), let text = try? String(contentsOf: report, encoding: .utf8) {
            print(text.split(separator: "\n").filter { $0.contains("music-download-") }.suffix(20).joined(separator: "\n"))
        }
        XCTAssertTrue(downloads.isDownloaded(1), "The real URLSession delegate must publish and verify the first file; status=\(downloads.errors)")
        XCTAssertTrue(downloads.isDownloaded(2))
        XCTAssertEqual(downloads.collections.count, 1, "Individual songs share a collection instead of using an album slot each")
        XCTAssertEqual(Set(try XCTUnwrap(downloads.individualCollection).songs.map(\.id)), [1, 2])
        downloads.clear()
        await downloads.configure()
        XCTAssertTrue(downloads.isDownloaded(1)); XCTAssertTrue(downloads.isDownloaded(2))
        let album = LibrarySource(kind: "albums", id: "album-fixture")
        await downloads.download(album)
        let song = try XCTUnwrap(downloads.individualCollection?.songs.first { $0.id == 1 })
        let file = try XCTUnwrap(downloads.file(song))
        await downloads.removeSong(1)
        XCTAssertFalse(downloads.hasIndividualDownload(1)); XCTAssertTrue(downloads.hasIndividualDownload(2))
        XCTAssertTrue(downloads.isDownloaded(1), "A downloaded album retains its shared file")
        downloads.protect([song])
        await downloads.remove(MusicDownloads.key(album))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Removing a download must preserve active playback")
        downloads.protect([])
        for _ in 0..<100 where FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(downloads.isDownloaded(2), "Removing one song cannot remove another song's file")
    }
    func testPausedIndividualSelectionStaysPausedWhenAnotherSelectionFinishesPreparing() async throws {
        let transport = IndividualDownloadTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let root = URL.applicationSupportDirectory.appending(path: "Music Pause Test/" + UUID().uuidString)
        let downloads = MusicDownloads(api: api, root: root, configuration: { _ in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [StreamingMusicDownloadProtocol.self]; return config
        })
        StreamingMusicDownloadProtocol.probe.reset()
        defer { downloads.clear(); Task { await transport.releaseSelection() }; try? FileManager.default.removeItem(at: root) }
        let tracks = try [1, 2].map { id in
            try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject:
                ["id":id,"title":"Song \(id)","artist":"Artist","album":"Album"]))
        }
        await downloads.download(tracks[0])
        for _ in 0..<1000 where downloads.progress.values.allSatisfy({ $0.0 == 0 }) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(downloads.progress.isEmpty)
        await transport.holdSelection()
        let selection = Task { await downloads.download(tracks[1]) }
        for _ in 0..<500 { if await transport.selectionWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.selectionWaiting; XCTAssertTrue(waiting)
        let id = MusicDownloads.key(MusicDownloads.individualSource)
        let pause = Task { await downloads.pause(id, paused: true) }
        for _ in 0..<100 where downloads.collections[id]?.userPaused != true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(downloads.collections[id]?.userPaused, true, "Pause updates intent before pending preparation finishes")
        await pause.value
        let accountRoot = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        let pausedSnapshot = try await MusicDownloadFiles(root: accountRoot, authority: MusicDownloadAuthority()).load(prepare: false)
        XCTAssertEqual(pausedSnapshot.collections.first?.userPaused, true, "Pause must be durable while metadata is still held")
        await transport.releaseSelection(); await selection.value
        XCTAssertEqual(downloads.collections[id]?.userPaused, true, "Adding a selection must not silently resume paused downloads")
        XCTAssertEqual(Set(downloads.collections[id]?.songs.map(\.id) ?? []), [1, 2])
        try await Task.sleep(for: .milliseconds(300))
        let stopped = StreamingMusicDownloadProtocol.probe.bytes
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(StreamingMusicDownloadProtocol.probe.bytes, stopped, "The paused transfer must stop receiving chunks")
        XCTAssertFalse(downloads.isDownloaded(1)); XCTAssertFalse(downloads.isDownloaded(2))
        downloads.clear(); await downloads.configure()
        XCTAssertEqual(downloads.collections[id]?.userPaused, true, "The latest selection and pause must both survive relaunch")
        XCTAssertEqual(Set(downloads.collections[id]?.songs.map(\.id) ?? []), [1, 2])
        await downloads.pause(id, paused: false)
        for _ in 0..<1500 where !downloads.isDownloaded(1) || !downloads.isDownloaded(2) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(downloads.isDownloaded(1)); XCTAssertTrue(downloads.isDownloaded(2))
        await downloads.pause(id, paused: true)
        await downloads.removeSong(1)
        XCTAssertEqual(downloads.collections[id]?.userPaused, true, "Removing one selection must not resume the remaining songs")
    }
    func testPausePersistenceMergesNewSelectionsAndRejectsAnOlderIntent() async throws {
        let root = URL.applicationSupportDirectory.appending(path: "Music Pause Merge/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()); _ = try await files.load()
        let first = try song(), initial = collection("a", song: first)
        try await files.save(initial)
        try await files.setPaused(initial.id, paused: true, revision: 1)
        let track = try JSONDecoder().decode(Track.self, from: Data(#"{"id":18,"title":"Another song","artist":"Artist","album":"Album"}"#.utf8))
        let second = DownloadedSong(track: track, sourceRevision: String(repeating: "b", count: 64), sizeBytes: 3, mimeType: "audio/mpeg")
        let stale = MusicDownloadCollection(id: initial.id, source: initial.source, item: initial.item, revision: "new-selection", songs: [first, second])
        try await files.save(stale)
        var snapshot = try await files.load(prepare: false)
        XCTAssertEqual(snapshot.collections.first?.userPaused, true)
        XCTAssertEqual(snapshot.collections.first?.songs.count, 2, "Pause cannot overwrite a newer selection with an older snapshot")
        try await files.setPaused(initial.id, paused: false, revision: 3)
        try await files.setPaused(initial.id, paused: true, revision: 2)
        var pausedSnapshot = stale; pausedSnapshot.userPaused = true
        try await files.save(pausedSnapshot)
        snapshot = try await files.load(prepare: false)
        XCTAssertEqual(snapshot.collections.first?.userPaused, false, "An older Pause or paused snapshot cannot undo Resume")
    }
    func testUserPauseStopsRealHTTPAndRetainsAValidatedRangeInForegroundAndBackgroundSessions() async throws {
        for background in [false, true] {
            let server = try RangeDownloadFixture(byteCount: 8 * 1024 * 1024, chunkDelayMilliseconds: 25)
            defer { server.stop() }
            for _ in 0..<500 where server.port == nil { try await Task.sleep(for: .milliseconds(10)) }
            let port = try XCTUnwrap(server.port)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/fixture"))
            let root = URL.applicationSupportDirectory.appending(path: "Music Pause HTTP/" + UUID().uuidString)
            let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()); _ = try await files.load()
            let song = DownloadedSong(track: try song().track, sourceRevision: String(repeating: "a", count: 64),
                                      sizeBytes: Int64(server.payloadSize), mimeType: "audio/mpeg", durationSeconds: 120)
            let holder = PausedHTTPDownloadHolder()
            let identifier = "pause-http-" + UUID().uuidString
            let delegate = MusicDownloadDelegate(root: root, identifier: identifier, songs: [song.key:song], origins: [],
                progress: { _, _, bytes, _ in Task { @MainActor in holder.bytes = bytes } },
                completed: { result in Task { @MainActor in holder.results[result.attempt] = result } })
            let config = background ? URLSessionConfiguration.background(withIdentifier: identifier) : .ephemeral
            config.isDiscretionary = false
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel(); delegate.invalidate(); try? FileManager.default.removeItem(at: root) }
            let attempt = UUID().uuidString.lowercased(), task = session.downloadTask(with: url)
            task.taskDescription = song.key + "." + attempt
            delegate.register(.init(song: song, url: url, expires: Date().addingTimeInterval(3600), etag: nil, cellular: true), attempt: attempt)
            task.resume()
            for _ in 0..<1000 where holder.bytes < 128 * 1024 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertGreaterThan(holder.bytes, 0)
            XCTAssertLessThan(holder.bytes, song.sizeBytes)
            let opaque = await MusicDownloads.pauseTransfer(task)
            let checkpoint = try XCTUnwrap(opaque, "A validated ranged GET must preserve its actual prefix; background=\(background)")
            for _ in 0..<500 where holder.results[attempt] == nil { try await Task.sleep(for: .milliseconds(10)) }
            let canceled = try XCTUnwrap(holder.results[attempt])
            XCTAssertEqual((canceled.error as? URLError)?.code, .cancelled)
            XCTAssertNil(canceled.file, "An interrupted file cannot become available offline")
            delegate.acknowledged(attempt)
            try await Task.sleep(for: .milliseconds(200))
            let stopped = server.responseBytesSent
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(server.responseBytesSent, stopped, "Actual socket response bytes must stop while paused")
            XCTAssertEqual(server.requestedOffsets.count, 1, "Pause must not restart itself")
            let resumedAttempt = UUID().uuidString.lowercased()
            let resumed = session.downloadTask(withResumeData: checkpoint)
            resumed.taskDescription = song.key + "." + resumedAttempt
            delegate.register(.init(song: song, url: url, expires: Date().addingTimeInterval(3600), etag: canceled.etag, cellular: true), attempt: resumedAttempt)
            resumed.resume()
            for _ in 0..<2000 where holder.results[resumedAttempt] == nil { try await Task.sleep(for: .milliseconds(10)) }
            let completed = try XCTUnwrap(holder.results[resumedAttempt])
            XCTAssertNil(completed.error)
            XCTAssertGreaterThan(server.requestedOffsets.last ?? 0, 0, "Resume must request the remaining range")
            let input = try XCTUnwrap(completed.file, "Verification check \(completed.verificationFailure), HTTP \(completed.status)")
            let receipt = try await files.publish(input, song: song)
            XCTAssertTrue(receipt.matches(song, at: files.file(song)))
            XCTAssertEqual(try Data(contentsOf: files.file(song)), server.expectedPayload)
            delegate.acknowledged(resumedAttempt)
        }
    }
    func testPublicationUsesTheCanonicalStagingDirectoryAndRejectsOutsideFilesAndLinks() async throws {
        let root = URL.applicationSupportDirectory.appending(path: "Music URL Test/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = MusicDownloadFiles(root: URL(fileURLWithPath: root.path, isDirectory: true), authority: MusicDownloadAuthority())
        _ = try await files.load(); let song = try song()
        let input = try staging(root)
        let differentlyRepresented = URL(fileURLWithPath: input.path, isDirectory: false)
        let receipt = try await files.publish(differentlyRepresented, song: song)
        XCTAssertTrue(receipt.matches(song, at: files.file(song)))
        let outside = root.appending(path: "staging-other/file.tmp")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: outside)
        do { _ = try await files.publish(outside, song: song); XCTFail("Accepted a sibling staging directory") } catch MusicDownloadStorageError.invalidStaging(1) {}
        let remote = try XCTUnwrap(URL(string: "https://fixture.invalid" + input.path))
        do { _ = try await files.publish(remote, song: song); XCTFail("Accepted a non-file URL") } catch MusicDownloadStorageError.invalidStaging(1) {}
        let link = root.appending(path: "staging/link.tmp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        do { _ = try await files.publish(link, song: song); XCTFail("Accepted a symbolic file") } catch MusicDownloadStorageError.invalidStaging(2) {}
        try FileManager.default.removeItem(at: root.appending(path: "staging"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "staging"), withDestinationURL: outside.deletingLastPathComponent())
        do { _ = try await files.publish(root.appending(path: "staging/file.tmp"), song: song); XCTFail("Accepted a redirected staging directory") } catch MusicDownloadStorageError.invalidStaging(1) {}
    }
    func testBackgroundWakeupWaitsForDownloadedFilePublicationAcknowledgement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority()); _ = try await files.load()
        let holder = DownloadCompletionHolder()
        let song = DownloadedSong(track: try song().track, sourceRevision: String(repeating: "a", count: 64),
                                  sizeBytes: 1920044, mimeType: "audio/wav", durationSeconds: 120)
        let identifier = "download-test-" + UUID().uuidString
        let url = URL(string: "https://fixture.invalid/api/v1/native/music-downloads/audio/17?download_grant=fixture.signature")!
        let delegate = MusicDownloadDelegate(root: root, identifier: identifier, songs: [song.key:song], origins: ["fixture.invalid:443"],
            progress: { _, _, _, _ in }, completed: { result in Task { @MainActor in holder.result = result } })
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IndividualDownloadProtocol.self]
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel(); delegate.invalidate(); try? FileManager.default.removeItem(at: root) }
        let attempt = UUID().uuidString.lowercased(), task = session.downloadTask(with: url)
        task.taskDescription = song.key + "." + attempt
        delegate.register(.init(song: song, url: url, expires: Date().addingTimeInterval(3600), etag: nil, cellular: false), attempt: attempt)
        task.resume()
        for _ in 0..<500 where holder.result == nil { try await Task.sleep(for: .milliseconds(10)) }
        let result = try XCTUnwrap(holder.result)
        XCTAssertNil(result.error); XCTAssertNotNil(result.file, "Verification stage \(result.verificationFailure), HTTP \(result.status)")
        var systemCompletions = 0
        AudiobookBackgroundEvents.receive(identifier) { systemCompletions += 1 }
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(systemCompletions, 0, "iOS must not suspend the app before its saved-file receipt is durable")
        let receipt = try await files.publish(try XCTUnwrap(result.file), song: song)
        XCTAssertTrue(receipt.matches(song, at: files.file(song)))
        delegate.acknowledged(result.attempt)
        for _ in 0..<100 where systemCompletions == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(systemCompletions, 1)
        delegate.acknowledged(result.attempt)
        try await Task.sleep(for: .milliseconds(20)); XCTAssertEqual(systemCompletions, 1)
    }
}

@MainActor private final class DownloadCompletionHolder { var result: MusicDownloadCompletion? }
@MainActor private final class PausedHTTPDownloadHolder {
    var bytes: Int64 = 0
    var results: [String: MusicDownloadCompletion] = [:]
}

private actor IndividualDownloadTransport: HTTPTransport {
    let auth = UITestTransport()
    private var holdingSelection = false
    private var selectionWaiter: CheckedContinuation<Void, Never>?
    var selectionWaiting: Bool { selectionWaiter != nil }
    func holdSelection() { holdingSelection = true }
    func releaseSelection() { holdingSelection = false; selectionWaiter?.resume(); selectionWaiter = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url?.path.hasSuffix("/music-downloads/manifest") == true else { return try await auth.send(request) }
        let input = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let ids = input["ids"] as? [Int] ?? [1, 2]
        let source = input["source"] as? [String: String]
        if holdingSelection, source == nil, ids == [2] { await withCheckedContinuation { selectionWaiter = $0 } }
        let items: [[String: Any]] = ids.map { id in
            ["track_id":id,"track":["id":id,"title":"Song \(id)","artist":"Artist","album":"Album"],
             "source_revision":String(repeating:"a",count:64),"size_bytes":1920044,"mime_type":"audio/wav","duration_seconds":120,
             "url":"/api/v1/native/music-downloads/audio/\(id)?download_grant=fixture.signature","url_expires":Date().timeIntervalSince1970+3600]
        }
        let item: [String: Any] = ["id":source?["id"] ?? "songs","kind":source?["kind"] ?? "tracks","name":"Album","subtitle":"Artist","section":"","track_count":ids.count]
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:
            ["item":item,"revision":String(repeating:"a",count:32),"items":items,"total":ids.count,"next_offset":NSNull()]))
    }
}

private final class IndividualDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let bytes = UITestAudiobookAudio.data(seconds: 120)
        let response = HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"audio/wav","Content-Length":String(bytes.count),"ETag":"\"fixture-audio\""])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:bytes); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class MusicDownloadStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var revision = UUID()
    var bytes: Int { lock.withLock { total } }
    func reset() { lock.withLock { total = 0; revision = UUID() } }
    var generation: UUID { lock.withLock { revision } }
    func record(_ count: Int, generation: UUID) { lock.withLock { if revision == generation { total += count } } }
}

private final class StreamingMusicDownloadProtocol: URLProtocol, @unchecked Sendable {
    static let probe = MusicDownloadStreamProbe()
    private let queue = DispatchQueue(label: "music-download-stream-fixture")
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let bytes = UITestAudiobookAudio.data(seconds: 120), generation = Self.probe.generation
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type":"audio/wav", "Content-Length":String(bytes.count), "ETag":"\"fixture-audio\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        send(bytes, offset: 0, generation: generation)
    }
    private func send(_ bytes: Data, offset: Int, generation: UUID) {
        guard !lock.withLock({ stopped }) else { return }
        let end = min(bytes.count, offset + 16 * 1024)
        Self.probe.record(end - offset, generation: generation)
        client?.urlProtocol(self, didLoad: bytes.subdata(in: offset..<end))
        if end == bytes.count { client?.urlProtocolDidFinishLoading(self) }
        else { queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in self?.send(bytes, offset: end, generation: generation) } }
    }
    override func stopLoading() { lock.withLock { stopped = true } }
}
