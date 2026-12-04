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
    init(directory: URL, limit: Int = 128 * 1024) { self.directory = directory; self.limit = limit }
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
        prune()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var excluded = directory
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            let current = directory.appendingPathComponent("current.txt")
            let previous = directory.appendingPathComponent("previous.txt")
            let bytes = Data((String(format: "%.3f", timestamp) + " " + event.prefix(512) + "\n").utf8)
            let size = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size + bytes.count > limit {
                try? FileManager.default.removeItem(at: previous)
                if FileManager.default.fileExists(atPath: current.path) { try FileManager.default.moveItem(at: current, to: previous) }
            }
            if !FileManager.default.fileExists(atPath: current.path) { try Data().write(to: current, options: .completeFileProtectionUntilFirstUserAuthentication) }
            let file = try FileHandle(forWritingTo: current)
            defer { try? file.close() }
            try file.seekToEnd(); try file.write(contentsOf: bytes)
        } catch { /* Diagnostics must never interrupt playback. */ }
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
    func export() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.prune(force: true)
                    var data = Data("Arrify playback diagnostics; no audio or account information\n".utf8)
                    for name in ["previous.txt", "current.txt"] {
                        let source = self.directory.appendingPathComponent(name)
                        if let size = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                           (size.fileSize ?? Int.max) <= self.limit,
                           Date().timeIntervalSince(size.contentModificationDate ?? .distantPast) <= 7 * 86400,
                           let part = try? String(contentsOf: source, encoding: .utf8) {
                            data.append(Data(part.split(separator: "\n").compactMap { PlaybackDiagnosticSanitizer.exportedLine($0, now: Date().timeIntervalSince1970) }.joined().utf8))
                        }
                    }
                    let url = self.directory.appendingPathComponent("Arrify-diagnostics.txt")
                    try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    continuation.resume(returning: url)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async { try? FileManager.default.removeItem(at: self.directory); continuation.resume() }
        }
    }
}

struct PlaybackDiagnosticsView: View {
    @AppStorage("playbackDiagnostics") private var enabled = false
    @Environment(\.scenePhase) private var phase
    @State private var exportURL: URL?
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
            Text("Basic command and recovery events are retained locally. Detailed playback recording is available only in internal development builds. After a problem, prepare and share the report. Logs stay on this device and contain timing and UI events, not song titles, audio, passwords, or server addresses. Events expire after seven days and use at most 256 KB. MetricKit adds up to 256 KB of sanitized performance reports from the last seven days. Remote-control diagnostics add at most 64 coarse events and 16 KB. These reports arrive on Apple’s schedule and are not live monitoring. Nothing is uploaded automatically.")
                .font(.footnote)
            Button("Prepare diagnostic report") {
                guard !preparing, sharedReport == nil else { return }
                preparing = true
                Task {
                    defer { preparing = false }
                    do {
                        let url = try await PlaybackDiagnostics.writer.export()
                        let performance = await PerformanceDiagnostics.archive.export()
                        var combined = try Data(contentsOf: url)
                        combined.append(Data("\nSanitized MetricKit reports (deferred delivery; collection and receipt timestamps retained):\n".utf8))
                        combined.append(performance)
                        combined.append(Data("\nRemote-control diagnostics (best effort; latency buckets 0:<250ms, 1:<1s, 2:<3s, 3:<10s, 4:>=10s):\n".utf8))
                        combined.append(await RemoteControlDiagnostics.export())
                        try combined.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        exportURL = url; error = nil
                    } catch { self.error = "Could not prepare diagnostics. Please try again." }
                }
            }.disabled(preparing || sharedReport != nil).accessibilityIdentifier("exportPlaybackDiagnostics")
            if let exportURL {
                Button("Share diagnostic report") { sharedReport = DiagnosticShareReport(url: exportURL) }
                    .disabled(preparing || sharedReport != nil)
                    .accessibilityIdentifier("sharePlaybackDiagnostics")
            }
            Button("Delete diagnostics", role: .destructive) {
                guard !preparing, sharedReport == nil else { return }
                preparing = true; exportURL = nil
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
