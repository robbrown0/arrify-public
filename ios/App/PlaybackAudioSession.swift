@preconcurrency import AVFoundation
import ArrifyCore

/// Session activation is the system's authority on whether explicit playback may resume.
@MainActor protocol PlaybackAudioSession {
    func activate() async throws
    func deactivate() async throws
    var outputName: String { get }
    var usesAirPlay: Bool { get }
    func invalidate()
}

extension PlaybackAudioSession {
    var outputName: String { "Native app" }
    var usesAirPlay: Bool { false }
    func invalidate() {}
}

@MainActor final class SystemPlaybackAudioSession: PlaybackAudioSession {
    private let worker: AudioSessionWorker
    private var inactivityObserver: AudioSessionInactivityObservation?
    init(activate: (@Sendable () throws -> Void)? = nil, deactivate: (@Sendable () throws -> Void)? = nil,
         notifications: NotificationCenter = .default,
         diagnostic: @escaping @Sendable (String) -> Void = { PlaybackDiagnostics.writer.record($0) }) {
        worker = AudioSessionWorker(activation: activate, deactivation: deactivate, diagnostic: diagnostic)
        if #available(iOS 27.0, *) {
            // The OS can deactivate the shared session while the app is suspended.
            // Only a successful activation may populate the cache again; a route
            // or lifecycle notification must never start playback by itself.
            inactivityObserver = AudioSessionInactivityObservation(center:notifications) { [weak self] in
                MainActor.assumeIsolated { self?.invalidate() }
            }
        }
    }
    private var active = false
    private var activation: Task<Void, Error>?
    private var generation = 0
    var usesAirPlay: Bool { AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay } }
    func invalidate() { active = false; generation += 1; activation = nil }

    var outputName: String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return SelectedOutputNames.display(outputs.map { port in
            let fallback: String
            switch port.portType {
            case .airPlay: fallback = "AirPlay"
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: fallback = "Bluetooth"
            case .carAudio: fallback = "Car audio"
            case .builtInSpeaker: fallback = "Speaker"
            case .builtInReceiver: fallback = "Receiver"
            case .headphones: fallback = "Headphones"
            case .usbAudio: fallback = "USB audio"
            case .HDMI: fallback = "HDMI"
            default: fallback = "Audio output"
            }
            return (name: port.portName, fallback: fallback)
        })
    }
    func activate() async throws {
        if active { return }
        let epoch = generation
        let task: Task<Void, Error>
        if let pending = activation { task = pending }
        else {
            let worker = worker
            task = Task { try await worker.activate() }
            activation = task
        }
        defer { if generation == epoch { activation = nil } }
        try await task.value
        guard generation == epoch else { throw CancellationError() }
        active = true
    }
    func deactivate() async throws {
        invalidate()
        try await worker.deactivate()
    }
}

/// NotificationCenter removal is thread-safe; the weak owner is never retained.
private final class AudioSessionInactivityObservation: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol
    @available(iOS 27.0, *)
    init(center: NotificationCenter, invalidated: @escaping @Sendable () -> Void) {
        self.center = center
        token = center.addObserver(forName:AVAudioSession.didBecomeInactiveNotification,
                                   object:nil, queue:.main) { _ in invalidated() }
    }
    deinit { center.removeObserver(token) }
}

/// Blocking system activation runs serially off the UI actor.
private actor AudioSessionWorker {
    let activation: (@Sendable () throws -> Void)?
    let deactivation: (@Sendable () throws -> Void)?
    let diagnostic: @Sendable (String) -> Void
    init(activation: (@Sendable () throws -> Void)?, deactivation: (@Sendable () throws -> Void)?, diagnostic: @escaping @Sendable (String) -> Void) {
        self.activation = activation; self.deactivation = deactivation; self.diagnostic = diagnostic
    }
    func activate() throws {
        let started = ProcessInfo.processInfo.systemUptime
        PlaybackDiagnostics.writer.record("activation-start")
        defer { PlaybackDiagnostics.writer.record("activation-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000))") }
        if let activation { try activation(); return }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || session.routeSharingPolicy != .longFormAudio {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
        try session.setActive(true)
    }
    func deactivate() throws {
        diagnostic("audio-session-deactivation-start source=app")
        do {
            if let deactivation { try deactivation() }
            else { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
            diagnostic("audio-session-deactivation-finish outcome=success")
        } catch {
            diagnostic("audio-session-deactivation-finish outcome=failed")
            throw error
        }
    }
}
