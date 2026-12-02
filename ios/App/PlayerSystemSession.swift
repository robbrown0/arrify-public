@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer

/// Tie system metadata and commands to the player that actually owns audio.
/// Creating/publishing this session never activates, pauses or seeks the player.
@MainActor final class PlayerSystemSession {
    private(set) var session: MPNowPlayingSession
    private var requesting=false
    private var generation=UUID()
    init(player: AVPlayer) {
        session=MPNowPlayingSession(players:[player])
        session.automaticallyPublishesNowPlayingInfo=false
    }
    var commands: MPRemoteCommandCenter { session.remoteCommandCenter }
    var info: [String:Any]? { session.nowPlayingInfoCenter.nowPlayingInfo }
    @discardableResult func replacePlayer(_ player: AVPlayer) -> Bool {
        guard !session.players.contains(where: { $0 === player }) else { return false }
        generation=UUID(); requesting=false
        let metadata=info
        session.nowPlayingInfoCenter.nowPlayingInfo=nil
        // Removing a player from a manually published session can throw a KVO
        // exception on supported systems. Retire this owned center and create a
        // session for the new player; the caller reinstalls its existing handlers.
        let old=commands
        let retired: [MPRemoteCommand] = [old.playCommand,old.pauseCommand,
            old.togglePlayPauseCommand,old.skipBackwardCommand,old.skipForwardCommand,
            old.changePlaybackPositionCommand,old.changePlaybackRateCommand,
            old.nextTrackCommand,old.previousTrackCommand]
        for command in retired { command.isEnabled=false; command.removeTarget(nil) }
        session=MPNowPlayingSession(players:[player])
        session.automaticallyPublishesNowPlayingInfo=false
        session.nowPlayingInfoCenter.nowPlayingInfo=metadata
        return true
    }
    func publish(_ info: [String:Any], playing: Bool) {
        session.nowPlayingInfoCenter.nowPlayingInfo=info
        guard playing, !session.isActive, !requesting else { return }
        requesting=true
        let token=generation
        session.becomeActiveIfPossible { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation==token else { return }
                self.requesting=false
            }
        }
    }
    func clear() {
        generation=UUID(); requesting=false
        session.nowPlayingInfoCenter.nowPlayingInfo=nil
    }
}
