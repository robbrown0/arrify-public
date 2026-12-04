import Foundation

/// Extends the existing local-first transition journal using an exact manifest
/// snapshot. Revision arithmetic alone is insufficient: every projected revision
/// must have been witnessed as a local Next from this ordered window.
public struct AuthorizedQueueWindow: Sendable {
    private let owner: String
    private let epoch: Int
    private let revision: Int
    private let ids: [Int]
    private var witnessedRevision: Int
    public init?(manifest: Manifest, state: PlaybackState) {
        guard !state.partial, let owner = state.ownerDeviceId, let current = state.currentTrackId,
              manifest.ownerEpoch == state.ownerEpoch, manifest.queueRevision == state.queueRevision,
              let ids = manifest.queueTrackIds, !ids.isEmpty, ids.count <= 64, ids.first == current,
              let upcoming = state.upcomingTrackIds,
              Array(ids.dropFirst().prefix(3)) == Array(upcoming.prefix(3)),
              ids.allSatisfy({ id in manifest.items.contains { $0.trackId == id } }) else { return nil }
        self.owner = owner; epoch = state.ownerEpoch; revision = state.queueRevision
        self.ids = ids; witnessedRevision = revision
    }
    public func expanding(_ state: PlaybackState) -> PlaybackState? {
        let offset = state.queueRevision - revision
        guard state.ownerDeviceId == owner, state.ownerEpoch == epoch,
              state.queueRevision <= witnessedRevision, offset >= 0, offset < ids.count,
              state.currentTrackId == ids[offset], let upcoming = state.upcomingTrackIds else { return nil }
        let tail = Array(ids.dropFirst(offset + 1))
        guard Array(tail.prefix(3)) == Array(upcoming.prefix(3)) else { return nil }
        var result = state; result.upcomingTrackIds = tail; return result
    }
    public mutating func witnessedNext(from before: PlaybackState, to after: PlaybackState) {
        guard let known = expanding(before), known.upcomingTrackIds?.first == after.currentTrackId,
              before.queueRevision == witnessedRevision, after.queueRevision == witnessedRevision + 1,
              after.ownerEpoch == epoch, after.ownerDeviceId == owner else { return }
        witnessedRevision = after.queueRevision
    }
}
