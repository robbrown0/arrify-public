import Foundation

public struct LibrarySource: Codable, Hashable, Sendable {
    public let kind: String
    public let id: String
    public init(kind: String, id: String) { self.kind = kind; self.id = id }
}
public struct LibraryEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: String
    public let name: String
    public let subtitle: String
    public let section: String
    public let artwork: String?
    public let carplayArtwork: String?
    public let trackCount: Int
    public var editable: Bool?
    public var editRevision: String?
    public var visibility: String?
    public init(id: String, kind: String, name: String, subtitle: String = "", section: String = "", artwork: String? = nil, carplayArtwork: String? = nil, trackCount: Int = 0, editable: Bool? = nil, editRevision: String? = nil, visibility: String? = nil) {
        self.id = id; self.kind = kind; self.name = name; self.subtitle = subtitle
        self.section = section; self.artwork = artwork; self.carplayArtwork = carplayArtwork; self.trackCount = trackCount
        self.editable = editable; self.editRevision = editRevision; self.visibility = visibility
    }
    public var source: LibrarySource { LibrarySource(kind: kind, id: id) }
    public var identity: String { kind + ":" + id }
}

/// Edits address unique playlist song identities, never partial-page offsets.
public enum PlaylistEdit: Sendable {
    case details(name: String, shared: Bool)
    case remove(Int)
    case moveBefore(track: Int, anchor: Int)
    case moveAfter(track: Int, anchor: Int)
    case moveToEnd(Int)
    case delete
}
public struct PlaylistEditRequest: Encodable, Sendable {
    public let id: Int
    public let expectedEditRevision: String
    public let edit: PlaylistEdit
    public init(id: Int, revision: String, edit: PlaylistEdit) {
        self.id = id; expectedEditRevision = revision; self.edit = edit
    }
    enum CodingKeys: String, CodingKey {
        case id, expectedEditRevision, name, visibility, removeTrackId, moveTrackId, beforeTrackId, afterTrackId, moveToEnd, delete
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(expectedEditRevision, forKey: .expectedEditRevision)
        switch edit {
        case .details(let name, let shared):
            try values.encode(name, forKey: .name); try values.encode(shared ? "shared" : "private", forKey: .visibility)
        case .remove(let id): try values.encode(id, forKey: .removeTrackId)
        case .moveBefore(let track, let anchor):
            try values.encode(track, forKey: .moveTrackId); try values.encode(anchor, forKey: .beforeTrackId)
        case .moveAfter(let track, let anchor):
            try values.encode(track, forKey: .moveTrackId); try values.encode(anchor, forKey: .afterTrackId)
        case .moveToEnd(let id):
            try values.encode(id, forKey: .moveTrackId); try values.encode(true, forKey: .moveToEnd)
        case .delete: try values.encode(true, forKey: .delete)
        }
    }
}
public struct MoodGroup: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let color: String
    public let slugs: [String]
}
public struct LibraryOverview: Codable, Sendable {
    public let items: [LibraryEntry]
    public let moods: [MoodGroup]
    public let homeAlbums: [LibraryEntry]?
    public let recentTracks: [Track]?
    public let tracks: Int
    public let albums: Int
    public let artists: Int
}
public struct EntityPage: Codable, Sendable {
    public var offset: Int?
    public var previousOffset: Int?
    public let items: [LibraryEntry]
    public let revision: String
    public let total: Int
    public let nextOffset: Int?
}
public struct LibraryDetail: Codable, Sendable {
    public var offset: Int?
    public var previousOffset: Int?
    public var popularityPending: Bool?
    public let item: LibraryEntry
    public let items: [Track]
    public let revision: String
    public let total: Int
    public let nextOffset: Int?
}

public struct FavoriteSongs: Codable, Sendable { public let trackIds: [Int] }

public struct OriginalAlbum: Decodable, Sendable {
    public struct Album: Decodable, Sendable { public let title: String?; public let name: String?; public let artist: String? }
    public struct Song: Decodable, Sendable { public let title: String; public let artist: String; public let localTrackId: Int? }
    public let album: Album
    public let items: [Song]
}
