@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer

/// Tie system metadata and commands to the player that actually owns audio.
/// Creating/publishing this session never activates, pauses or seeks the player.
@MainActor final class PlayerSystemSession {
    let session: MPNowPlayingSession
    private var requesting=false
    private var generation=UUID()
    init(player: AVPlayer) {
        session=MPNowPlayingSession(players:[player])
        session.automaticallyPublishesNowPlayingInfo=false
    }
    var commands: MPRemoteCommandCenter { session.remoteCommandCenter }
    var info: [String:Any]? { session.nowPlayingInfoCenter.nowPlayingInfo }
    func replacePlayer(_ player: AVPlayer) {
        guard !session.players.contains(where: { $0 === player }) else { return }
        generation=UUID(); requesting=false
        let previous=session.players
        session.addPlayer(player)
        for old in previous { session.removePlayer(old) }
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
