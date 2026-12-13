import Foundation

public struct DownloadedPlaybackSnapshot: Decodable, Sendable {
    public let playback: PlaybackState
    public let queueId: UUID?
    public let occurrenceId: UUID?
    public var valid: Bool {
        !playback.partial && (playback.upcomingTrackIds?.count ?? 10001) <= 10000 &&
        (playback.upcomingTrackIds?.allSatisfy { $0 > 0 } ?? false) && ((queueId == nil) == (occurrenceId == nil))
    }
}

public struct DownloadedPlaybackReceipt: Codable, Sendable {
    public let id: String
    public let trackIds: [Int]
}
public struct DownloadedPlaybackRequest: Encodable, Sendable {
    public struct Expected: Encodable, Sendable {
        public let ownerDeviceId: String?
        public let ownerEpoch: Int
        public let queueRevision: Int
        public let currentTrackId: Int?
        public let intent: Int
        public let playId: Int
        public let playing: Bool
        init(_ state: PlaybackState) {
            ownerDeviceId = state.ownerDeviceId; ownerEpoch = state.ownerEpoch; queueRevision = state.queueRevision
            currentTrackId = state.currentTrackId; intent = state.intent; playId = state.playId; playing = state.playing
        }
        enum CodingKeys: String, CodingKey { case ownerDeviceId, ownerEpoch, queueRevision, currentTrackId, intent, playId, playing }
        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            if let ownerDeviceId { try values.encode(ownerDeviceId, forKey: .ownerDeviceId) } else { try values.encodeNil(forKey: .ownerDeviceId) }
            if let currentTrackId { try values.encode(currentTrackId, forKey: .currentTrackId) } else { try values.encodeNil(forKey: .currentTrackId) }
            try values.encode(ownerEpoch, forKey: .ownerEpoch); try values.encode(queueRevision, forKey: .queueRevision)
            try values.encode(intent, forKey: .intent); try values.encode(playId, forKey: .playId); try values.encode(playing, forKey: .playing)
        }
    }
    public let operationId: String
    public let deviceId: String
    public let deviceName: String
    public let expected: Expected
    public let ids: [Int]
    public let positionSeconds: Double
    public let durationSeconds: Double
    public let playing: Bool
    public let observed: String
    public let output: String
    public let collectionId: String
    public let queueId: String
    public let occurrenceId: String
    public let name: String
    public init(operation: UUID = UUID(), deviceId: String, deviceName: String, expected: PlaybackState,
                queue: DownloadedMusicQueue, position: Double, duration: Double, playing: Bool, output: String, observed: String? = nil) throws {
        let ids = Array(queue.songs.dropFirst(queue.index).map(\.id))
        guard !ids.isEmpty, ids.count <= 10000, position.isFinite, duration.isFinite, (0...86400).contains(position), (0...86400).contains(duration) else { throw APIError.invalidResponse }
        operationId = operation.uuidString.lowercased(); self.deviceId = deviceId; self.deviceName = String(deviceName.prefix(60))
        self.expected = Expected(expected); self.ids = ids; positionSeconds = position; durationSeconds = duration
        self.playing = playing; self.observed = observed ?? (playing ? "buffering" : "paused")
        guard ["playing", "paused", "buffering", "interrupted", "recovering", "failed", "needs-gesture"].contains(self.observed) else { throw APIError.invalidResponse }
        self.output = String(output.prefix(80)); collectionId = queue.collectionId; name = String(queue.item.name.prefix(120))
        queueId = queue.id.uuidString.lowercased(); occurrenceId = queue.occurrence.uuidString.lowercased()
    }
    public func validates(_ state: PlaybackState) -> Bool {
        state.downloadedPlaybackReceipt?.id == operationId && state.downloadedPlaybackReceipt?.trackIds == ids
            && state.ownerDeviceId == deviceId && state.currentTrackId == ids.first && state.playing == playing
    }
}
