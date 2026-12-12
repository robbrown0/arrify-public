import Foundation

/// Durable metadata deliberately contains no transfer capability or credentials.
public struct DownloadedSong: Codable, Equatable, Sendable, Identifiable {
    public let track: Track
    public let sourceRevision: String
    public let sizeBytes: Int64
    public let mimeType: String
    public let durationSeconds: Double?
    public init(track: Track, sourceRevision: String, sizeBytes: Int64, mimeType: String, durationSeconds: Double? = nil) {
        self.track = track; self.sourceRevision = sourceRevision; self.sizeBytes = sizeBytes
        self.mimeType = mimeType; self.durationSeconds = durationSeconds
    }
    public var id: Int { track.id }
    public var key: String { String(id) + "-" + sourceRevision }
    public var media: MediaItem {
        MediaItem(track: track, trackId: id, sourceRevision: sourceRevision, profile: "original", state: "ready",
                  url: nil, urlExpires: nil, sizeBytes: Int(sizeBytes), mimeType: mimeType, durationSeconds: durationSeconds)
    }
    public var valid: Bool {
        id > 0 && sourceRevision.count == 64 && sourceRevision.allSatisfy { "0123456789abcdef".contains($0) }
            && sizeBytes > 0 && sizeBytes <= 8 * 1024 * 1024 * 1024
            && !mimeType.isEmpty && mimeType.utf8.count <= 100
            && (durationSeconds == nil || (durationSeconds!.isFinite && durationSeconds! > 0 && durationSeconds! <= 86400))
    }
    public var fileExtension: String {
        switch mimeType {
        case "audio/mpeg": "mp3"
        case "audio/flac", "audio/x-flac": "flac"
        case "audio/wav", "audio/x-wav": "wav"
        case "audio/aiff": "aif"
        case "audio/aac": "aac"
        case "audio/ogg": "ogg"
        default: "m4a"
        }
    }
}

public struct MusicDownloadAsset: Decodable, Sendable {
    public let trackId: Int
    public let track: Track
    public let sourceRevision: String
    public let sizeBytes: Int64
    public let mimeType: String
    public let durationSeconds: Double?
    public let url: String
    public let urlExpires: Double
    public var song: DownloadedSong {
        DownloadedSong(track: track, sourceRevision: sourceRevision, sizeBytes: sizeBytes, mimeType: mimeType, durationSeconds: durationSeconds)
    }
}
public struct MusicDownloadPage: Decodable, Sendable {
    public let item: LibraryEntry
    public let revision: String
    public let total: Int
    public let items: [MusicDownloadAsset]
    public let nextOffset: Int?
    public func validate(offset: Int, now: Date = Date()) throws {
        guard offset >= 0, total > 0, total <= 10000, offset < total,
              !items.isEmpty, items.count <= 24, offset + items.count <= total,
              Set(items.map(\.trackId)).count == items.count,
              revision.count == 32, revision.allSatisfy({ "0123456789abcdef".contains($0) }),
              nextOffset == (offset + items.count < total ? offset + items.count : nil) else { throw APIError.invalidResponse }
        for asset in items {
            guard asset.trackId == asset.track.id, asset.song.valid,
                  asset.urlExpires.isFinite, asset.urlExpires > now.timeIntervalSince1970 + 15,
                  asset.urlExpires <= now.timeIntervalSince1970 + 3700 else { throw APIError.invalidResponse }
            _ = try Endpoint("https://validation.invalid").musicDownloadURL(asset.url, trackId: asset.trackId)
        }
    }
}

/// Immutable selection downloaded with explicit user intent. Completion lives
/// in one receipt per song, so progress never rewrites this complete snapshot.
public struct MusicDownloadCollection: Codable, Identifiable, Sendable {
    public let id: String
    public let source: LibrarySource
    public let item: LibraryEntry
    public let revision: String
    public let songs: [DownloadedSong]
    public let savedAt: Date
    public var userPaused: Bool?
    public init(id: String, source: LibrarySource, item: LibraryEntry, revision: String, songs: [DownloadedSong], savedAt: Date = Date(), userPaused: Bool = false) {
        self.id = id; self.source = source; self.item = item; self.revision = revision; self.songs = songs; self.savedAt = savedAt
        self.userPaused = userPaused
    }
}
