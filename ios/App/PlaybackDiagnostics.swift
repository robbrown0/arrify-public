import SwiftUI
import UIKit
import ArrifyCore

/// Only fixed event names and numeric/boolean measurements belong in this log.
/// No titles, track IDs, endpoints, credentials, or notification userInfo are recorded.
@MainActor enum PlaybackDiagnostics {
    nonisolated static let writer = DiagnosticWriter(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PlaybackDiagnostics"))
    static var enabled: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "playbackDiagnostics")
        #else
        false
        #endif
    }
    static func record(_ event: String) { if enabled { writer.record(event) } }
    static func event(_ event: String) {
        if !enabled, event.hasPrefix("audiobook-tick ") || event.hasPrefix("audiobook-player-state ") { return }
        writer.record(event)
    }
    static func configure(active: Bool) {
        writer.monitor(enabled: active && enabled)
    }
}

/// All mutable state and disk I/O are confined to queue, independently of the UI.
final class DiagnosticWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "arrify.diagnostics", qos: .utility)
    private let directory: URL
    private let limit: Int
    private let pendingLock = NSLock()
    private var pendingWrites = 0
    private var timer: DispatchSourceTimer?
    private var pendingSince: TimeInterval?
    private var generation = 0
    private var lastPrune = Date.distantPast
    private var lastWriteFailed = false
    private let flushInterval: DispatchTimeInterval
    private let writeData: @Sendable (FileHandle, Data) throws -> Void
    private var pendingLines: [Data] = []
    private var pendingBytes = 0
    private var flushGeneration = 0
    private var flushScheduled = false
    private var directoryReady = false
    init(directory: URL, limit: Int = 128 * 1024, flushInterval: DispatchTimeInterval = .seconds(1),
         writeData: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) {
        self.directory = directory; self.limit = limit; self.flushInterval = flushInterval; self.writeData = writeData
    }
    func record(_ event: String) {
        // A runaway layout must not create an unbounded diagnostic work queue.
        let accepted = pendingLock.withLock {
            guard pendingWrites < 64 else { return false }
            pendingWrites += 1; return true
        }
        guard accepted else { return }
        let timestamp = Date().timeIntervalSince1970
        queue.async {
            self.append(event, timestamp: timestamp)
            self.pendingLock.withLock { self.pendingWrites -= 1 }
        }
    }
    private func prune(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPrune) >= 3600 else { return }
        lastPrune = now
        let exports = directory.appendingPathComponent("Exports", isDirectory: true)
        for snapshot in (try? FileManager.default.contentsOfDirectory(at: exports,
            includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? [] {
            if let date = try? snapshot.resourceValues(forKeys: [.creationDateKey]).creationDate,
               now.timeIntervalSince(date) > 7 * 86400 { try? FileManager.default.removeItem(at: snapshot) }
        }
        for name in ["current.txt", "previous.txt", "Arrify-diagnostics.txt"] {
            let url = directory.appendingPathComponent(name)
            if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(date) > 7 * 86400 { try? FileManager.default.removeItem(at: url); continue }
            guard name != "Arrify-diagnostics.txt",
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
                  let old = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let clean = old.split(separator: "\n").compactMap { PlaybackDiagnosticSanitizer.exportedLine($0, now: now.timeIntervalSince1970) }.joined()
            if clean != old { try? Data(clean.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        }
    }
    private func append(_ event: String, timestamp: Double = Date().timeIntervalSince1970) {
        guard let event = PlaybackDiagnosticSanitizer.event(event) else { return }
        let bytes = Data((String(format: "%.3f", timestamp) + " " + event.prefix(512) + "\n").utf8)
        pendingLines.append(bytes); pendingBytes += bytes.count
        // Routine request telemetry arrives in bursts. Other breadcrumbs,
        // including commands, failures and backgrounding, are durable at once.
        let routine = event.hasPrefix("network-metrics ") ||
            (event.hasPrefix("server-route-result ") && event.contains("connected=true") && event.contains("degraded=false"))
        if !routine || pendingLines.count >= 32 || pendingBytes >= 16 * 1024 { flush(); return }
        guard !flushScheduled else { return }
        flushScheduled = true
        let generation = flushGeneration
        queue.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
            guard let self, generation == self.flushGeneration else { return }
            self.flush()
        }
    }
    private func flush() {
        flushGeneration &+= 1; flushScheduled = false
        guard !pendingLines.isEmpty else { return }
        let lines = pendingLines; pendingLines.removeAll(keepingCapacity: true); pendingBytes = 0
        prune()
        do {
            if !directoryReady {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var excluded = directory
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try excluded.setResourceValues(values)
                directoryReady = true
            }
            let current = directory.appendingPathComponent("current.txt")
            let previous = directory.appendingPathComponent("previous.txt")
            var size = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var chunk = Data()
            func writeChunk() throws {
                guard !chunk.isEmpty else { return }
                if !FileManager.default.fileExists(atPath: current.path) {
                    try Data().write(to: current, options: .completeFileProtectionUntilFirstUserAuthentication)
                }
                let file = try FileHandle(forWritingTo: current)
                defer { try? file.close() }
                try file.seekToEnd(); try writeData(file, chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            for line in lines {
                if size + line.count > limit {
                    try writeChunk()
                    try? FileManager.default.removeItem(at: previous)
                    if FileManager.default.fileExists(atPath: current.path) { try FileManager.default.moveItem(at: current, to: previous) }
                    size = 0
                }
                chunk.append(line); size += line.count
            }
            try writeChunk()
            lastWriteFailed = false
        } catch { directoryReady = false; lastWriteFailed = true /* Diagnostics must never interrupt playback. */ }
    }
    func monitor(enabled: Bool) {
        queue.async {
            self.timer?.cancel(); self.timer = nil; self.pendingSince = nil
            self.generation += 1
            guard enabled else { return }
            self.append("monitor-start")
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let pending = self.pendingSince {
                    self.append("main-unresponsive seconds=\(Int(now - pending))")
                    return
                }
                self.pendingSince = now
                let generation = self.generation
                DispatchQueue.main.async {
                    self.queue.async {
                        guard self.generation == generation else { return }
                        if let pending = self.pendingSince, ProcessInfo.processInfo.systemUptime - pending >= 2 { self.append("main-recovered") }
                        self.pendingSince = nil
                    }
                }
            }
            self.timer = timer; timer.resume()
        }
    }
    func export(performance: DiagnosticCollection? = nil, remote: DiagnosticCollection? = nil) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.flush()
                    // Collect before pruning/writing: an unreadable source must not
                    // become a successful empty report or replace the last snapshot.
                    guard !self.lastWriteFailed else { throw DiagnosticCollectionFailure.playbackUnavailable }
                    let now = Date().timeIntervalSince1970
                    var lines = ""
                    var filtered = 0
                    for name in ["previous.txt", "current.txt"] {
                        let source = self.directory.appendingPathComponent(name)
                        do {
                            let values = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                            guard let size = values.fileSize, size <= self.limit else { throw DiagnosticCollectionFailure.playbackInvalid }
                            let bytes = try Data(contentsOf: source)
                            guard let part = String(data: bytes, encoding: .utf8) else { throw DiagnosticCollectionFailure.playbackInvalid }
                            if now - (values.contentModificationDate?.timeIntervalSince1970 ?? 0) <= 7 * 86400 {
                                let input = part.split(separator: "\n")
                                let safe = input.compactMap { PlaybackDiagnosticSanitizer.exportedLine($0, now: now) }
                                filtered += input.count - safe.count
                                lines += safe.joined()
                            }
                        } catch let error as DiagnosticCollectionFailure { throw error }
                        catch {
                            let error = error as NSError
                            if error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { continue }
                            throw DiagnosticCollectionFailure.playbackUnavailable
                        }
                    }
                    if let performance, !performance.readable {
                        throw performance.status == .invalid ? DiagnosticCollectionFailure.performanceInvalid : .performanceUnavailable
                    }
                    if let remote, !remote.readable {
                        throw remote.status == .invalid ? DiagnosticCollectionFailure.remoteInvalid : .remoteUnavailable
                    }
                    var data = Data("Arrify playback diagnostics; no audio or account information\n".utf8)
                    data.append(Data(lines.utf8))
                    // Plain metadata, not an event: no private Bundle or process identifiers.
                    let rawBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                    let build = !rawBuild.isEmpty && rawBuild.count <= 20 && rawBuild.allSatisfy({ $0.isNumber || $0 == "." }) ? rawBuild : "unknown"
                    let count = lines.split(separator: "\n").count
                    data.append(Data("\nCollection: process=application build=\(build) prepared=\(Int(now)) playback-status=\(count == 0 ? "empty" : "complete") playback-events=\(count) playback-bytes=\(lines.utf8.count) playback-filtered=\(filtered)\n".utf8))
                    if let performance {
                        data.append(Data("\nSanitized MetricKit reports (deferred delivery; collection and receipt timestamps retained):\n".utf8))
                        data.append(performance.data)
                        data.append(Data("\nCollection: performance-status=\(performance.status.rawValue) performance-records=\(performance.count) performance-bytes=\(performance.data.count)\n".utf8))
                    }
                    if let remote {
                        data.append(Data("\nRemote-control diagnostics (best effort; latency buckets 0:<250ms, 1:<1s, 2:<3s, 3:<10s, 4:>=10s):\n".utf8))
                        data.append(remote.data)
                        data.append(Data("\nCollection: remote-status=\(remote.status.rawValue) remote-events=\(remote.count) remote-bytes=\(remote.data.count)\n".utf8))
                    }
                    // Each share owns immutable bytes. Keep a bounded set of snapshots
                    // rather than rewriting the URL already held by a share destination.
                    let snapshots = self.directory.appendingPathComponent("Exports", isDirectory: true)
                    try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
                    var excluded = self.directory
                    var backupValues = URLResourceValues(); backupValues.isExcludedFromBackup = true
                    try excluded.setResourceValues(backupValues)
                    let snapshot = snapshots.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
                    let url = snapshot.appendingPathComponent("Arrify-diagnostics.txt")
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    self.prune()
                    let previous = (try? FileManager.default.contentsOfDirectory(at: snapshots,
                        includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
                    let ordered = previous.filter { $0 != snapshot }.sorted {
                        ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) >
                        ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
                    }
                    for old in ordered.dropFirst(3) { try? FileManager.default.removeItem(at: old) }
                    continuation.resume(returning: url)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.flushGeneration &+= 1; self.flushScheduled = false
                self.pendingLines.removeAll(); self.pendingBytes = 0
                try? FileManager.default.removeItem(at: self.directory)
                self.directoryReady = false; self.lastWriteFailed = false
                continuation.resume()
            }
        }
    }
}

struct PlaybackDiagnosticsView: View {
    @AppStorage("playbackDiagnostics") private var enabled = false
    @Environment(\.scenePhase) private var phase
    @State private var exportURL: URL?
    @State private var preparedAt: Date?
    @State private var preparing = false
    @State private var sharedReport: DiagnosticShareReport?
    @State private var error: String?
    var body: some View {
        Form {
            #if DEBUG
            Toggle("Record detailed playback diagnostics", isOn: $enabled)
                .onChange(of: enabled) {
                    PlaybackDiagnostics.configure(active: phase == .active)
                    PlaybackDiagnostics.record("recording-enabled")
                }
            #endif
            Text("Basic command and recovery events are retained locally. Detailed playback recording is available only in internal development builds. After a problem, prepare and share the report. Logs stay on this device and contain timing and UI events, not song titles, audio, passwords, or server addresses. Events expire after seven days and use at most 256 KB. MetricKit adds up to 256 KB of sanitized performance reports from the last seven days. Remote-control diagnostics add at most 64 coarse events and 16 KB. These reports arrive on Apple’s schedule and are not live monitoring. Up to four prepared reports are kept locally for sharing and expire after seven days. Nothing is uploaded automatically.")
                .font(.footnote)
            Button("Prepare diagnostic report") {
                guard !preparing, sharedReport == nil else { return }
                preparing = true
                Task {
                    defer { preparing = false }
                    do {
                        let performance = await PerformanceDiagnostics.archive.collect()
                        let remote = await RemoteControlDiagnostics.export()
                        let url = try await PlaybackDiagnostics.writer.export(performance: performance, remote: remote)
                        exportURL = url; preparedAt = Date(); error = nil
                    } catch let failure as DiagnosticCollectionFailure {
                        self.error = "Diagnostic collection failed (\(failure.rawValue)). Any previously prepared report is unchanged. Please try again."
                    } catch { self.error = "Could not prepare diagnostics. Any previously prepared report is unchanged. Please try again." }
                }
            }.disabled(preparing || sharedReport != nil).accessibilityIdentifier("exportPlaybackDiagnostics")
            if let exportURL {
                if let preparedAt { Text("Report prepared \(preparedAt.formatted(date: .abbreviated, time: .standard)).").font(.footnote) }
                Button("Share diagnostic report") { sharedReport = DiagnosticShareReport(url: exportURL) }
                    .disabled(preparing || sharedReport != nil)
                    .accessibilityIdentifier("sharePlaybackDiagnostics")
            }
            Button("Delete diagnostics", role: .destructive) {
                guard !preparing, sharedReport == nil else { return }
                preparing = true; exportURL = nil; preparedAt = nil
                enabled = false
                PlaybackDiagnostics.configure(active: false)
                Task {
                    defer { preparing = false }
                    await PlaybackDiagnostics.writer.clear(); await PerformanceDiagnostics.archive.clear(); await RemoteControlDiagnostics.clear()
                }
            }.disabled(preparing || sharedReport != nil)
            if let error { Text(error).foregroundStyle(.orange) }
        }.navigationTitle("Playback diagnostics")
        // A Form row can be recycled during layout/observation updates. Keep the
        // presentation owner and its immutable item identity on the screen itself.
        // SwiftUI hosts a popover on iPad and a modal sheet on compact devices.
        .popover(item: $sharedReport, attachmentAnchor: .point(.topTrailing)) { report in
            DiagnosticShareSheet(url: report.url) { failed in
                guard sharedReport?.id == report.id else { return }
                sharedReport = nil
                if failed { error = "Could not share diagnostics. The prepared report is still available; please try again." }
            }
            .presentationCompactAdaptation(.sheet)
        }
    }
}

private struct DiagnosticShareReport: Identifiable {
    let id = UUID()
    let url: URL
}

/// Configure once per presentation. Playback and scene updates must not replace
/// the activity controller or change the file while a destination is being chosen.
private struct DiagnosticShareSheet: UIViewControllerRepresentable {
    let url: URL
    let completion: @MainActor @Sendable (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.view.accessibilityIdentifier = "diagnosticShareSheet"
        controller.completionWithItemsHandler = { _, _, _, error in
            let failed = error != nil
            Task { @MainActor in completion(failed) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
