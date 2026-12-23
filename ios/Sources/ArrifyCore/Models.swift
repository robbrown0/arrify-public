import Foundation

public struct Capabilities: Codable, Sendable {
    public let serverId: String
    public let features: [String]
    public var serverPublicKey: String?
}
public struct TokenPair: Codable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresIn: Int
    public let refreshExpiresIn: Int
    public let sessionId: String
}
public struct Credential: Codable, Sendable {
    public var refreshAttemptId: String?
    public var artworkAccount: String?
    public var endpoint: String
    public var homeEndpoint: String?
    public var serverPublicKey: String?
    public let serverId: String
    public let tokens: TokenPair
    public let accessExpires: Date
    public init(endpoint: String, serverId: String, tokens: TokenPair, now: Date = Date(), homeEndpoint: String? = nil, serverPublicKey: String? = nil) {
        self.endpoint = endpoint; self.serverId = serverId; self.tokens = tokens
        self.homeEndpoint = homeEndpoint; self.serverPublicKey = serverPublicKey
        accessExpires = now.addingTimeInterval(TimeInterval(tokens.expiresIn))
    }
}
public struct Track: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String
    public let artist: String
    public let album: String
    public let artwork: String?
    public var albumId: String?
    public var artistId: String?
    public var popularity: SongPopularity?
    public var releaseYear: Int?

    /// Keep the catalog title intact for matching, sharing and searching.
    public var playbackTitle: String {
        formattedPlaybackTitle(limit: nil)
    }

    private func formattedPlaybackTitle(limit: Int?) -> String {
        let fallback = limit.map { String(title.prefix($0)) } ?? title
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        guard let releaseYear, (1900...year).contains(releaseYear) else { return fallback }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return fallback }
        let existing = name.range(of: #"\([0-9]{4}\)$"#, options: .regularExpression)
        let suffix = existing.map { String(name[$0]) } ?? "(\(releaseYear))"
        let display = existing == nil ? name + " " + suffix : title
        guard let limit, display.count > limit else { return display }
        let base = existing.map { String(name[..<$0.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? name
        let room = limit - suffix.count - 1
        guard room >= 2, !base.isEmpty else { return fallback }
        return String(base.prefix(room - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "… " + suffix
    }

    /// Keep the Live Activity payload bounded without publishing a partial year.
    public var activityTitle: String {
        formattedPlaybackTitle(limit: 100)
    }
}
public struct ServerBranding: Codable, Equatable, Sendable {
    public let revision: String
    public let iconUrl: String
    public var valid: Bool {
        revision.count == 20 && revision.allSatisfy { "0123456789abcdef".contains($0) }
            && iconUrl == "/api/v1/branding/icon?v=" + revision
    }
}
public struct ArtworkBrandingReference: Codable, Sendable {
    public let branding: ServerBranding
    public init(branding: ServerBranding) { self.branding = branding }
}
public enum ArtworkResource: Sendable {
    case image(Data)
    case branding(ServerBranding)
    case deferred
}
public struct CatalogPage: Codable, Sendable {
    public var offset: Int?
    public var previousOffset: Int?
    public var popularityPending: Bool?
    public let total: Int?
    public let revision: String
    public let items: [Track]
    public let nextOffset: Int?
}
public struct CachedPlaybackReceipt: Codable, Sendable {
    public let id: String
    public let prefixIds: [Int]
    public let ownerEpoch: Int
    public let queueRevision: Int
    public let currentTrackId: Int
    public let intent: Int
    public let playId: Int
}
public struct PlaybackState: Codable, Sendable {
    public let partial: Bool
    public let currentTrackId: Int?
    public let positionSeconds: Double
    public let serverTime: Double
    public let queueRevision: Int
    public let ownerDeviceId: String?
    public var ownerActive: Bool?
    public let ownerEpoch: Int
    public let intent: Int
    public let playing: Bool
    public let observed: String
    public let seekTargetSeconds: Double
    public let seekIntent: Int
    public let playId: Int
    public var upcomingTrackIds: [Int]?
    public var shuffle: Bool?
    public var repeatMode: String?
    public var queueControlsAvailable: Bool?
    public var context: PlaybackContext?
    public var durationSeconds: Double?
    public var output: String?
    public var lastTransitionId: String?
    public var cachedPlaybackReceipt: CachedPlaybackReceipt?
    public var downloadedPlaybackReceipt: DownloadedPlaybackReceipt?

    /// Local playback intent does not consume a queue entry or invent a server
    /// revision. The existing fenced owner heartbeat reconciles it afterwards.
    public func withLocalPlayback(playing: Bool) -> Self {
        Self(partial: partial, currentTrackId: currentTrackId, positionSeconds: positionSeconds,
             serverTime: serverTime, queueRevision: queueRevision, ownerDeviceId: ownerDeviceId,
             ownerActive: ownerActive, ownerEpoch: ownerEpoch, intent: intent, playing: playing,
             observed: playing ? "buffering" : "paused", seekTargetSeconds: seekTargetSeconds,
             seekIntent: seekIntent, playId: playId, upcomingTrackIds: upcomingTrackIds,
             shuffle: shuffle, repeatMode: repeatMode, queueControlsAvailable: queueControlsAvailable,
             context: context, durationSeconds: durationSeconds, output: output,
             lastTransitionId: lastTransitionId)
    }

    /// A merged heartbeat may retain partial=true despite complete local queue
    /// context. Store that bounded context paused, never a network capability.
    public func localResumeCheckpoint(position: Double) -> Self? {
        guard ownerDeviceId != nil, currentTrackId != nil, upcomingTrackIds != nil,
              position.isFinite, position >= 0 else { return nil }
        return Self(partial: false, currentTrackId: currentTrackId, positionSeconds: position,
            serverTime: serverTime, queueRevision: queueRevision, ownerDeviceId: ownerDeviceId,
            ownerActive: ownerActive, ownerEpoch: ownerEpoch, intent: intent, playing: false,
            observed: "paused", seekTargetSeconds: position, seekIntent: seekIntent, playId: playId,
            upcomingTrackIds: Array((upcomingTrackIds ?? []).prefix(63)), shuffle: shuffle,
            repeatMode: repeatMode, queueControlsAvailable: queueControlsAvailable,
            context: context, durationSeconds: durationSeconds, output: nil,
            lastTransitionId: lastTransitionId)
    }

    /// Predict only a known successor; no new rotation choices are made offline.
    public func advancingCached(to next: Int, automatic: Bool = true) -> Self? {
        guard playing, (!automatic || repeatMode != "one"), upcomingTrackIds?.first == next else { return nil }
        return Self(partial: false, currentTrackId: next, positionSeconds: 0,
                    serverTime: serverTime, queueRevision: queueRevision + 1,
                    ownerDeviceId: ownerDeviceId, ownerActive: ownerActive, ownerEpoch: ownerEpoch,
                    intent: intent + 1, playing: true, observed: "playing",
                    seekTargetSeconds: 0, seekIntent: seekIntent + 1, playId: playId + 1,
                    upcomingTrackIds: Array((upcomingTrackIds ?? []).dropFirst()),
                    shuffle: shuffle, repeatMode: repeatMode, queueControlsAvailable: queueControlsAvailable,
                    context: context, durationSeconds: nil, output: output)
    }

    /// Selecting readable local bytes changes the same owner queue exactly once.
    /// This is a prediction until the immutable selection receipt is accepted.
    public func selectingCached(_ command: PlaybackCommand) -> Self? {
        guard command.action == "play", let prefix = command.cachedPrefixIds, !prefix.isEmpty,
              command.cachedTransitionId != nil, command.ownerEpoch == ownerEpoch,
              command.expectedRevision == queueRevision, command.expectedIntent == intent,
              command.expectedPlayId == playId, command.expectedCurrent == currentTrackId else { return nil }
        let source = command.source
        let continuous = source?.kind == "channels" || source?.kind.hasPrefix("radio-") == true
        let newContext = source.map { PlaybackContext(kind: $0.kind, name: context?.matches($0) == true ? context!.name : "Music", id: $0.id) }
        return Self(partial: false, currentTrackId: prefix[0], positionSeconds: 0,
                    serverTime: serverTime, queueRevision: queueRevision + 1,
                    ownerDeviceId: ownerDeviceId, ownerActive: ownerActive, ownerEpoch: ownerEpoch,
                    intent: intent + 1, playing: true, observed: "buffering",
                    seekTargetSeconds: 0, seekIntent: seekIntent + 1, playId: playId + 1,
                    upcomingTrackIds: Array(prefix.dropFirst()), shuffle: continuous ? false : command.shuffle ?? false,
                    repeatMode: continuous ? "off" : repeatMode, queueControlsAvailable: !continuous,
                    context: newContext, durationSeconds: nil, output: output,
                    lastTransitionId: command.cachedTransitionId)
    }

    public func applyingPendingTransitions(_ commands: [PlaybackCommand]) -> Self? {
        var projected = self
        for command in commands {
            if command.action == "play" {
                guard let selected = projected.selectingCached(command) else { return nil }
                projected = selected; continue
            }
            guard command.action == "next", command.ownerEpoch == projected.ownerEpoch,
                  command.expectedRevision == projected.queueRevision,
                  command.expectedCurrent == projected.currentTrackId,
                  let next = command.expectedNext,
                  let after = projected.advancingCached(to: next, automatic: command.automatic ?? true) else { return nil }
            projected = after
        }
        return projected
    }

    /// A full authenticated read may confirm an already audible transition, or
    /// a newer same-owner Play. A state behind ANY pending local skip is unsafe.
    public func confirmsCachedPlayback(_ projected: Self, deviceId: String, transitionId: String?) -> Bool {
        guard !partial, !projected.partial, playing, projected.playing,
              ownerDeviceId == deviceId, projected.ownerDeviceId == deviceId,
              ownerEpoch == projected.ownerEpoch, currentTrackId != nil,
              projected.currentTrackId != nil, queueRevision >= projected.queueRevision,
              intent >= projected.intent else { return false }
        if playId == projected.playId {
            // An optimistic Next and a concurrent Play can predict identical
            // counters and song IDs. Only its exact receipt proves this occurrence.
            guard let transitionId, !transitionId.isEmpty else { return false }
            return currentTrackId == projected.currentTrackId && lastTransitionId == transitionId
        }
        return playId > projected.playId && queueRevision > projected.queueRevision && intent > projected.intent
    }

    public static func merging(_ update: Self, into current: Self?) -> Self {
        guard let current else { return update }
        guard update.ownerEpoch >= current.ownerEpoch, update.queueRevision >= current.queueRevision else { return current }
        guard update.intent >= current.intent, update.serverTime >= current.serverTime else { return current }
        var merged = update
        if update.partial {
            merged.context = update.context ?? current.context
            merged.shuffle = update.shuffle ?? current.shuffle
            merged.repeatMode = update.repeatMode ?? current.repeatMode
            merged.queueControlsAvailable = update.queueControlsAvailable ?? current.queueControlsAvailable
        }
        if update.partial, update.currentTrackId == current.currentTrackId,
           update.ownerEpoch == current.ownerEpoch { merged.upcomingTrackIds = current.upcomingTrackIds }
        return merged
    }
}
public struct PlaybackCommand: Codable, Sendable {
    public var action: String
    public var deviceId: String
    public var deviceName: String?
    public var expectedRevision: Int?
    public var ownerEpoch: Int?
    public var ids: [Int]?
    public var source: LibrarySource?
    public var trackId: Int?
    public var shuffle: Bool?
    public var mode: String?
    public var expectedCurrent: Int?
    public var expectedNext: Int?
    public var transitionId: String?
    public var cachedTransitionId: String?
    public var cachedPrefixIds: [Int]?
    public var cachedHistoryIds: [Int]?
    public var expectedIntent: Int?
    public var expectedPlayId: Int?
    public var expectedCurrentEmpty: Bool?
    public var automatic: Bool?
    public var takeoverIfInactive: Bool?
    public var position: Double?
    public var duration: Double?
    public var intent: Int?
    public var reportSeq: Int?
    public var observed: String?
    public var profile: String?
    public var quality: String?
    public var output: String?
    public var playing: Bool?
    public var index: Int?
    public var from: Int?
    public var to: Int?
    public var buffer: BufferReport?
    public init(action: String, deviceId: String) { self.action = action; self.deviceId = deviceId }
}
public struct MediaItem: Codable, Sendable {
    public var track: Track?
    public let trackId: Int
    public let sourceRevision: String?
    public let profile: String
    // Strings deliberately tolerate new server states.
    public let state: String
    public let url: String?
    public let urlExpires: Int?
    public let sizeBytes: Int?
    public let mimeType: String?
    public var durationSeconds: Double? = nil
    public var legacySourceRevision: String? = nil

    /// Completed local bytes never require a persisted streaming capability.
    public func localCacheMetadata() -> Self {
        let localTrack = track.map {
            Track(id: $0.id, title: $0.title, artist: $0.artist, album: $0.album,
                  artwork: nil, releaseYear: $0.releaseYear)
        }
        return Self(track: localTrack, trackId: trackId, sourceRevision: sourceRevision,
                    profile: profile, state: "ready", url: nil, urlExpires: nil,
                    sizeBytes: sizeBytes, mimeType: mimeType, durationSeconds: durationSeconds,
                    legacySourceRevision: legacySourceRevision)
    }
}
public struct Manifest: Codable, Sendable {
    public let ownerEpoch: Int
    public let queueRevision: Int
    public let items: [MediaItem]
    public let retryAfterSeconds: Int
    public var windowCount: Int? = nil
    public var queueTrackIds: [Int]? = nil
}
public enum APIError: Error, LocalizedError, Sendable {
    case invalidEndpoint, serverChanged, unsupportedServer, signInRequired, invalidResponse
    case retryDeferred(until: Date)
    case rejected(status: Int, code: String, message: String)
    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Enter a secure HTTPS server address."
        case .serverChanged: "This address identifies a different server. Sign in explicitly to enroll it."
        case .unsupportedServer: "This server needs the native playback update."
        case .signInRequired: "Please sign in again."
        case .invalidResponse: "The server returned an unexpected response."
        case .retryDeferred: "Reconnecting to your server…"
        case let .rejected(_, _, message): message
        }
    }
}
public struct Endpoint: Sendable {
    public let url: URL
    public init(_ text: String) throws {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else { throw APIError.invalidEndpoint }
        self.url = url
    }
    public func mediaURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/api/v1/stream/"), let candidate = URL(string: path, relativeTo: url)?.absoluteURL,
              candidate.scheme == url.scheme, candidate.host == url.host, candidate.port == url.port,
              candidate.user == nil, candidate.password == nil, candidate.fragment == nil,
              candidate.standardized.path.hasPrefix("/api/v1/stream/") else { throw APIError.invalidEndpoint }
        return candidate
    }
    public func audiobookURL(_ path: String) throws -> URL {
        guard path.range(of: "^/api/v1/audiobooks/stream/[A-Za-z0-9_-]{43}/[0-9]{1,4}$", options:.regularExpression) != nil,
              let candidate = URL(string:path, relativeTo:url)?.absoluteURL,
              candidate.host == url.host, candidate.scheme == url.scheme, candidate.port == url.port else { throw APIError.invalidEndpoint }
        return candidate
    }
    public func musicDownloadURL(_ path: String, trackId: Int) throws -> URL {
        guard trackId > 0, let parts = URLComponents(string: path), parts.scheme == nil, parts.host == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/api/v1/native/music-downloads/audio/\(trackId)",
              let query = parts.queryItems, query.count == 1, query[0].name == "download_grant",
              let token = query[0].value, token.utf8.count <= 1800,
              token.range(of: "^[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              let candidate = URL(string: path, relativeTo: url)?.absoluteURL,
              candidate.scheme == url.scheme, candidate.host == url.host, candidate.port == url.port else { throw APIError.invalidEndpoint }
        return candidate
    }
}

public struct PlaybackContext: Codable, Sendable {
    public let kind: String
    public let name: String
    public let id: String?
    public func matches(_ source: LibrarySource) -> Bool { kind == source.kind && id == source.id }
}
public struct QueueEntry: Codable, Identifiable, Sendable {
    public let index: Int
    public let track: Track
    public var id: Int { index }
}
public struct QueuePage: Codable, Sendable {
    public let revision: Int
    public let total: Int
    public let items: [QueueEntry]
    public let nextOffset: Int?
}
public struct BufferEntry: Codable, Sendable, Identifiable {
    public let id: Int
    public var loadedBytes: Int
    public var totalBytes: Int
    public var state: String
    public init(id: Int, loadedBytes: Int, totalBytes: Int, state: String) {
        self.id = id; self.loadedBytes = loadedBytes; self.totalBytes = totalBytes; self.state = state
    }
}
public struct BufferReport: Codable, Sendable {
    public let state = "active"
    public let storage = "disk"
    public let workerVersion = "ios-cache-v2"
    public var limitBytes: Int
    /// Includes installed files retained while a smaller/Off budget takes effect.
    public var residentBytes: Int
    public var items: [BufferEntry]
    public var playerSeconds: Int
    public let sampleAgeSeconds = 0
    public init(items: [BufferEntry], playerSeconds: Int, limitBytes: Int = 512 * 1024 * 1024, residentBytes: Int? = nil) {
        self.items = Array(items.prefix(64)); self.playerSeconds = playerSeconds
        self.limitBytes = limitBytes
        self.residentBytes = residentBytes ?? self.items.reduce(0) { $0 + $1.loadedBytes }
    }
}

/// URLSession uses NSURLErrorCancelled, while Swift tasks use CancellationError.
public enum RequestCancellation {
    public static func matches(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let value = error as NSError
        return value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled
    }
}

public struct SongPopularity: Codable, Equatable, Sendable {
    public let doubloons: Int
    public let rising: Bool?
    public let evidence: [PopularityEvidence]?
}
public struct PopularityEvidence: Codable, Equatable, Sendable {
    public let source: String?
    public let url: String?
}
