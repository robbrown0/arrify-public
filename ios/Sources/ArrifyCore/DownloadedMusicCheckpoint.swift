import Foundation

public struct DownloadedMusicCheckpoint: Sendable {
    public let queue: DownloadedMusicQueue
    public let position: Double
    public init?(queue: DownloadedMusicQueue, position: Double) {
        guard queue.valid, position.isFinite, position >= 0, position <= 86400 else { return nil }
        var paused = queue; paused.setPlaying(false)
        self.queue = paused; self.position = position
    }
    private init(validatedQueue: DownloadedMusicQueue, position: Double) {
        self.queue = validatedQueue; self.position = position
    }
    public func movingCursor(to position: Double) -> Self? {
        guard position.isFinite, position >= 0, position <= 86400 else { return nil }
        return Self(validatedQueue: queue, position: position)
    }
}
