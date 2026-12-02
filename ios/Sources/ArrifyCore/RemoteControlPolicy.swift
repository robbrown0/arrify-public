import Foundation

/// API availability alone does not establish presentation reliability. 27.0.x
/// keeps the proven ActivityKit path; native presentation was field-observed on
/// 27.1.2. This policy can advance after the physical compatibility matrix passes.
public enum RemoteControlPolicy {
    public static func usesNative(major: Int, minor: Int, patch: Int) -> Bool {
        major > 27 || (major == 27 && (minor > 1 || (minor == 1 && patch >= 2)))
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
