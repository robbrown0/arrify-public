#if DEBUG
import Foundation

/// Deterministic presentation fixtures never open the simulator microphone or
/// call Shazam. Native service validation remains a separate physical-device check.
@MainActor final class UITestSongIdentifier: SongIdentifying {
    let mode: String
    private var continuation: CheckedContinuation<SongIdentificationResult, Never>?
    init(mode: String) { self.mode = mode }
    func identify() async -> SongIdentificationResult {
        switch mode {
        case "listening": return await withCheckedContinuation { continuation = $0 }
        case "denied": return .microphoneDenied
        case "pending": return .failed(signature: Data("ui-signature-fixture".utf8))
        default:
            return .match(TaggedSong(id: "12345", title: "Just Like a Pill", artist: "P!nk", artworkURL: nil,
                appleMusicURL: URL(string: "https://music.apple.com/us/song/12345"), shazamURL: nil, discovered: Date()))
        }
    }
    func retry(signature: Data) async -> SongIdentificationResult { .failed(signature: nil) }
    func cancel() { continuation?.resume(returning: .cancelled); continuation = nil }
    func addToShazam(_ song: TaggedSong) async throws {}
}

/// Only the explicit layout fixture seeds recognition metadata. Use the real
/// protected file store so recognition/save/navigation still exercise persistence.
actor UITestTaggedSongsFiles: TaggedSongsStoring {
    private let files = TaggedSongsFiles(directory: FileManager.default.temporaryDirectory.appending(path: "tag-layout-" + UUID().uuidString))
    private var seeded: Set<String> = []
    func load(scope: String) async throws -> TaggedSongsSnapshot {
        let existing = try await files.load(scope: scope)
        guard seeded.insert(scope).inserted, existing.songs.isEmpty else { return existing }
        let now = Date(), calendar = Calendar.current
        let examples: [(String, String, String, Date)] = [
            ("90001", "All the Luck in the World", "Billy Strings & Circles Around the Sun", now.addingTimeInterval(-3600)),
            ("90002", "Carolina Rolling By", "Mipso", now.addingTimeInterval(-7200)),
            ("90003", "White Christmas", "Bing Crosby", now.addingTimeInterval(-10800)),
            ("90004", "Take Five", "Dave Brubeck Quartet", now.addingTimeInterval(-14400)),
            ("90005", "Makin’ Me Look Good Again", "Drake White", calendar.date(byAdding: .month, value: -1, to: now) ?? now)
        ]
        let value = TaggedSongsSnapshot(songs: examples.map { id, title, artist, date in
            TaggedSong(id: id, title: title, artist: artist, artworkURL: nil,
                appleMusicURL: URL(string: "https://music.apple.com/us/album/fixture-album/1000?i=" + id), shazamURL: nil, discovered: date)
        })
        _ = try await files.save(value, scope: scope, revision: 0)
        return value
    }
    func save(_ value: TaggedSongsSnapshot, scope: String, revision: Int) async throws -> Bool {
        try await files.save(value, scope: scope, revision: revision)
    }
    func remove(scope: String, revision: Int) async throws { try await files.remove(scope: scope, revision: revision) }
}
#endif
