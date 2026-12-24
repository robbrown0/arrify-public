import Foundation

/// Explicit local playback authority. This is not a server PlaybackState and
/// contains no invented ownership epoch, queue revision, or network capability.
public struct DownloadedMusicQueue: Codable, Sendable {
    public let id: UUID
    public let collectionId: String
    public let source: LibrarySource
    public let item: LibraryEntry
    private var canonical: [DownloadedSong]
    public private(set) var songs: [DownloadedSong]
    public private(set) var index: Int
    public private(set) var occurrence: UUID
    public private(set) var playing = true
    public private(set) var shuffle = false
    public private(set) var repeatMode = "off"
    /// Invalidates only saved display metadata, without changing playback identity.
    public private(set) var yearRevision: UUID?
    public var current: DownloadedSong? { songs.indices.contains(index) ? songs[index] : nil }
    public var upcoming: [DownloadedSong] { songs.indices.contains(index) ? Array(songs.dropFirst(index + 1)) : [] }
    public init(collection: MusicDownloadCollection, readySongs: [DownloadedSong], startingKey: String? = nil, shuffled: Bool = false) throws {
        guard !collection.songs.isEmpty, collection.songs.count <= 10000,
              Set(collection.songs.map(\.key)).count == collection.songs.count else { throw APIError.invalidResponse }
        let originals = Dictionary(uniqueKeysWithValues: collection.songs.map { ($0.key, $0) })
        guard !readySongs.isEmpty, readySongs.count <= 10000, readySongs.allSatisfy({ $0.valid && originals[$0.key] == $0 }),
              Set(readySongs.map(\.key)).count == readySongs.count,
              startingKey == nil || readySongs.contains(where: { $0.key == startingKey }) else { throw APIError.invalidResponse }
        id = UUID(); collectionId = collection.id; source = collection.source; item = collection.item
        canonical = readySongs; songs = readySongs; index = readySongs.firstIndex(where: { $0.key == startingKey }) ?? 0
        occurrence = UUID()
        if shuffled { setShuffle(true) }
    }
    public mutating func setPlaying(_ value: Bool) { playing = value && current != nil }
    @discardableResult public mutating func adoptServerQueue(_ selection: [DownloadedSong], occurrence: UUID,
                                                            playing: Bool, shuffle: Bool, repeatMode: String) -> Bool {
        guard !selection.isEmpty, selection.count <= 10000, selection.allSatisfy(\.valid),
              Set(selection.map(\.id)).count == selection.count, ["off", "one", "all"].contains(repeatMode) else { return false }
        let keys = Set(selection.map(\.key))
        let selected = Dictionary(uniqueKeysWithValues: selection.map { ($0.key, $0) })
        let history = Array(songs.prefix(index).filter { !keys.contains($0.key) }.suffix(10000 - selection.count))
        songs = history + selection; index = history.count
        let retained = Set(songs.map(\.key))
        var order = canonical.filter { retained.contains($0.key) }.map { selected[$0.key] ?? $0 }
        let originalKeys = Set(order.map(\.key))
        order += songs.filter { !originalKeys.contains($0.key) }
        canonical = order
        self.occurrence = occurrence; self.playing = playing; self.shuffle = shuffle; self.repeatMode = repeatMode
        return true
    }
    public var valid: Bool {
        guard collectionId.count == 64, collectionId.allSatisfy({ "0123456789abcdef".contains($0) }),
              !canonical.isEmpty, canonical.count <= 10000, canonical.allSatisfy(\.valid),
              Set(canonical.map(\.key)).count == canonical.count,
              !songs.isEmpty, songs.count <= canonical.count, songs.indices.contains(index),
              Set(songs.map(\.key)).count == songs.count, ["off", "one", "all"].contains(repeatMode) else { return false }
        let saved = Dictionary(uniqueKeysWithValues: canonical.map { ($0.key, $0) })
        return songs.allSatisfy { saved[$0.key] == $0 }
    }
    /// A researched year must not discard a saved cursor or relabel other bytes.
    public func refreshingReleaseYears(from available: [String: DownloadedSong]) -> Self? {
        guard valid else { return nil }
        var replacements: [String: DownloadedSong] = [:]
        var changed = false
        for song in songs {
            guard let incoming = available[song.key] else { return nil }
            var track = song.track
            track.releaseYear = incoming.track.releaseYear
            let expected = DownloadedSong(track: track, sourceRevision: song.sourceRevision,
                sizeBytes: song.sizeBytes, mimeType: song.mimeType, durationSeconds: song.durationSeconds)
            guard incoming == expected else { return nil }
            replacements[song.key] = incoming
            changed = changed || song.track.releaseYear != incoming.track.releaseYear
        }
        guard changed else { return self }
        var result = self
        result.songs = songs.map { replacements[$0.key] ?? $0 }
        result.canonical = canonical.map { replacements[$0.key] ?? $0 }
        result.yearRevision = UUID()
        return result
    }
    @discardableResult public mutating func advance(automatic: Bool = false) -> Bool {
        guard current != nil else { playing = false; return false }
        if automatic && repeatMode == "one" { occurrence = UUID(); playing = true; return true }
        if index + 1 < songs.count { index += 1 }
        else if repeatMode == "all" { index = 0 }
        else { playing = false; return false }
        occurrence = UUID(); playing = true; return true
    }
    public mutating func previous() {
        guard current != nil else { return }
        index = max(0, index - 1); occurrence = UUID(); playing = true
    }
    @discardableResult public mutating func jump(to key: String) -> Bool {
        guard let next = songs.firstIndex(where: { $0.key == key }) else { return false }
        index = next; occurrence = UUID(); playing = true; return true
    }
    public mutating func setShuffle(_ value: Bool, randomize: (inout [DownloadedSong]) -> Void = { $0.shuffle() }) {
        guard shuffle != value, current != nil else { return }
        shuffle = value
        var tail = Array(songs.dropFirst(index + 1))
        if value { randomize(&tail) }
        else {
            let ranks = Dictionary(canonical.enumerated().map { ($0.element.key, $0.offset) }, uniquingKeysWith: { first, _ in first })
            tail.sort { (ranks[$0.key] ?? 0) < (ranks[$1.key] ?? 0) }
        }
        songs = Array(songs.prefix(index + 1)) + tail
    }
    @discardableResult public mutating func setRepeat(_ mode: String) -> Bool {
        guard ["off", "one", "all"].contains(mode) else { return false }
        repeatMode = mode; return true
    }
    @discardableResult public mutating func remove(_ key: String) -> Bool {
        guard let offset = songs.firstIndex(where: { $0.key == key }) else { return false }
        let wasCurrent = offset == index
        songs.remove(at: offset)
        if offset < index { index -= 1 }
        else if wasCurrent { index = min(index, max(0, songs.count - 1)); occurrence = UUID() }
        if songs.isEmpty { playing = false }
        return true
    }
    @discardableResult public mutating func move(_ key: String, before anchor: String?) -> Bool {
        guard let currentKey = current?.key, let from = songs.firstIndex(where: { $0.key == key }),
              anchor != key, anchor == nil || songs.contains(where: { $0.key == anchor }) else { return false }
        let song = songs.remove(at: from)
        let destination = anchor.flatMap { next in songs.firstIndex(where: { $0.key == next }) } ?? songs.count
        songs.insert(song, at: destination)
        index = songs.firstIndex(where: { $0.key == currentKey }) ?? 0
        return true
    }
}
