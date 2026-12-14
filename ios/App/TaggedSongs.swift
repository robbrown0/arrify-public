import Foundation
import CryptoKit
import ArrifyCore

/// Recognition metadata only. Audio is never stored or uploaded to Arrify.
struct TaggedSong: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artworkURL: URL?
    let appleMusicURL: URL?
    let shazamURL: URL?
    var discovered: Date

    var valid: Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.allSatisfy { $0.isASCII && $0.isNumber }
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf8.count <= 2048
            && artist.utf8.count <= 2048 && discovered.timeIntervalSince1970.isFinite
            && [artworkURL, appleMusicURL, shazamURL].compactMap { $0 }.allSatisfy { $0.scheme == "https" && $0.host != nil && $0.absoluteString.utf8.count <= 4096 }
            && (appleMusicURL == nil || appleMusicURL?.host == "music.apple.com")
            && (shazamURL == nil || shazamURL?.host == "www.shazam.com" || shazamURL?.host == "shazam.com")
    }
}

struct PendingSongTag: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let discovered: Date
    let signature: Data
    var noMatch = false
}

struct TaggedSongsSnapshot: Codable, Equatable, Sendable {
    var songs: [TaggedSong] = []
    var pending: [PendingSongTag] = []
    var mutations: [TaggedSongMutation] = []
    var accountSyncInitialized = false
    var syncDeviceId = UUID()
    var nextSequence = 0
    init(songs: [TaggedSong] = [], pending: [PendingSongTag] = []) { self.songs = songs; self.pending = pending }
    private enum CodingKeys: String, CodingKey { case songs, pending, mutations, accountSyncInitialized, syncDeviceId, nextSequence }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        songs = try values.decode([TaggedSong].self, forKey: .songs)
        pending = try values.decode([PendingSongTag].self, forKey: .pending)
        mutations = try values.decodeIfPresent([TaggedSongMutation].self, forKey: .mutations) ?? []
        accountSyncInitialized = try values.decodeIfPresent(Bool.self, forKey: .accountSyncInitialized) ?? false
        syncDeviceId = try values.decodeIfPresent(UUID.self, forKey: .syncDeviceId) ?? UUID()
        nextSequence = try values.decodeIfPresent(Int.self, forKey: .nextSequence) ?? 0
    }
}

/// Serial, atomic, account-scoped storage. Revisions reject late writes after
/// deletion; a capture cannot accidentally publish into a later signed-in account.
protocol TaggedSongsStoring: Sendable {
    func load(scope: String) async throws -> TaggedSongsSnapshot
    func save(_ snapshot: TaggedSongsSnapshot, scope: String, revision: Int) async throws -> Bool
    func remove(scope: String, revision: Int) async throws
}

actor TaggedSongsFiles: TaggedSongsStoring {
    enum Failure: Error { case unreadable, full }
    static let maximumSignatureBytes = 1_048_576
    static let maximumPending = 20
    private let directory: URL
    private var revisions: [String: Int] = [:]
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "TaggedSongs")) { self.directory = directory }
    private func file(_ scope: String) -> URL {
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }
    func load(scope: String) throws -> TaggedSongsSnapshot {
        let url = file(scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return TaggedSongsSnapshot() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 40_000_001), data.count <= 40_000_000,
              let value = try? JSONDecoder().decode(TaggedSongsSnapshot.self, from: data),
              value.songs.count <= 10_000, value.songs.allSatisfy(\.valid), value.mutations.count <= 10_000,
              Set(value.mutations.map(\.id)).count == value.mutations.count, value.mutations.allSatisfy(\.valid),
              (0...9_007_199_254_740_991).contains(value.nextSequence), value.mutations.map(\.sequence) == value.mutations.map(\.sequence).sorted(),
              Set(value.mutations.map(\.sequence)).count == value.mutations.count, value.mutations.allSatisfy({ $0.sequence <= value.nextSequence }),
              Set(value.songs.map(\.id)).count == value.songs.count,
              value.pending.count <= Self.maximumPending,
              Set(value.pending.map(\.id)).count == value.pending.count,
              value.pending.allSatisfy({ !$0.signature.isEmpty && $0.signature.count <= Self.maximumSignatureBytes && $0.discovered.timeIntervalSince1970.isFinite }) else { throw Failure.unreadable }
        return value
    }
    @discardableResult
    func save(_ snapshot: TaggedSongsSnapshot, scope: String, revision: Int) throws -> Bool {
        guard revision >= (revisions[scope] ?? 0) else { return false }
        guard snapshot.songs.count <= 10_000, snapshot.songs.allSatisfy(\.valid), snapshot.mutations.count <= 10_000, snapshot.mutations.allSatisfy(\.valid),
              (0...9_007_199_254_740_991).contains(snapshot.nextSequence), snapshot.mutations.allSatisfy({ $0.sequence <= snapshot.nextSequence }),
              Set(snapshot.mutations.map(\.sequence)).count == snapshot.mutations.count, snapshot.mutations.map(\.sequence) == snapshot.mutations.map(\.sequence).sorted(),
              snapshot.pending.count <= Self.maximumPending,
              snapshot.pending.allSatisfy({ !$0.signature.isEmpty && $0.signature.count <= Self.maximumSignatureBytes }) else { throw Failure.full }
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= 40_000_000 else { throw Failure.full }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // Account metadata comes from the server. Keep local intent sequences
        // device-only so restoring a backup cannot clone a sync device identity.
        var folder = directory, resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        try data.write(to: file(scope), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        revisions[scope] = revision
        return true
    }
    func remove(scope: String, revision: Int) throws {
        revisions[scope] = max(revision, revisions[scope] ?? 0)
        let url = file(scope)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

extension TaggedSong {
    var accountRecord: AccountTaggedSong {
        AccountTaggedSong(shazamId: id, title: title, artist: artist, artworkUrl: artworkURL,
            appleMusicUrl: appleMusicURL, shazamUrl: shazamURL, discoveredAt: discovered.timeIntervalSince1970)
    }
    init(_ record: AccountTaggedSong) {
        self.init(id: record.shazamId, title: record.title, artist: record.artist, artworkURL: record.artworkUrl,
            appleMusicURL: record.appleMusicUrl, shazamURL: record.shazamUrl, discovered: Date(timeIntervalSince1970: record.discoveredAt))
    }
}

extension TaggedSongMutation {
    var valid: Bool {
        guard sequence > 0, sequence <= 9_007_199_254_740_991, !shazamId.isEmpty, shazamId.utf8.count <= 128, shazamId.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        if kind == "delete" { return song == nil }
        return ["upsert", "import"].contains(kind) && song.map { $0.shazamId == shazamId && TaggedSong($0).valid } == true
    }
}

enum SongIdentificationResult: Sendable, Equatable {
    case match(TaggedSong)
    case noMatch
    case failed(signature: Data?)
    case microphoneDenied
    case cancelled
}

@MainActor protocol SongIdentifying: AnyObject {
    func identify() async -> SongIdentificationResult
    func retry(signature: Data) async -> SongIdentificationResult
    func cancel()
    func addToShazam(_ song: TaggedSong) async throws
}

/// Conservative catalog linking: exact normalized title AND artist. Never
/// silently substitute a cover, live recording, remix or a fuzzy search result.
enum TaggedSongCatalog {
    static func candidates(for song: TaggedSong, in tracks: [Track]) -> [Track] {
        tracks.filter { normalize($0.title) == normalize(song.title) && normalize($0.artist) == normalize(song.artist) }
    }
    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
