import Foundation

/// Native remote APIs are available from iOS/iPadOS 27. The internal candidate
/// uses that availability with a verified-cleanup legacy fallback for system
/// presentation failures. Physical compatibility remains a separate release gate.
public enum RemoteControlPolicy {
    public static func usesNative(major: Int, minor: Int, patch: Int) -> Bool {
        major >= 27
    }
    public static func supplementaryMessage(_ message: String?, needsTakeover: Bool) -> String? {
        guard let message else { return nil }
        if needsTakeover && message == "Another device is playing. Choose Play here to transfer playback." { return nil }
        return message
    }
    public static func seek(_ position: Double, duration: Double) -> Double? {
        guard position.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(max(0, position), duration)
    }
}
