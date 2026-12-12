import ArrifyCore
import Foundation
import MetricKit
import StateReporting

/// MetricKit delivery is deferred and system controlled. Never attach today's
/// playback state to a report from yesterday; only use its recorded state labels.
@MainActor enum PerformanceDiagnostics {
    nonisolated static let archive = PerformanceDiagnosticArchive(directory:
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PerformanceDiagnostics"))
    private static var collector: AnyObject?
    private static var context: DiagnosticContext?
    static func start() {
        guard collector == nil else { return }
        if #available(iOS 27.0, *) { collector = ModernPerformanceCollector() }
        else { let legacy = LegacyPerformanceCollector(); MXMetricManager.shared.add(legacy); collector = legacy }
    }
    static func update(_ next: DiagnosticContext) {
        start()
        guard next != context else { return }
        let enteringBackground = next.visibility == .background && context?.visibility != .background
        context = next
        let now = Date().timeIntervalSince1970
        Task {
            await archive.append(.init(kind: .stateTransition, start: now, end: now, states: next.labels))
            if enteringBackground { await archive.flush() }
        }
        if #available(iOS 27.0, *), let modern = collector as? ModernPerformanceCollector { modern.update(next) }
    }
    static func memoryWarning() {
        let now = Date().timeIntervalSince1970, states = context?.labels ?? [:]
        Task { await archive.append(.init(kind: .memoryWarning, start: now, end: now, states: states)) }
    }
}

@available(iOS 27.0, *)
private struct EmptyDiagnosticMetadata: ReportableMetadata {
    var metadataDictionary: [String: ReportableMetadataValue] { [:] }
}

@available(iOS 27.0, *)
@MainActor private final class ModernPerformanceCollector {
    private static let prefix = "com.robnets.arrify.performance."
    private let manager = MetricManager(enabledStateReportingDomains: [
        "com.robnets.arrify.performance.mode", "com.robnets.arrify.performance.phase",
        "com.robnets.arrify.performance.visibility", "com.robnets.arrify.performance.route"])

    private let reporters = Dictionary(uniqueKeysWithValues: ["mode", "phase", "visibility", "route"].map {
        ($0, StateReporter.reporter(for: ModernPerformanceCollector.prefix + $0, stableMetadata: EmptyDiagnosticMetadata.self, volatileMetadata: EmptyDiagnosticMetadata.self))
    })
    private var tasks: [Task<Void, Never>] = []
    init() {
        tasks = [Task { [manager] in
            for await report in manager.metricReports {
                // Interval entries can contain multiple states. Do not misattribute
                // the whole interval to the last label in its list.
                if let entry = report.intervalEntries.max(by: { $0.duration.converted(to: .seconds).value < $1.duration.converted(to: .seconds).value }) {
                    await Self.saveMetrics(entry.values, range: report.timeRange, states: [:])
                }
                for entry in report.stateEntries {
                    await Self.saveMetrics(entry.values, range: report.timeRange, states: Self.labels([entry.state]))
                }
            }
        }, Task { [manager] in
            for await report in manager.diagnosticReports { await Self.saveDiagnostic(report) }
        }]
    }
    deinit { tasks.forEach { $0.cancel() } }
    func update(_ context: DiagnosticContext) {
        for (key, label) in context.labels { reporters[key]?.reportTransition(to: label, stableMetadata: nil, volatileMetadata: nil) }
    }
    private static func labels(_ states: [MetricManager.ReportedState]) -> [String: String] {
        var labels: [String: String] = [:]
        for state in states where state.domain.hasPrefix(prefix) {
            let key = String(state.domain.dropFirst(prefix.count))
            labels[key] = state.label
        }
        return DiagnosticContext.sanitizeLabels(labels)
    }
    private static func saveMetrics(_ values: [MetricResult], range: DateInterval, states: [String: String]) async {
        var measurements: [String: Double] = [:]
        for value in values {
            switch value {
            case let .cpuTime(metric): measurements["cpuSeconds"] = metric.value.converted(to: .seconds).value
            case let .peakMemory(metric): measurements["peakMemoryBytes"] = metric.value.converted(to: .bytes).value
            case let .hangTime(metric): measurements["hangCount"] = metric.histogram.buckets.reduce(0) { $0 + Double($1.count) }
            default: break // Other metric categories are intentionally not retained.
            }
        }
        guard !measurements.isEmpty else { return }
        await PerformanceDiagnostics.archive.append(.init(kind: .dailyMetrics, start: range.start.timeIntervalSince1970,
            end: range.end.timeIntervalSince1970, measurements: measurements, states: states))
    }
    private static func frames(_ tree: CallStackTree) -> [PerformanceDiagnosticRecord.Frame] {
        var result: [PerformanceDiagnosticRecord.Frame] = []
        var visited = 0
        func visit(_ frame: CallStackFrame, thread: Int, depth: Int, parent: Int?, attributed: Bool?) {
            guard result.count < 64, depth < 32, visited < 1024 else { return }
            visited += 1
            var nextParent = parent
            if let uuid = frame.binaryUUID, let offset = frame.offsetIntoBinaryTextSegment {
                nextParent = result.count
                result.append(.init(binaryUUID: uuid, offset: UInt64(offset), thread: thread, depth: depth, parent: parent, attributed: attributed))
            }
            for child in frame.subFrames.prefix(64) { visit(child, thread: thread, depth: depth + 1, parent: nextParent, attributed: attributed) }
        }
        for (index, thread) in tree.callStackThreads.prefix(128).enumerated() {
            for root in thread.rootFrames.prefix(64) { visit(root, thread: index, depth: 0, parent: nil, attributed: thread.threadAttributed) }
        }
        return result
    }
    private static func saveDiagnostic(_ report: DiagnosticReport) async {
        let kind: PerformanceDiagnosticRecord.Kind
        let stack: CallStackTree
        var measurements: [String: Double] = [:]
        switch report.result {
        case let .crash(value):
            kind = .crash; stack = value.callStackTree
            if let signal = value.signal { measurements["signal"] = Double(signal) }
            if let exception = value.exceptionType { measurements["exceptionType"] = Double(exception) }
            if value.terminationCategory == .watchdog { measurements["watchdog"] = 1 }
        case let .hang(value):
            kind = .hang; stack = value.callStackTree; measurements["hangSeconds"] = value.hangDuration.converted(to: .seconds).value
        case let .cpuException(value):
            kind = .cpuException; stack = value.callStackTree; measurements["cpuSeconds"] = value.totalCPUTime.converted(to: .seconds).value
        case let .diskWriteException(value):
            kind = .diskWriteException; stack = value.callStackTree; measurements["writtenBytes"] = value.totalBytesWritten.converted(to: .bytes).value
        case let .memoryException(value): kind = .memoryException; stack = value.callStackTree
        case let .appLaunch(value):
            kind = .appLaunch; stack = value.callStackTree; measurements["launchSeconds"] = value.launchDuration.converted(to: .seconds).value
        @unknown default: return
        }
        let process: PerformanceDiagnosticRecord.Process
        switch report.environment.bundleIdentifier {
        case "com.robnets.arrify": process = .application
        case "com.robnets.arrify.remotemedia": process = .remoteExtension
        case "com.robnets.arrify.liveactivity": process = .liveActivityExtension
        default: process = .unknown
        }
        await PerformanceDiagnostics.archive.append(.init(kind: kind, start: report.timeRange.start.timeIntervalSince1970,
            end: report.timeRange.end.timeIntervalSince1970, measurements: measurements,
            states: labels(report.environment.states), frames: frames(stack), process: process,
            build: report.environment.applicationBuildVersion, version: report.environment.applicationVersion))
    }
}

/// Supported older-system path. Keep the original payload's collection interval;
/// timeline records offer coarse correlation but are not definitive event attribution.
private final class LegacyPerformanceCollector: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            var measurements: [String: Double] = [:]
            if let value = payload.cpuMetrics { measurements["cpuSeconds"] = value.cumulativeCPUTime.converted(to: .seconds).value }
            if let value = payload.memoryMetrics { measurements["peakMemoryBytes"] = value.peakMemoryUsage.converted(to: .bytes).value }
            if let value = payload.applicationExitMetrics {
                measurements["memoryTerminations"] = Double(value.backgroundExitData.cumulativeMemoryResourceLimitExitCount)
                measurements["abnormalTerminations"] = Double(value.backgroundExitData.cumulativeAbnormalExitCount + value.foregroundExitData.cumulativeAbnormalExitCount)
            }
            let record = PerformanceDiagnosticRecord(kind: .dailyMetrics, start: payload.timeStampBegin.timeIntervalSince1970,
                end: payload.timeStampEnd.timeIntervalSince1970, measurements: measurements)
            Task { await PerformanceDiagnostics.archive.append(record) }
        }
    }
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for value in payload.crashDiagnostics ?? [] {
                save(.crash, payload, ["signal": value.signal?.doubleValue ?? 0, "exceptionType": value.exceptionType?.doubleValue ?? 0], value.callStackTree)
            }
            for value in payload.hangDiagnostics ?? [] { save(.hang, payload, ["hangSeconds": value.hangDuration.converted(to: .seconds).value], value.callStackTree) }
            for value in payload.cpuExceptionDiagnostics ?? [] { save(.cpuException, payload, ["cpuSeconds": value.totalCPUTime.converted(to: .seconds).value], value.callStackTree) }
            for value in payload.diskWriteExceptionDiagnostics ?? [] { save(.diskWriteException, payload, ["writtenBytes": value.totalWritesCaused.converted(to: .bytes).value], value.callStackTree) }
        }
    }
    private func save(_ kind: PerformanceDiagnosticRecord.Kind, _ payload: MXDiagnosticPayload, _ measurements: [String: Double], _ tree: MXCallStackTree) {
        let frames = DiagnosticStackSanitizer.frames(from: tree.jsonRepresentation())
        let record = PerformanceDiagnosticRecord(kind: kind, start: payload.timeStampBegin.timeIntervalSince1970,
            end: payload.timeStampEnd.timeIntervalSince1970, measurements: measurements, frames: frames)
        Task { await PerformanceDiagnostics.archive.append(record) }
    }
}
