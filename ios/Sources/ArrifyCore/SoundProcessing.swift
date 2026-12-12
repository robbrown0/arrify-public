import Foundation
import ArrifyDSP

public struct NativeSoundPreferences: Codable, Equatable, Sendable {
    public enum Normalization: String, Codable, CaseIterable, Sendable { case off, track, album }
    public enum Equalizer: String, Codable, CaseIterable, Sendable {
        case off, bass, vocal, treble, warm
        public var presetIndex: UInt32 { UInt32(Self.allCases.firstIndex(of: self) ?? 0) }
    }
    public enum Transition: String, Codable, CaseIterable, Sendable { case off, gapless, crossfade }
    public var normalization: Normalization = .off
    public var equalizer: Equalizer = .off
    public var transition: Transition = .off
    public var crossfadeSeconds: Double = 6
    public init() {}
    public var valid: Bool { crossfadeSeconds.isFinite && (1...12).contains(crossfadeSeconds) }
    public var needsAudioTap: Bool { normalization != .off || equalizer != .off }
}

public struct ServerSoundPreferences: Codable, Sendable {
    public let leveling: NativeSoundPreferences.Normalization
    public let gapless: Bool
    public init(leveling: NativeSoundPreferences.Normalization, gapless: Bool) { self.leveling = leveling; self.gapless = gapless }
}
public struct SourceLoudness: Codable, Sendable {
    public let trackId: Int
    public let sourceRevision: String
    public let status: String
    public let mode: NativeSoundPreferences.Normalization
    public let gainDb: Double
    public func valid(track: Int, source: String, mode: NativeSoundPreferences.Normalization) -> Bool {
        trackId > 0 && trackId == track && sourceRevision == source && sourceRevision.count == 64 &&
        sourceRevision.allSatisfy({ "0123456789abcdef".contains($0) }) && self.mode == mode &&
        ["ready", "off", "analyzing", "unavailable", "silent"].contains(status) && gainDb.isFinite && (-60...12).contains(gainDb)
    }
}

/// Allocation/configuration happens before the render callback. Config setters
/// use verified lock-free C atomics; process/prepare/reset belong to one render
/// context and never call Foundation, actors, I/O or a locking allocator.
public final class SoundProcessingKernel: @unchecked Sendable {
    private let context: OpaquePointer
    public init?() { guard let value = ArrifyDSPCreate() else { return nil }; context = value }
    deinit { ArrifyDSPDestroy(context) }
    public func configure(equalizer: NativeSoundPreferences.Equalizer, gainDB: Float) { ArrifyDSPConfigure(context, equalizer.presetIndex, gainDB) }
    public func prepare(sampleRate: Double, channels: UInt32) { ArrifyDSPPrepare(context, sampleRate, channels) }
    public func reset() { ArrifyDSPReset(context) }
    public func beginBlock() { ArrifyDSPBeginBlock(context) }
    public func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: UInt32, channelOffset: UInt32 = 0) {
        guard frames >= 0 else { return }; ArrifyDSPProcess(context, samples, frames, channels, channelOffset)
    }
}
