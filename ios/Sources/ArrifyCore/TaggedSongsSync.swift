import Foundation

/// Recognition metadata only. Recordings and pending Shazam signatures never
/// enter this API. Unix seconds keep the wire contract independent of Codable.
public struct AccountTaggedSong: Codable, Equatable, Sendable {
    public let shazamId: String
    public let title: String
    public let artist: String
    public let artworkUrl: URL?
    public let appleMusicUrl: URL?
    public let shazamUrl: URL?
    public let discoveredAt: Double
    public init(shazamId: String, title: String, artist: String, artworkUrl: URL?, appleMusicUrl: URL?, shazamUrl: URL?, discoveredAt: Double) {
        self.shazamId = shazamId; self.title = title; self.artist = artist
        self.artworkUrl = artworkUrl; self.appleMusicUrl = appleMusicUrl; self.shazamUrl = shazamUrl; self.discoveredAt = discoveredAt
    }
}

public struct TaggedSongMutation: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID { operationId }
    public let operationId: UUID
    public let sequence: Int
    public let kind: String
    public let shazamId: String
    public let song: AccountTaggedSong?
    public init(operationId: UUID = UUID(), sequence: Int, kind: String, shazamId: String, song: AccountTaggedSong?) {
        self.operationId = operationId; self.sequence = sequence; self.kind = kind; self.shazamId = shazamId; self.song = song
    }
}

public struct AccountTaggedSongsPage: Codable, Sendable {
    public let revision: Int
    public let entries: [AccountTaggedSong]
    public let nextOffset: Int?
    public init(revision: Int, entries: [AccountTaggedSong], nextOffset: Int?) {
        self.revision = revision; self.entries = entries; self.nextOffset = nextOffset
    }
}
public struct TaggedSongsAcknowledgement: Codable, Sendable {
    public let acknowledged: [UUID]
    public init(acknowledged: [UUID]) { self.acknowledged = acknowledged }
}
