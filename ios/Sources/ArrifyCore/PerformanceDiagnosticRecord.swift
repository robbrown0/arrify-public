import Foundation
import CoreFoundation

/// A closed vocabulary: no media, account, device, network or credential identifiers.
public struct DiagnosticContext: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case idle, localMusic, localAudiobook, remoteController }
    public enum Phase: String, Codable, Sendable { case idle, preparing, buffering, playing, paused, recovering }
    public enum Visibility: String, Codable, Sendable { case foreground, background }
    public enum Route: String, Codable, Sendable { case none, local, airPlay }
    public var mode: Mode
    public var phase: Phase
    public var visibility: Visibility
    public var route: Route
    public init(mode: Mode, phase: Phase, visibility: Visibility, route: Route) {
        self.mode = mode; self.phase = phase; self.visibility = visibility; self.route = route
    }
    public var labels: [String: String] {
        ["mode": mode.rawValue, "phase": phase.rawValue, "visibility": visibility.rawValue, "route": route.rawValue]
    }
    public static func sanitizeLabels(_ labels: [String: String]) -> [String: String] {
        var safe: [String: String] = [:]
        if let value = labels["mode"], Mode(rawValue: value) != nil { safe["mode"] = value }
        if let value = labels["phase"], Phase(rawValue: value) != nil { safe["phase"] = value }
        if let value = labels["visibility"], Visibility(rawValue: value) != nil { safe["visibility"] = value }
        if let value = labels["route"], Route(rawValue: value) != nil { safe["route"] = value }
        return safe
    }
}

public struct PerformanceDiagnosticRecord: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case stateTransition, dailyMetrics, crash, hang, cpuException, diskWriteException, memoryException, appLaunch, memoryWarning
    }
    /// Binary UUIDs identify app/OS builds, never a person or playback item. Names,
    /// paths, exception descriptions and arbitrary diagnostic JSON are discarded.
    public struct Frame: Codable, Sendable {
        public let binaryUUID: UUID
        public let offset: UInt64
        public let thread: Int?
        public let depth: Int?
        public let parent: Int?
        public let attributed: Bool?
        public init(binaryUUID: UUID, offset: UInt64, thread: Int? = nil, depth: Int? = nil, parent: Int? = nil, attributed: Bool? = nil) {
            self.binaryUUID = binaryUUID; self.offset = offset
            self.thread = thread.flatMap { (0..<128).contains($0) ? $0 : nil }
            self.depth = depth.flatMap { (0..<32).contains($0) ? $0 : nil }
            self.parent = parent.flatMap { (0..<64).contains($0) ? $0 : nil }
            self.attributed = attributed
        }
    }
    public enum Process: String, Codable, Sendable { case application, remoteExtension, liveActivityExtension, unknown }
    public let process: Process?
    public let build: String?
    public let version: String?
    public let kind: Kind
    public let collectedStart: Double
    public let collectedEnd: Double
    public let receivedAt: Double
    public let measurements: [String: Double]
    public let states: [String: String]
    public let frames: [Frame]
    public static let measurementNames: Set<String> = ["cpuSeconds", "peakMemoryBytes", "hangSeconds", "sampledSeconds", "writtenBytes", "launchSeconds", "signal", "exceptionType", "watchdog", "memoryTerminations", "abnormalTerminations", "crashCount", "hangCount"]
    public init(kind: Kind, start: Double, end: Double, receivedAt: Double = Date().timeIntervalSince1970,
                measurements: [String: Double] = [:], states: [String: String] = [:], frames: [Frame] = [],
                process: Process? = nil, build: String? = nil, version: String? = nil) {
        self.kind = kind; collectedStart = start; collectedEnd = end; self.receivedAt = receivedAt
        self.measurements = measurements.filter { Self.measurementNames.contains($0.key) && $0.value.isFinite && $0.value >= 0 && $0.value <= 1e16 }
        self.states = DiagnosticContext.sanitizeLabels(states)
        self.frames = frames.prefix(64).enumerated().map { index, frame in
            Frame(binaryUUID: frame.binaryUUID, offset: frame.offset, thread: frame.thread, depth: frame.depth,
                  parent: frame.parent.flatMap { $0 < index ? $0 : nil }, attributed: frame.attributed)
        }
        self.process = process
        func numericVersion(_ value: String?) -> String? {
            guard let value, !value.isEmpty, value.count <= 32, value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
            return value
        }
        self.build = numericVersion(build); self.version = numericVersion(version)
    }
    /// Revalidate persisted records on read/export, including retention and clock bounds.
    public func sanitized(now: Double) -> Self? {
        guard [collectedStart, collectedEnd, receivedAt, now].allSatisfy({ $0.isFinite && $0 >= 0 }),
              collectedStart <= collectedEnd, collectedEnd <= receivedAt + 300,
              receivedAt <= now + 300, receivedAt >= now - 7 * 86400 else { return nil }
        return Self(kind: kind, start: collectedStart, end: collectedEnd, receivedAt: receivedAt,
                    measurements: measurements, states: states, frames: frames, process: process, build: build, version: version)
    }
}

/// Local only, bounded in age, count and bytes. No upload transport exists here.
public actor PerformanceDiagnosticArchive {
    public static let maximumBytes = 256 * 1024
    public static let maximumRecords = 256
    private let directory: URL
    private let now: @Sendable () -> Double
    private let flushInterval: Duration
    private let didPersist: @Sendable (Int) -> Void
    private var lastWriteFailed = false
    private var pending: [PerformanceDiagnosticRecord] = []
    private var flushTask: Task<Void, Never>?
    private var flushGeneration = 0
    public init(directory: URL, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                flushInterval: Duration = .seconds(1), didPersist: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.directory = directory; self.now = now; self.flushInterval = flushInterval; self.didPersist = didPersist
    }
    private var file: URL { directory.appendingPathComponent("performance.json") }
    public func append(_ record: PerformanceDiagnosticRecord) {
        guard let safe = record.sanitized(now: now()) else { return }
        pending.append(safe)
        // Preserve every state transition, but amortize the full bounded JSON
        // replacement across a short burst. Exceptional reports flush at once.
        if safe.kind != .stateTransition || pending.count >= 32 { flush(); return }
        guard flushTask == nil else { return }
        let generation = flushGeneration, interval = flushInterval
        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }
            await self?.flushScheduled(generation)
        }
    }
    private func flushScheduled(_ generation: Int) {
        guard generation == flushGeneration else { return }
        flush()
    }
    /// Export and lifecycle barriers can make a pending burst durable now.
    public func flush() {
        flushTask?.cancel(); flushTask = nil; flushGeneration &+= 1
        guard !pending.isEmpty else { return }
        let time = now()
        let batch = pending.compactMap { $0.sanitized(now: time) }
        pending.removeAll(keepingCapacity: true)
        guard !batch.isEmpty else { return }
        lastWriteFailed = false // A new event may retry a previously unavailable store.
        let collection = readCollection(pruneOnDisk: false)
        guard collection.readable,
              var records = try? JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: collection.data) else { return }
        records.append(contentsOf: batch)
        func discardOldest() {
            // Frequent foreground transitions must not immediately evict crash evidence.
            let index = records.firstIndex { $0.kind == .stateTransition || $0.kind == .dailyMetrics } ?? 0
            records.remove(at: index)
        }
        while records.count > Self.maximumRecords { discardOldest() }
        while let data = try? JSONEncoder().encode(records) {
            if data.count <= Self.maximumBytes { persist(data); return }
            guard !records.isEmpty else { return }; discardOldest()
        }
    }
    private func persist(_ data: Data) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var excluded = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
            lastWriteFailed = false
            didPersist(data.count)
        } catch { lastWriteFailed = true /* Diagnostics cannot interrupt playback. */ }
    }
    /// Unlike the legacy best-effort export, this preserves collection failures
    /// for the user-initiated report and never overwrites unreadable evidence.
    public func collect() -> DiagnosticCollection {
        flush()
        return readCollection(pruneOnDisk: true)
    }
    private func readCollection(pruneOnDisk: Bool) -> DiagnosticCollection {
        guard !lastWriteFailed else { return .init(data: Data(), count: 0, status: .unavailable) }
        do {
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size <= Self.maximumBytes else {
                return .init(data: Data(), count: 0, status: .invalid)
            }
            let data = try Data(contentsOf: file)
            guard let records = try? JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: data) else {
                return .init(data: Data(), count: 0, status: .invalid)
            }
            let safe = records.suffix(Self.maximumRecords).compactMap { $0.sanitized(now: now()) }
            let output = try JSONEncoder().encode(safe)
            if pruneOnDisk && safe.count != records.count {
                // User collection must enforce retention on disk too. Only prune
                // a successfully decoded archive; never replace unreadable input.
                persist(output)
                guard !lastWriteFailed else { return .init(data: Data(), count: 0, status: .unavailable) }
            }
            return .init(data: output, count: safe.count, status: safe.isEmpty ? .empty : .complete)
        } catch {
            let missing = (error as NSError).domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains((error as NSError).code)
            return .init(data: Data("[]".utf8), count: 0, status: missing ? .empty : .unavailable)
        }
    }
    public func export() -> Data {
        let collection = collect()
        guard collection.readable else { return Data("[]".utf8) }
        // Legacy data-only callers cannot express status. User exports use collect().
        // Never prune unreadable evidence by replacing it with an empty array.
        return collection.data
    }
    public func clear() {
        flushTask?.cancel(); flushTask = nil; flushGeneration &+= 1; pending.removeAll()
        try? FileManager.default.removeItem(at: directory); lastWriteFailed = false
    }
}

/// Extract only symbolication identifiers from legacy MetricKit stack JSON.
/// Unrecognized strings and nesting never become part of a stored report.
public enum DiagnosticStackSanitizer {
    public static func frames(from data: Data) -> [PerformanceDiagnosticRecord.Frame] {
        guard data.count <= 1024 * 1024, let object = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var result: [PerformanceDiagnosticRecord.Frame] = []
        var visited = 0
        func walk(_ value: Any, depth: Int) {
            guard depth < 32, visited < 1024, result.count < 64 else { return }
            visited += 1
            if let list = value as? [Any] {
                for child in list.prefix(128) { walk(child, depth: depth + 1) }
            } else if let item = value as? [String: Any] {
                if let raw = item["binaryUUID"] as? String, let uuid = UUID(uuidString: raw),
                   let offset = item["offsetIntoBinaryTextSegment"] as? NSNumber,
                   CFGetTypeID(offset) != CFBooleanGetTypeID(), offset.doubleValue.isFinite,
                   offset.doubleValue >= 0, offset.doubleValue < Double(UInt64.max) {
                    result.append(.init(binaryUUID: uuid, offset: offset.uint64Value))
                }
                for key in ["callStackTree", "callStacks", "callStackRootFrames", "subFrames"] {
                    if let child = item[key] { walk(child, depth: depth + 1) }
                }
            }
        }
        walk(object, depth: 0)
        return result
    }
}
