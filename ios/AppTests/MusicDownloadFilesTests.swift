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
}
