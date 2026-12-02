import Foundation
import CoreFoundation

/// A closed vocabulary: no media, account, device, network or credential identifiers.
public struct DiagnosticContext: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case idle, localMusic, localAudiobook, remoteController }
    public enum Phase: String, Codable, Sendable { case idle, preparing, playing, paused, recovering }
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
        public init(binaryUUID: UUID, offset: UInt64) { self.binaryUUID = binaryUUID; self.offset = offset }
    }
    public let kind: Kind
    public let collectedStart: Double
    public let collectedEnd: Double
    public let receivedAt: Double
    public let measurements: [String: Double]
    public let states: [String: String]
    public let frames: [Frame]
    public static let measurementNames: Set<String> = ["cpuSeconds", "peakMemoryBytes", "hangSeconds", "sampledSeconds", "writtenBytes", "launchSeconds", "signal", "exceptionType", "watchdog", "memoryTerminations", "abnormalTerminations", "crashCount", "hangCount"]
    public init(kind: Kind, start: Double, end: Double, receivedAt: Double = Date().timeIntervalSince1970,
                measurements: [String: Double] = [:], states: [String: String] = [:], frames: [Frame] = []) {
        self.kind = kind; collectedStart = start; collectedEnd = end; self.receivedAt = receivedAt
        self.measurements = measurements.filter { Self.measurementNames.contains($0.key) && $0.value.isFinite && $0.value >= 0 && $0.value <= 1e16 }
        self.states = DiagnosticContext.sanitizeLabels(states)
        self.frames = Array(frames.prefix(64))
    }
    /// Revalidate persisted records on read/export, including retention and clock bounds.
    public func sanitized(now: Double) -> Self? {
        guard [collectedStart, collectedEnd, receivedAt, now].allSatisfy({ $0.isFinite && $0 >= 0 }),
              collectedStart <= collectedEnd, collectedEnd <= receivedAt + 300,
              receivedAt <= now + 300, receivedAt >= now - 7 * 86400 else { return nil }
        return Self(kind: kind, start: collectedStart, end: collectedEnd, receivedAt: receivedAt,
                    measurements: measurements, states: states, frames: frames)
    }
}

/// Local only, bounded in age, count and bytes. No upload transport exists here.
public actor PerformanceDiagnosticArchive {
    public static let maximumBytes = 256 * 1024
    public static let maximumRecords = 256
    private let directory: URL
    private let now: @Sendable () -> Double
    public init(directory: URL, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.directory = directory; self.now = now
    }
    private var file: URL { directory.appendingPathComponent("performance.json") }
    private func read() -> [PerformanceDiagnosticRecord] {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maximumBytes, let data = try? Data(contentsOf: file),
              let records = try? JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: data) else { return [] }
        return records.suffix(Self.maximumRecords).compactMap { $0.sanitized(now: now()) }
    }
    public func append(_ record: PerformanceDiagnosticRecord) {
        guard let safe = record.sanitized(now: now()) else { return }
        var records = read(); records.append(safe)
        records = Array(records.suffix(Self.maximumRecords))
        while let data = try? JSONEncoder().encode(records) {
            if data.count <= Self.maximumBytes { persist(data); return }
            guard !records.isEmpty else { return }; records.removeFirst()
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
        } catch { /* Diagnostics cannot interrupt playback. */ }
    }
    public func export() -> Data {
        let data = (try? JSONEncoder().encode(read())) ?? Data("[]".utf8)
        // Prune expired records on export too; no retained raw payload or stale export.
        persist(data)
        return data
    }
    public func clear() { try? FileManager.default.removeItem(at: directory) }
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
