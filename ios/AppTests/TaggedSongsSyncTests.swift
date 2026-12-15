import XCTest
import ArrifyCore
@testable import Arrify

@MainActor final class TaggedSongsSyncTests: XCTestCase {
    private let song = TaggedSong(id: "12345", title: "First Light", artist: "Arrify Studio", artworkURL: nil, appleMusicURL: nil, shazamURL: nil, discovered: Date())
    private func store(_ backend: TagAccountFixture, root: URL) -> SongIdentificationStore {
        SongIdentificationStore(identifier: SyncIdentifier(), files: TaggedSongsFiles(directory: root), remote: backend)
    }
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    func testTagsAndDeletesFollowTheAccountAcrossTwoDevicesWithoutRecording() async throws {
        let backend = TagAccountFixture(), phoneRoot = root(), tabletRoot = root()
        let phone = store(backend, root: phoneRoot), tablet = store(backend, root: tabletRoot)
        defer { phone.clear(); tablet.clear(); try? FileManager.default.removeItem(at: phoneRoot); try? FileManager.default.removeItem(at: tabletRoot) }
        await phone.configure(scope: "account-A"); await tablet.configure(scope: "account-A")
        await phone.saveMatchAgain(song); await phone.syncNow(); await tablet.syncNow()
        XCTAssertEqual(tablet.songs.map(\.id), [song.id])
        await tablet.removeSong(song.id); await tablet.syncNow(); await phone.syncNow()
        XCTAssertTrue(phone.songs.isEmpty)
        await tablet.configure(scope: "account-B"); await tablet.syncNow()
        XCTAssertTrue(tablet.songs.isEmpty)
    }
    func testOfflineOutboxSurvivesRelaunchAndReplaysTheOriginalSequence() async throws {
        let backend = TagAccountFixture(), directory = root()
        await backend.setOffline(true)
        let first = store(backend, root: directory)
        await first.configure(scope: "account-A"); await first.saveMatchAgain(song); await first.syncNow()
        let before = try await TaggedSongsFiles(directory: directory).load(scope: "account-A")
        XCTAssertEqual(before.mutations.count, 1); XCTAssertEqual(first.songs.map(\.id), [song.id])
        first.clear()
        let cold = store(backend, root: directory)
        defer { cold.clear(); try? FileManager.default.removeItem(at: directory) }
        await cold.configure(scope: "account-A")
        await backend.setOffline(false); await cold.syncNow()
        let after = try await TaggedSongsFiles(directory: directory).load(scope: "account-A")
        XCTAssertTrue(after.mutations.isEmpty); XCTAssertEqual(after.syncDeviceId, before.syncDeviceId)
        XCTAssertEqual(after.nextSequence, before.nextSequence)
        let server = await backend.records("account-A")
        XCTAssertEqual(server.map(\.shazamId), [song.id])
    }
    func testLegacyHistoryImportsWithoutResurrectingADeletedAccountTag() async throws {
        let backend = TagAccountFixture(), directory = root(), phoneRoot = root()
        let phone = store(backend, root: phoneRoot)
        defer { phone.clear(); try? FileManager.default.removeItem(at: directory); try? FileManager.default.removeItem(at: phoneRoot) }
        await phone.configure(scope: "account-A"); await phone.saveMatchAgain(song); await phone.syncNow()
        await phone.removeSong(song.id); await phone.syncNow()
        let legacy: [String: Any] = ["songs": try JSONSerialization.jsonObject(with: JSONEncoder().encode([song])), "pending": []]
        let decoded = try JSONDecoder().decode(TaggedSongsSnapshot.self, from: JSONSerialization.data(withJSONObject: legacy))
        try await TaggedSongsFiles(directory: directory).save(decoded, scope: "account-A", revision: 0)
        let tablet = store(backend, root: directory)
        defer { tablet.clear() }
        await tablet.configure(scope: "account-A"); await tablet.syncNow()
        XCTAssertTrue(tablet.songs.isEmpty)
    }
    func testLateAccountReadCannotReplaceTheNextAccountsHistory() async throws {
        let backend = TagAccountFixture(), directory = root(), current = store(backend, root: directory)
        defer { current.clear(); Task { await backend.release() }; try? FileManager.default.removeItem(at: directory) }
        await current.configure(scope: "account-A"); await current.syncNow()
        await backend.holdNextRead()
        current.refreshAccount()
        for _ in 0..<300 { if await backend.waiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let held = await backend.waiting; XCTAssertTrue(held)
        await current.configure(scope: "account-B"); await current.syncNow()
        await backend.release(); await Task.yield()
        XCTAssertTrue(current.songs.isEmpty); XCTAssertNil(current.syncError)
    }
    func testUnchangedRefreshDoesNotRewriteTheProtectedOfflineHistory() async throws {
        let backend = TagAccountFixture(), directory = root(), current = store(backend, root: directory)
        defer { current.clear(); try? FileManager.default.removeItem(at: directory) }
        await current.configure(scope: "account-A"); await current.saveMatchAgain(song); await current.syncNow()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(1100))
        await current.syncNow()
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after)
    }
    func testLargeValidMetadataIsSplitBelowTheHTTPBodyLimit() async throws {
        let backend = TagAccountFixture(), directory = root(), current = store(backend, root: directory)
        defer { current.clear(); try? FileManager.default.removeItem(at: directory) }
        await backend.setOffline(true); await current.configure(scope: "account-A")
        let path = String(repeating: "a", count: 3900)
        for id in 1000..<1020 {
            let large = TaggedSong(id: String(id), title: String(repeating: "T", count: 2000), artist: String(repeating: "A", count: 2000),
                artworkURL: URL(string: "https://images.example.invalid/" + path), appleMusicURL: URL(string: "https://music.apple.com/" + path),
                shazamURL: URL(string: "https://www.shazam.com/" + path), discovered: Date())
            XCTAssertTrue(large.valid); await current.saveMatchAgain(large)
        }
        await current.syncNow(); await backend.setOffline(false); await current.syncNow()
        let records = await backend.records("account-A"), maximum = await backend.maximumUploadBytes, batches = await backend.uploadBatches
        XCTAssertEqual(records.count, 20); XCTAssertLessThanOrEqual(maximum, 128_000); XCTAssertGreaterThan(batches, 1)
        XCTAssertTrue(current.snapshot.mutations.isEmpty)
    }
    func testRefreshCannotUploadAnIntentWhileItsLocalSaveIsPendingOrFails() async throws {
        let backend = TagAccountFixture(), directory = root(), files = HeldTagFiles(directory: directory)
        let current = SongIdentificationStore(identifier: SyncIdentifier(), files: files, remote: backend)
        defer { current.clear(); try? FileManager.default.removeItem(at: directory) }
        await current.configure(scope: "account-A"); await current.syncNow()
        await files.holdSaves()
        let save = Task { await current.saveMatchAgain(song) }
        for _ in 0..<200 { if await files.waiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let pending = await files.waiting; XCTAssertTrue(pending)
        current.refreshAccount()
        for _ in 0..<200 { if !current.syncing { break }; try await Task.sleep(for: .milliseconds(5)) }
        let server = await backend.records("account-A")
        XCTAssertTrue(server.isEmpty, "An unsaved tag must never reach the server")
        XCTAssertFalse(current.syncing)
        await files.failPendingSaves(); await save.value
        await current.syncNow()
        let afterFailure = await backend.records("account-A")
        XCTAssertTrue(afterFailure.isEmpty); XCTAssertTrue(current.songs.isEmpty)
    }
}

private actor HeldTagFiles: TaggedSongsStoring {
    private let files: TaggedSongsFiles
    private var hold = false
    private var continuations: [CheckedContinuation<Void, Error>] = []
    init(directory: URL) { files = TaggedSongsFiles(directory: directory) }
    var waiting: Bool { !continuations.isEmpty }
    func holdSaves() { hold = true }
    func failPendingSaves() {
        hold = false; let pending = continuations; continuations = []
        for continuation in pending { continuation.resume(throwing: CocoaError(.fileWriteOutOfSpace)) }
    }
    func load(scope: String) async throws -> TaggedSongsSnapshot { try await files.load(scope: scope) }
    func save(_ snapshot: TaggedSongsSnapshot, scope: String, revision: Int) async throws -> Bool {
        if hold { try await withCheckedThrowingContinuation { continuations.append($0) } }
        return try await files.save(snapshot, scope: scope, revision: revision)
    }
    func remove(scope: String, revision: Int) async throws { try await files.remove(scope: scope, revision: revision) }
}

@MainActor private final class SyncIdentifier: SongIdentifying {
    func identify() async -> SongIdentificationResult { XCTFail("Account sync must never record"); return .cancelled }
    func retry(signature: Data) async -> SongIdentificationResult { .noMatch }
    func cancel() {}
    func addToShazam(_ song: TaggedSong) async throws { XCTFail("Account sync must not write to Shazam/iCloud") }
}
private actor TagAccountFixture: TaggedSongsSyncing {
    private var values: [String: [String: AccountTaggedSong]] = [:]
    private var deleted: [String: Set<String>] = [:]
    private var watermarks: [String: Int] = [:]
    private var revision = 0
    private(set) var maximumUploadBytes = 0, uploadBatches = 0
    private var offline = false, hold = false
    private var held: CheckedContinuation<Void, Never>?
    var waiting: Bool { held != nil }
    func setOffline(_ value: Bool) { offline = value }
    func holdNextRead() { hold = true }
    func release() { held?.resume(); held = nil }
    func records(_ scope: String) -> [AccountTaggedSong] { Array(values[scope, default: [:]].values) }
    func upload(_ mutations: [TaggedSongMutation], deviceId: UUID, scope: String) async throws -> TaggedSongsAcknowledgement {
        if offline { throw URLError(.notConnectedToInternet) }
        struct Input: Encodable { let deviceId: UUID; let mutations: [TaggedSongMutation] }
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        maximumUploadBytes = max(maximumUploadBytes, try encoder.encode(Input(deviceId: deviceId, mutations: mutations)).count)
        uploadBatches += 1
        let device = scope + deviceId.uuidString
        for change in mutations where change.sequence > watermarks[device, default: 0] {
            if change.kind == "delete" { values[scope, default: [:]][change.shazamId] = nil; deleted[scope, default: []].insert(change.shazamId) }
            else if change.kind != "import" || (values[scope]?[change.shazamId] == nil && !deleted[scope, default: []].contains(change.shazamId)) {
                values[scope, default: [:]][change.shazamId] = change.song
                deleted[scope, default: []].remove(change.shazamId)
            }
            watermarks[device] = change.sequence; revision += 1
        }
        return TaggedSongsAcknowledgement(acknowledged: mutations.map(\.id))
    }
    func page(scope: String, offset: Int, revision: Int?) async throws -> AccountTaggedSongsPage {
        if offline { throw URLError(.notConnectedToInternet) }
        let page = AccountTaggedSongsPage(revision: self.revision, entries: records(scope), nextOffset: nil)
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        return page
    }
}
