import Foundation
import CryptoKit
import ArrifyCore

/// Revocation is synchronous; publication cannot race a sign-out or account
/// switch after a lengthy file hash. The lock covers only atomic publication.
final class MusicDownloadAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var protected: Set<String> = []
    private var retained: Set<String>?
    func invalidate() { lock.withLock { active = false } }
    func protect(_ keys: Set<String>) { lock.withLock { protected = keys } }
    func retain(_ keys: Set<String>) { lock.withLock { retained = keys } }
    /// Recheck live references at each deletion. A queued pruning operation can
    /// carry an old snapshot while another selection or file is being saved.
    func removeIfUnreferenced(_ key: String, keeping fallback: Set<String>, _ body: () throws -> Void) throws {
        try lock.withLock {
            guard active else { throw CancellationError() }
            guard !(retained ?? fallback).contains(key), !protected.contains(key) else { return }
            try body()
        }
    }
    func perform<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard active else { throw CancellationError() }
            return try body()
        }
    }
    func publication<T>(key: String, _ body: (Bool) throws -> T) throws -> T {
        try lock.withLock {
            guard active else { throw CancellationError() }
            return try body(protected.contains(key))
        }
    }
}

enum MusicDownloadStorageError: Error { case fileInUse, invalidStaging(Int) }

struct MusicDownloadedFile: Codable, Sendable {
    let key: String
    let sizeBytes: Int64
    let sha256: String
    let modified: Date
    func matches(_ song: DownloadedSong, at file: URL) -> Bool {
        guard key == song.key, sizeBytes == song.sizeBytes, sha256.count == 64,
              sha256.allSatisfy({ "0123456789abcdef".contains($0) }),
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? -1) == sizeBytes, let date = values.contentModificationDate else { return false }
        return date == modified
    }
}

/// One immutable account directory, never shared with temporary AudioCache.
/// Each completion writes a small receipt; byte progress never rewrites the
/// collection snapshot or an index of all downloaded songs.
actor MusicDownloadFiles {
    private struct PlaybackCursor: Codable {
        let queueDigest: String
        let position: Double
    }
    private var checkpointIdentity: String?
    private var checkpointDigest: String?
    private var pauseIntents: [String: (revision: UInt64, paused: Bool)] = [:]
    struct Loaded: Sendable {
        let collections: [MusicDownloadCollection]
        let receipts: [String: MusicDownloadedFile]
    }
    let root: URL
    let authority: MusicDownloadAuthority
    init(root: URL, authority: MusicDownloadAuthority) { self.root = root; self.authority = authority }
    nonisolated func file(_ song: DownloadedSong) -> URL {
        root.appending(path: "files/" + song.key + "." + song.fileExtension)
    }
    private func collectionFile(_ id: String) throws -> URL {
        guard id.count == 64, id.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw APIError.invalidResponse }
        return root.appending(path: "collections/" + id + ".json")
    }
    private func receiptFile(_ song: DownloadedSong) -> URL { root.appending(path: "receipts/" + song.key + ".json") }
    func load(prepare: Bool = true) throws -> Loaded {
        if prepare { try authority.perform {
            for part in ["", "files", "collections", "receipts", "staging"] {
                try FileManager.default.createDirectory(at: root.appending(path: part), withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            }
            var directory = root; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        } }
        guard FileManager.default.fileExists(atPath: root.appending(path: "collections").path) else { return Loaded(collections: [], receipts: [:]) }
        let decoder = JSONDecoder()
        let entries = try FileManager.default.contentsOfDirectory(at: root.appending(path: "collections"), includingPropertiesForKeys: [.fileSizeKey])
        var collections: [MusicDownloadCollection] = []
        var songs: [String: DownloadedSong] = [:]
        // A bounded catalog of explicit collections, not a cache of the server.
        for entry in entries.prefix(256) where entry.pathExtension == "json" {
            guard let bytes = try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes <= 32 * 1024 * 1024,
                  let data = try? Data(contentsOf: entry), let value = try? decoder.decode(MusicDownloadCollection.self, from: data),
                  value.id == entry.deletingPathExtension().lastPathComponent,
                  (try? collectionFile(value.id)) != nil, value.songs.count <= 10000,
                  !value.songs.isEmpty, value.songs.allSatisfy(\.valid),
                  Set(value.songs.map(\.key)).count == value.songs.count else { continue }
            guard Set(songs.keys).union(value.songs.map(\.key)).count <= 50000 else { continue }
            collections.append(value)
            for song in value.songs { songs[song.key] = song }
        }
        var receipts: [String: MusicDownloadedFile] = [:]
        for song in songs.values {
            guard let data = try? Data(contentsOf: receiptFile(song)), data.count <= 2048,
                  let receipt = try? decoder.decode(MusicDownloadedFile.self, from: data), receipt.matches(song, at: file(song)) else { continue }
            receipts[song.key] = receipt
        }
        return Loaded(collections: collections, receipts: receipts)
    }
    func save(_ collection: MusicDownloadCollection) throws {
        guard !collection.songs.isEmpty, collection.songs.count <= 10000, collection.songs.allSatisfy(\.valid),
              Set(collection.songs.map(\.key)).count == collection.songs.count else { throw APIError.invalidResponse }
        let path = try collectionFile(collection.id)
        var current = collection
        current.userPaused = pauseIntents[collection.id]?.paused ?? current.userPaused
        let data = try JSONEncoder().encode(current)
        try authority.perform { try data.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
    /// Merge intent into the latest selection on this file actor. An older
    /// snapshot or a delayed Pause cannot overwrite a newer Resume.
    func setPaused(_ id: String, paused: Bool, revision: UInt64) throws {
        if let intent = pauseIntents[id], revision <= intent.revision { return }
        let path = try collectionFile(id)
        guard let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32 * 1024 * 1024,
              let bytes = try? Data(contentsOf: path),
              let current = try? JSONDecoder().decode(MusicDownloadCollection.self, from: bytes), current.id == id else {
            throw APIError.invalidResponse
        }
        pauseIntents[id] = (revision, paused)
        try save(current)
    }
    func removeCollection(_ id: String) throws {
        let path = try collectionFile(id)
        try authority.perform { if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) } }
        pauseIntents[id] = nil
    }
    func savedPlayback() throws -> DownloadedMusicCheckpoint? {
        let queueFile = root.appending(path: "playback-queue.json"), cursorFile = root.appending(path: "playback-cursor.json")
        guard let size = try? queueFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32 * 1024 * 1024,
              let cursorSize = try? cursorFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, cursorSize <= 2048,
              let bytes = try? Data(contentsOf: queueFile), let cursorBytes = try? Data(contentsOf: cursorFile),
              let queue = try? JSONDecoder().decode(DownloadedMusicQueue.self, from: bytes),
              let cursor = try? JSONDecoder().decode(PlaybackCursor.self, from: cursorBytes),
              cursor.queueDigest == SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() else { return nil }
        return try authority.perform { DownloadedMusicCheckpoint(queue: queue, position: cursor.position) }
    }
    func rememberPlayback(_ checkpoint: DownloadedMusicCheckpoint, version: Int) throws {
        let identity = checkpoint.queue.id.uuidString + ":" + String(version) + ":" + (checkpoint.queue.yearRevision?.uuidString ?? "")
        if checkpointIdentity != identity || checkpointDigest == nil {
            let bytes = try JSONEncoder().encode(checkpoint.queue)
            guard bytes.count <= 32 * 1024 * 1024 else { throw APIError.invalidResponse }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try authority.perform { try bytes.write(to: root.appending(path: "playback-queue.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            checkpointIdentity = identity; checkpointDigest = digest
        }
        let cursor = PlaybackCursor(queueDigest: checkpointDigest!, position: checkpoint.position)
        let bytes = try JSONEncoder().encode(cursor)
        try authority.perform { try bytes.write(to: root.appending(path: "playback-cursor.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
    func publish(_ staging: URL, song: DownloadedSong) throws -> MusicDownloadedFile {
        guard song.valid else { throw APIError.invalidResponse }
        // Compare canonical filesystem components, not URL directory hints or
        // relative bases. Resolve root aliases before appending "staging", so
        // a symbolic staging directory cannot redirect publication elsewhere.
        let expected = root.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("staging", isDirectory: true)
        guard root.isFileURL, staging.isFileURL,
              staging.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().pathComponents == expected.pathComponents else {
            throw MusicDownloadStorageError.invalidStaging(1)
        }
        guard let values = try? staging.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { throw MusicDownloadStorageError.invalidStaging(2) }
        guard Int64(values.fileSize ?? -1) == song.sizeBytes else { throw MusicDownloadStorageError.invalidStaging(3) }
        // Hash once on completion, off the UI actor, before publication.
        let handle = try FileHandle(forReadingFrom: staging)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty { hash.update(data: block) }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let destination = file(song)
        return try authority.publication(key: song.key) { isProtected in
            // Never replace bytes held by another collection/player. An intact
            // file can be reused; a changed file needs explicit removal first.
            if let data = try? Data(contentsOf: receiptFile(song)),
               let previous = try? JSONDecoder().decode(MusicDownloadedFile.self, from: data),
               previous.matches(song, at: destination) {
                try? FileManager.default.removeItem(at: staging)
                return previous
            }
            guard !isProtected else { throw MusicDownloadStorageError.fileInUse }
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: staging, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            let modified = try destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
            let receipt = MusicDownloadedFile(key: song.key, sizeBytes: song.sizeBytes, sha256: digest, modified: modified)
            do {
                try JSONEncoder().encode(receipt).write(to: receiptFile(song), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return receipt
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
    }
    func prune(keeping keys: Set<String>, protected: Set<String>) throws {
        let keep = keys.union(protected)
        for directory in ["files", "receipts"] {
            let paths = try FileManager.default.contentsOfDirectory(at: root.appending(path: directory), includingPropertiesForKeys: nil)
            for path in paths {
                let key = path.deletingPathExtension().lastPathComponent
                try authority.removeIfUnreferenced(key, keeping: keep) { try? FileManager.default.removeItem(at: path) }
            }
        }
    }
    func removeAll() throws {
        try authority.perform { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
        pauseIntents.removeAll()
    }
}
