import Foundation

/// A link contains a server identity and a preview token, never a credential or
/// a media grant. Resolve it through the currently signed-in API client only.
public struct SongShareLink: Equatable, Sendable {
    public let serverId: String
    public let token: String
    public init?(url: URL) {
        guard url.absoluteString.utf8.count <= 512,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        let fields: [Substring]
        if parts.scheme == "https", parts.host != nil {
            let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            guard path.count == 4, path[0].isEmpty, path[1] == "s" else { return nil }
            fields = Array(path.suffix(2))
        } else if parts.scheme == "arrify", parts.host == "song", parts.port == nil {
            let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            guard path.count == 3, path[0].isEmpty else { return nil }
            fields = Array(path.suffix(2))
        } else { return nil }
        let server = String(fields[0]), value = String(fields[1])
        guard server.utf8.count == 32, server.allSatisfy({ "0123456789abcdef".contains($0) }),
              value.utf8.count == 43, value.allSatisfy({ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".contains($0) }) else { return nil }
        serverId = server; token = value
    }
}

public struct SongShare: Decodable, Sendable {
    public let url: URL
    public let title: String
    public let artist: String
    public var previewTitle: String { artist.isEmpty ? title : title + " — " + artist }
}

public struct SharedSong: Decodable, Sendable { public let track: Track }
