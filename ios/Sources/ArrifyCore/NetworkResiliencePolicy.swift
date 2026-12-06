import Foundation

public enum MusicCacheSize: String, CaseIterable, Codable, Sendable {
    case off, small, medium, large
    public var bytes: Int { switch self { case .off: 0; case .small: 256 << 20; case .medium: 512 << 20; case .large: 1024 << 20 } }
}

public struct NetworkResilienceOptions: Equatable, Sendable {
    public var multipath = true
    public var predictions = true
    public var cellularPrefetch = false
    public var cacheSize: MusicCacheSize = .medium
    public init() {}
}

public struct ResiliencePath: Equatable, Sendable {
    public enum Interface: String, Sendable { case unknown, unavailable, wifi, cellular, wired, other }
    public var interface: Interface
    public var expensive: Bool
    public var constrained: Bool
    public init(_ interface: Interface = .unknown, expensive: Bool = false, constrained: Bool = false) {
        self.interface = interface; self.expensive = expensive; self.constrained = constrained
    }
}

/// Normalized advisory data, never an authorization proof or connectivity fact.
public struct NetworkPrediction: Equatable, Sendable {
    public enum Level: Int, Comparable, Sendable { case low, medium, high
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    public var start: Date
    public var duration: TimeInterval
    public var impact: Level
    public var confidence: Level
    public var timingConfidence: Level
    public var durationConfidence: Level
    public init(start: Date, duration: TimeInterval, impact: Level, confidence: Level,
                timingConfidence: Level = .high, durationConfidence: Level = .high) {
        self.start = start; self.duration = duration; self.impact = impact; self.confidence = confidence
        self.timingConfidence = timingConfidence; self.durationConfidence = durationConfidence
    }
    public var end: Date { start.addingTimeInterval(duration) }
    public func valid(at now: Date) -> Bool {
        start.timeIntervalSince1970.isFinite && duration.isFinite && duration >= 30 && duration <= 3600 &&
        end > now && start.timeIntervalSince(now) <= 3600
    }
    public func credible(at now: Date) -> Bool {
        valid(at: now) &&
        confidence == .high && timingConfidence >= .medium && durationConfidence >= .medium && impact >= .medium &&
        end > now && start.timeIntervalSince(now) <= 600
    }
}

public struct PredictiveCachePlan: Equatable, Sendable {
    public enum Mode: String, Sendable { case off, baseline, fill, preparing, degraded, cooldown, restricted }
    public var mode: Mode
    public var byteLimit: Int
    public var windowCount: Int
    public var targetSeconds: Double?
    public var allowDownloads: Bool
    public var deferNonessential: Bool
    public var nextEvaluation: Date?
    public init(mode: Mode = .baseline, byteLimit: Int = 512 << 20, windowCount: Int = 4,
                targetSeconds: Double? = nil, allowDownloads: Bool = true,
                deferNonessential: Bool = false, nextEvaluation: Date? = nil) {
        self.mode = mode; self.byteLimit = byteLimit; self.windowCount = windowCount
        self.targetSeconds = targetSeconds; self.allowDownloads = allowDownloads
        self.deferNonessential = deferNonessential; self.nextEvaluation = nextEvaluation
    }
    /// Deadline changes alone must not restart useful downloads.
    public func sameWork(as other: Self) -> Bool {
        mode == other.mode && byteLimit == other.byteLimit && windowCount == other.windowCount &&
        allowDownloads == other.allowDownloads && deferNonessential == other.deferNonessential && targetSeconds == other.targetSeconds
    }
}

/// One bounded cache policy, driven by the existing path monitor and actual
/// transfers. The policy cannot select endpoints, acquire ownership or play audio.
public struct NetworkResiliencePolicy: Sendable {
    public private(set) var predictions: [NetworkPrediction] = []
    public private(set) var bytesPerSecond: Double?
    private var healthySamples = 0
    private var lastPath = ResiliencePath()
    private var cooldownUntil = Date.distantPast
    private var admittedWindow = 4
    public init() {}
    public mutating func replacePredictions(_ values: [NetworkPrediction], at now: Date) {
        // The sequence is a snapshot: an empty array withdraws every prediction.
        let hadCredible = predictions.contains { $0.credible(at: now) }
        predictions = Array(values.prefix(32)).filter { $0.valid(at: now) }
        if hadCredible && predictions.isEmpty { cooldownUntil = now.addingTimeInterval(30) }
    }
    public mutating func pathChanged(_ path: ResiliencePath, at now: Date) {
        guard path != lastPath else { return }
        if lastPath.interface == .unavailable { cooldownUntil = now.addingTimeInterval(30) }
        lastPath = path; healthySamples = 0; bytesPerSecond = nil
        admittedWindow = 4
    }
    public mutating func transfer(bytes: Int64, seconds: Double, at now: Date) {
        guard bytes >= 256 * 1024, seconds.isFinite, seconds > 0, seconds < 300 else { return }
        let sample = Double(bytes) / seconds
        guard sample.isFinite, sample > 0 else { return }
        bytesPerSecond = bytesPerSecond.map { $0 * 0.6 + sample * 0.4 } ?? sample
        if sample >= 625_000 { healthySamples = min(3, healthySamples + 1) }
        else { healthySamples = 0; cooldownUntil = now.addingTimeInterval(30) }
    }
    public mutating func plan(options: NetworkResilienceOptions, path: ResiliencePath, lowPower: Bool,
                              lowBattery: Bool, now: Date, readyPrefix: Int = 0) -> PredictiveCachePlan {
        pathChanged(path, at: now)
        if predictions.contains(where: { $0.end <= now }) {
            predictions.removeAll { $0.end <= now }
            if predictions.isEmpty { cooldownUntil = now.addingTimeInterval(30) }
        }
        var plan = PredictiveCachePlan(byteLimit: options.cacheSize.bytes)
        if options.predictions {
            plan.nextEvaluation = predictions.map { $0.start.addingTimeInterval(-600) }.filter { $0 > now }.min()
        }
        if options.cacheSize == .off { plan.mode = .off; plan.allowDownloads = false; plan.windowCount = 0; return plan }
        // Unknown path is conservative until NWPathMonitor supplies its first snapshot.
        let restricted = path.interface == .unavailable || path.interface == .unknown || path.constrained ||
            ((path.interface == .cellular || path.expensive) && !options.cellularPrefetch)
        if restricted {
            plan.mode = .restricted; plan.allowDownloads = false; plan.deferNonessential = true; return plan
        }
        let unmetered = !path.expensive && [.wifi, .wired].contains(path.interface)
        let optedInCellular = path.interface == .cellular && options.cellularPrefetch
        let mayExpand = !lowPower && !lowBattery && (unmetered || optedInCellular)
        let ready = min(64, max(0, readyPrefix))
        if ready < 4 { admittedWindow = 4 }
        else if mayExpand, cooldownUntil <= now {
            // Learn from useful queued audio, not synthetic probe traffic. A
            // fully cached baseline otherwise cannot produce a speed sample.
            admittedWindow = min(64, max(admittedWindow, ready + 1))
        }
        if mayExpand { plan.windowCount = admittedWindow }
        let useful = options.predictions ? predictions.filter { $0.credible(at: now) } : []
        if let earliest = useful.map(\.start).min(), let end = useful.map(\.end).max(), !lowPower, !lowBattery {
            // Never add durations of overlapping events. Round the target upwards
            // so each wall-clock tick doesn't restart an unchanged cache fill.
            plan.targetSeconds = min(2700, max(300, ceil(end.timeIntervalSince(now) / 60) * 60 + 120))
            plan.windowCount = 64; plan.mode = earliest > now ? .preparing : .degraded
            plan.deferNonessential = true
            plan.nextEvaluation = earliest > now ? earliest : end
            return plan
        }
        if cooldownUntil > now { plan.mode = .cooldown; plan.nextEvaluation = cooldownUntil; return plan }
        // Two observed >=5Mbps transfers, no extra probe traffic. Cellular fill
        // requires the user's explicit caching opt-in. Restrictions above and
        // the selected byte budget still apply to every eligible path.
        if mayExpand, healthySamples >= 2 {
            admittedWindow = 64
            plan.mode = .fill; plan.windowCount = admittedWindow
        }
        return plan
    }
}

public enum CachedAudioCoverage {
    /// Contiguous, verified local audio only. Unknown duration or a hole ends
    /// the estimate; never present guessed minutes as offline availability.
    public static func seconds(durations: [Double?], ready: [Bool], position: Double = 0, rate: Double = 1) -> Double {
        guard position.isFinite, rate.isFinite, rate > 0 else { return 0 }
        var seconds = 0.0
        for (index, pair) in zip(durations, ready).enumerated() {
            guard pair.1, let duration = pair.0, duration.isFinite, duration > 0 else { break }
            seconds += max(0, duration - (index == 0 ? max(0, position) : 0)) / rate
        }
        return seconds
    }
}
