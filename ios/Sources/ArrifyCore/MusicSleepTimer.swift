import Foundation

/// A local listening timer. A deadline continues across pauses and song changes;
/// an end-of-song choice belongs to one occurrence, including repeat-one plays.
public struct MusicSleepTimer: Equatable, Sendable {
    public enum Choice: Equatable, Sendable {
        case off, minutes(Int), endOfSong
    }
    public static let presetMinutes = [30, 60, 90, 120, 150, 180, 240, 300, 360]
    public static func durationLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) minutes" }
        let hours = Double(minutes) / 60
        return String(format: "%g", hours) + (hours == 1 ? " hour" : " hours")
    }
    public var selection: String {
        switch choice {
        case .off: return "off"
        case .endOfSong: return "end"
        case .minutes(let minutes): return String(minutes)
        }
    }
    public private(set) var choice: Choice = .off
    public private(set) var deadline: Date?
    private var owner: String?
    private var epoch: Int?
    private var track: Int?
    private var play: Int?
    private var localSession: UUID?
    private var localOccurrence: UUID?
    public init() {}
    public var isActive: Bool { choice != .off }

    public mutating func set(_ choice: Choice, state: PlaybackState?, localDevice: String, now: Date = Date()) {
        cancel()
        guard choice != .off, let state, state.ownerDeviceId == localDevice, state.currentTrackId != nil else { return }
        if case .minutes(let minutes) = choice {
            guard (1...1440).contains(minutes) else { return }
            deadline = now.addingTimeInterval(Double(minutes) * 60)
        }
        self.choice = choice
        owner = state.ownerDeviceId; epoch = state.ownerEpoch
        track = state.currentTrackId; play = state.playId
    }
    public mutating func cancel() { self = Self() }
    public mutating func setLocal(_ choice: Choice, session: UUID, occurrence: UUID, now: Date = Date()) {
        cancel()
        guard choice != .off else { return }
        if case .minutes(let minutes) = choice {
            guard (1...1440).contains(minutes) else { return }
            deadline = now.addingTimeInterval(Double(minutes) * 60)
        }
        self.choice = choice; localSession = session; localOccurrence = occurrence
    }
    public mutating func validateLocal(session: UUID?, occurrence: UUID?) {
        guard isActive else { return }
        guard let session, session == localSession, let occurrence else { cancel(); return }
        if choice == .endOfSong, occurrence != localOccurrence { cancel() }
    }

    /// Revalidation never consumes expiry; the playback owner must pause first.
    public mutating func validate(state: PlaybackState?, localDevice: String) {
        guard isActive else { return }
        guard localSession == nil, let state, state.ownerDeviceId == localDevice, state.ownerDeviceId == owner,
              state.ownerEpoch == epoch, state.currentTrackId != nil else { cancel(); return }
        if choice == .endOfSong, state.currentTrackId != track || state.playId != play { cancel() }
    }
    public func hasExpired(now: Date = Date(), songEnded: Bool = false) -> Bool {
        (deadline.map { now >= $0 } ?? false) || (choice == .endOfSong && songEnded)
    }
    public func remaining(at now: Date = Date()) -> String {
        guard let deadline else { return choice == .endOfSong ? "End of song" : "Off" }
        let seconds = Int(max(0, deadline.timeIntervalSince(now)).rounded(.up))
        return Self.clock(seconds)
    }
    public static func clock(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600):\(String(format: "%02d:%02d", (seconds % 3600) / 60, seconds % 60))" }
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}
