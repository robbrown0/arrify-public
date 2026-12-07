/// Local intent is independent from the server's shared playing state.
/// A restored session cannot autoplay, and system interruptions cannot override a pause.
public struct PlaybackPermission: Sendable {
    public private(set) var enabled = false
    public private(set) var interrupted = false
    public private(set) var needsUserResume = false
    public private(set) var reconciling = false
    public private(set) var authorizationRevoked = false
    private var resumeAfterInterruption = false
    public init() {}
    public mutating func userPlay() { enabled = true; needsUserResume = false }
    /// A new explicit Play request can recover a missing interruption-ended event.
    /// Call only after the operating system successfully activates the audio session.
    public mutating func userPlayAfterSessionActivation() {
        interrupted = false
        resumeAfterInterruption = false
        userPlay()
    }
    public mutating func userPause() { needsUserResume = true; resumeAfterInterruption = false }
    /// Only a newer authenticated request may clear a confirmed account denial.
    /// User taps, session activation and late interruption advice cannot do so.
    public mutating func revokeAuthorization() { authorizationRevoked = true; userPause() }
    public mutating func confirmAuthorization() { authorizationRevoked = false }
    /// A rejected optimistic transition blocks audio without inventing a user Pause.
    /// Explicit Play and interruption recommendations cannot bypass verification.
    public mutating func beginReconciliation() { reconciling = true }
    public mutating func finishReconciliation(confirmed: Bool) {
        guard reconciling else { return }
        reconciling = false
        if !confirmed { userPause() }
    }
    public mutating func interruptionBegan(wasPlaying: Bool, ownsOutput: Bool) {
        // Duplicate begin notifications must not overwrite the pre-interruption
        // intent with the paused state produced by the first notification.
        guard !interrupted else { return }
        resumeAfterInterruption = wasPlaying && ownsOutput && enabled && !needsUserResume
        interrupted = true; needsUserResume = true
    }
    public mutating func interruptionEnded(shouldResume: Bool) {
        interrupted = false
        if shouldResume && resumeAfterInterruption { needsUserResume = false }
        resumeAfterInterruption = false
    }
    public func allowsPlayback(ownsOutput: Bool, serverPlaying: Bool, mediaReady: Bool) -> Bool {
        enabled && !authorizationRevoked && !interrupted && !needsUserResume && !reconciling && ownsOutput && serverPlaying && mediaReady
    }
}
