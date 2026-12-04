@preconcurrency import AVFoundation

/// Only value snapshots cross the notification callback. System context objects
/// and arbitrary userInfo never enter playback state or diagnostic exports.
enum AudioSessionLifecycleEvent: Sendable, Equatable {
    enum Deactivation: String, Sendable { case app, system, unknown }
    case active
    case inactive(Deactivation)
    case resumption(shouldResume: Bool)
}

/// Exactly one interruption notification family per observer. The legacy option
/// exercises the older-system path in hosted tests; the app uses automatic mode.
final class AudioSessionLifecycleObservation: @unchecked Sendable {
    enum Mode: Sendable, Equatable { case automatic, legacy }
    private let center: NotificationCenter
    private let tokens: [NSObjectProtocol]
    let usesModernNotifications: Bool

    @MainActor init(center: NotificationCenter = .default, mode: Mode = .automatic,
                    receive: @escaping @MainActor @Sendable (AudioSessionLifecycleEvent) -> Void) {
        self.center = center
        let names: [Notification.Name]
        let decode: @Sendable (Notification) -> AudioSessionLifecycleEvent?
        if #available(iOS 27.0, *), mode == .automatic {
            usesModernNotifications = true
            names = [AVAudioSession.didBecomeActiveNotification,
                     AVAudioSession.didBecomeInactiveNotification,
                     AVAudioSession.resumptionRecommendationNotification]
            decode = Self.modernEvent
        } else {
            usesModernNotifications = false
            names = [AVAudioSession.interruptionNotification]
            decode = Self.legacyEvent
        }
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let event = decode(note) else { return }
                // NotificationCenter delivers this observer on the main queue.
                MainActor.assumeIsolated { receive(event) }
            }
        }
    }

    @available(iOS 27.0, *)
    private static func modernEvent(_ note: Notification) -> AudioSessionLifecycleEvent? {
        switch note.name {
        case AVAudioSession.didBecomeActiveNotification:
            return .active
        case AVAudioSession.didBecomeInactiveNotification:
            guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext else {
                return .inactive(.unknown)
            }
            switch context.source {
            case .app: return .inactive(.app)
            case .system: return .inactive(.system)
            @unknown default: return .inactive(.unknown)
            }
        case AVAudioSession.resumptionRecommendationNotification:
            guard let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else { return nil }
            switch context.recommendation {
            case .shouldResume: return .resumption(shouldResume: true)
            case .shouldNotResume: return .resumption(shouldResume: false)
            @unknown default: return .resumption(shouldResume: false)
            }
        default: return nil
        }
    }

    private static func legacyEvent(_ note: Notification) -> AudioSessionLifecycleEvent? {
        guard note.name == AVAudioSession.interruptionNotification,
              let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        switch kind {
        case .began: return .inactive(.system)
        case .ended:
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            return .resumption(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
        @unknown default: return nil
        }
    }

    deinit { for token in tokens { center.removeObserver(token) } }
}
