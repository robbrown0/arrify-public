import Foundation

public enum SiriContentKind: String, Codable, CaseIterable, Sendable {
    case song, artist, album, playlist, collection, channel, audiobook
    public var label: String {
        switch self {
        case .song: "Song"
        case .artist: "Artist"
        case .album: "Album"
        case .playlist, .collection: "Playlist"
        case .channel: "Channel"
        case .audiobook: "Audiobook"
        }
    }
    public var sourceKind: String? {
        switch self {
        case .artist: "artists"
        case .album: "albums"
        case .playlist: "playlists"
        case .collection: "collections"
        case .channel: "channels"
        default: nil
        }
    }
}

/// Persistent Siri identifiers contain a one-way account scope and content ID,
/// never a URL, title, credential, playback lease or device ownership token.
public struct SiriContentReference: Hashable, Sendable, Identifiable {
    private struct Identity: Codable { let version: Int; let scope: String; let kind: SiriContentKind; let content: String }
    public let scope: String
    public let kind: SiriContentKind
    public let contentId: String
    public let title: String
    public let subtitle: String
    public init?(scope: String, kind: SiriContentKind, contentId: String, title: String, subtitle: String = "") {
        guard scope.count == 64, scope.allSatisfy({ "0123456789abcdef".contains($0) }),
              !contentId.isEmpty, contentId.utf8.count <= 256,
              !contentId.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !title.isEmpty, title.utf8.count <= 1000, subtitle.utf8.count <= 1000 else { return nil }
        if kind == .song {
            guard let id = Int(contentId), id > 0, id < 9_007_199_254_740_992, String(id) == contentId else { return nil }
        }
        if kind == .audiobook {
            guard contentId.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return nil }
        }
        self.scope = scope; self.kind = kind; self.contentId = contentId; self.title = title; self.subtitle = subtitle
    }
    public var id: String {
        let value = Identity(version: 1, scope: scope, kind: kind, content: contentId)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let bytes = try! encoder.encode(value)
        return "arrify-v1." + bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public init?(identifier: String, expectedScope: String) {
        guard identifier.hasPrefix("arrify-v1."), identifier.utf8.count <= 1200 else { return nil }
        let payload = String(identifier.dropFirst(10)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: payload + String(repeating: "=", count: (4 - payload.count % 4) % 4)),
              let value = try? JSONDecoder().decode(Identity.self, from: bytes), value.version == 1,
              value.scope == expectedScope else { return nil }
        self.init(scope: value.scope, kind: value.kind, contentId: value.content, title: value.kind.label)
    }
    public var source: LibrarySource? { kind.sourceKind.map { LibrarySource(kind: $0, id: contentId) } }
    public var detail: String { subtitle.isEmpty ? kind.label : kind.label + " · " + subtitle }
}

public struct SiriContentSearch: Sendable {
    public let text: String
    public let kind: SiriContentKind?
    public var serverQuery: String { text.split(whereSeparator: \.isWhitespace).filter { $0.lowercased() != "by" }.joined(separator: " ") }
    public init(_ input: String) {
        let trimmed = String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        let pieces = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let label = pieces.first.map { String($0).lowercased() } ?? ""
        let selected = label == "book" ? SiriContentKind.audiobook : SiriContentKind(rawValue: label)
        kind = pieces.count == 2 ? selected : nil
        text = kind != nil ? String(pieces[1]) : trimmed
    }
    public func rank(_ candidates: [SiriContentReference]) -> [SiriContentReference] {
        let query = Self.normalized(text)
        let words = query.split(whereSeparator: \.isWhitespace).filter { $0 != "by" }
        var unique: [String: SiriContentReference] = [:]
        for candidate in candidates where kind == nil || candidate.kind == kind || (kind == .playlist && candidate.kind == .collection) {
            let title = Self.normalized(candidate.title), detail = Self.normalized(candidate.subtitle)
            let searchable = title + " " + detail
            guard query.isEmpty || title.contains(query) || words.allSatisfy({ searchable.contains($0) }) else { continue }
            if unique[candidate.id] == nil { unique[candidate.id] = candidate }
        }
        return Array(unique.values.sorted {
            let left = Self.normalized($0.title), right = Self.normalized($1.title)
            let leftScore = left == query ? 0 : left.hasPrefix(query) ? 1 : 2
            let rightScore = right == query ? 0 : right.hasPrefix(query) ? 1 : 2
            if leftScore != rightScore { return leftScore < rightScore }
            if left != right { return left < right }
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.id < $1.id
        }.prefix(20))
    }
    private static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
