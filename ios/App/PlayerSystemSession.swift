@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer

/// Tie system metadata and commands to the player that actually owns audio.
/// Creating/publishing this session never activates, pauses or seeks the player.
@MainActor final class PlayerSystemSession: NSObject, MPNowPlayingSessionDelegate {
    private(set) var session: MPNowPlayingSession
    private var requesting=false
    private var eligibilityChangedWhileRequesting=false
    private var generation=UUID()
    private var latestInfo: [String:Any]?
    private var publishedAt: TimeInterval=0
    private var playing=false
    private let now: @MainActor () -> TimeInterval
    private let canActivate: @MainActor (MPNowPlayingSession) -> Bool
    private let activate: @MainActor (MPNowPlayingSession, @escaping @Sendable (Bool) -> Void) -> Void
    init(player: AVPlayer,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         canActivate: @escaping @MainActor (MPNowPlayingSession) -> Bool = { $0.canBecomeActive },
         activate: @escaping @MainActor (MPNowPlayingSession, @escaping @Sendable (Bool) -> Void) -> Void = {
             $0.becomeActiveIfPossible(completion: $1)
         }) {
        self.now=now; self.canActivate=canActivate; self.activate=activate
        session=MPNowPlayingSession(players:[player])
        session.automaticallyPublishesNowPlayingInfo=false
        super.init()
        session.delegate=self
    }
    var commands: MPRemoteCommandCenter { session.remoteCommandCenter }
    var info: [String:Any]? { session.nowPlayingInfoCenter.nowPlayingInfo }
    @discardableResult func replacePlayer(_ player: AVPlayer) -> Bool {
        guard !session.players.contains(where: { $0 === player }) else { return false }
        generation=UUID(); requesting=false; eligibilityChangedWhileRequesting=false; playing=false
        let metadata=info
        latestInfo=metadata
        session.delegate=nil
        session.nowPlayingInfoCenter.nowPlayingInfo=nil
        // Removing a player from a manually published session can throw a KVO
        // exception on supported systems. Retire this owned center and create a
        // session for the new player; the caller reinstalls its existing handlers.
        let old=commands
        let retired: [MPRemoteCommand] = [old.playCommand,old.pauseCommand,
            old.togglePlayPauseCommand,old.skipBackwardCommand,old.skipForwardCommand,
            old.changePlaybackPositionCommand,old.changePlaybackRateCommand,
            old.nextTrackCommand,old.previousTrackCommand,old.seekForwardCommand,old.seekBackwardCommand,old.likeCommand]
        for command in retired { command.isEnabled=false; command.removeTarget(nil) }
        session=MPNowPlayingSession(players:[player])
        session.automaticallyPublishesNowPlayingInfo=false
        session.delegate=self
        session.nowPlayingInfoCenter.nowPlayingInfo=metadata
        return true
    }
    func publish(_ info: [String:Any], playing: Bool) {
        latestInfo=info; publishedAt=now(); self.playing=playing
        session.nowPlayingInfoCenter.nowPlayingInfo=info
        requestActivationIfNeeded()
    }
    private func requestActivationIfNeeded() {
        guard playing, latestInfo != nil, !session.isActive, !requesting, canActivate(session) else { return }
        requesting=true
        let token=generation
        PlaybackDiagnostics.event("system-controls-activation requested")
        activate(session) { [weak self] active in
            Task { @MainActor [weak self] in
                guard let self, self.generation==token else { return }
                self.requesting=false
                let retry=self.eligibilityChangedWhileRequesting
                self.eligibilityChangedWhileRequesting=false
                PlaybackDiagnostics.event("system-controls-activation result=\(active ? "active" : "deferred")")
                if active, self.playing { self.republish() }
                else if retry { self.requestActivationIfNeeded() }
            }
        }
    }
    // A music/book handoff can become eligible after its last semantic metadata
    // update. The update gate intentionally suppresses steady playback ticks, so
    // eligibility must retry activation without waiting for a seek or new song.
    nonisolated func nowPlayingSessionDidChangeCanBecomeActive(_ changed: MPNowPlayingSession) {
        let identity=ObjectIdentifier(changed)
        Task { @MainActor [weak self] in
            guard let self, ObjectIdentifier(self.session)==identity else { return }
            if self.requesting { self.eligibilityChangedWhileRequesting=true; return }
            self.requestActivationIfNeeded()
        }
    }
    nonisolated func nowPlayingSessionDidChangeActive(_ changed: MPNowPlayingSession) {
        let identity=ObjectIdentifier(changed)
        Task { @MainActor [weak self] in
            guard let self, ObjectIdentifier(self.session)==identity, self.session.isActive else { return }
            self.republish()
        }
    }
    private func republish() {
        guard var info=latestInfo else { return }
        if playing, let elapsed=info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double,
           let rate=info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, elapsed.isFinite, rate.isFinite, rate>0 {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime]=elapsed+max(0,now()-publishedAt)*rate
        }
        session.nowPlayingInfoCenter.nowPlayingInfo=info
    }
    func clear() {
        generation=UUID(); requesting=false; eligibilityChangedWhileRequesting=false; playing=false; latestInfo=nil
        session.nowPlayingInfoCenter.nowPlayingInfo=nil
    }
}
