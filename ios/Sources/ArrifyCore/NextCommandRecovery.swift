import Foundation

public extension PlaybackCommand {
    /// Only a definitive rejection can reach this check. A fresh appended tail
    /// may rebase one Next; changed playback or an edited prefix cannot.
    func rebasingRejectedNext(from before: PlaybackState, to fresh: PlaybackState) -> Self? {
        guard action == "next", let transitionId, !transitionId.isEmpty,
              !fresh.partial,
              expectedRevision == before.queueRevision, ownerEpoch == before.ownerEpoch,
              expectedCurrent == before.currentTrackId, let expectedNext,
              let prefix = before.upcomingTrackIds, prefix.first == expectedNext,
              fresh.upcomingTrackIds?.starts(with: prefix) == true,
              fresh.queueRevision > before.queueRevision, fresh.serverTime >= before.serverTime,
              before.ownerDeviceId != nil, fresh.ownerDeviceId == before.ownerDeviceId,
              fresh.ownerEpoch == before.ownerEpoch, fresh.currentTrackId == before.currentTrackId,
              fresh.intent == before.intent, fresh.playId == before.playId,
              fresh.seekIntent == before.seekIntent, fresh.seekTargetSeconds == before.seekTargetSeconds,
              fresh.playing == before.playing, fresh.shuffle == before.shuffle,
              fresh.repeatMode == before.repeatMode, fresh.queueControlsAvailable == before.queueControlsAvailable,
              fresh.context?.kind == before.context?.kind, fresh.context?.id == before.context?.id,
              fresh.lastTransitionId == before.lastTransitionId else { return nil }
        var result = self
        result.expectedRevision = fresh.queueRevision
        return result
    }
}
