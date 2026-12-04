import Foundation
import Observation
import ArrifyCore

/// A small disposable read-ahead window, scoped to this signed-in app lifetime.
/// Downloads go to disk, are size-checked, and are never counted as ready early.
@MainActor @Observable final class AudioCache {
    private struct Entry { let key: String; let url: URL; let bytes: Int }
    private var files: [Int: Entry] = [:]
    private var protectedFiles: Set<URL> = []
    private var retiredFiles: [URL: Int] = [:]
    private var bypassedFiles: Set<URL> = []
    private let directory: URL
    private let downloadSession: URLSession?
    private let download: @Sendable (URL) async throws -> (URL, URLResponse)
    private static var didPrune = false
    private var generation = UUID()
    private var fillGeneration = UUID()
    private var downloadTokens: [String: UUID] = [:]
    private var downloads: [String: Task<Void, Never>] = [:]
    private(set) var startupPending = false
    var items: [BufferEntry] = []
    var downloadedBytes: Int { items.reduce(0) { $0 + $1.loadedBytes } }
    init(download: (@Sendable (URL) async throws -> (URL, URLResponse))? = nil) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrify-audio-" + UUID().uuidString, isDirectory: true)
        if let download {
            downloadSession = nil
            self.download = download
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil; configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 180; configuration.httpMaximumConnectionsPerHost = 1
            let session = URLSession(configuration: configuration, delegate: CacheMetrics(), delegateQueue: nil)
            downloadSession = session
            self.download = { url in try await session.download(from: url) }
        }
        // A force-quit may leave disposable files; never retain another session's audio.
        if !Self.didPrune, let old = try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil) {
            for folder in old where folder.lastPathComponent.hasPrefix("arrify-audio-") { try? FileManager.default.removeItem(at: folder) }
        }
        Self.didPrune = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    // Invalidation releases the metrics delegate and callback resources. Pausing
    // prefetch only cancels tasks; it must keep this reusable session alive.
    deinit { downloadSession?.invalidateAndCancel() }
    private func key(_ item: MediaItem) -> String { "\(item.trackId):\(item.sourceRevision ?? ""):\(item.profile)" }
    func file(for item: MediaItem) -> URL? {
        guard let entry = files[item.trackId] else { return nil }
        guard entry.key == key(item) else { invalidate(item.trackId); return nil }
        guard let bytes = try? FileManager.default.attributesOfItem(atPath: entry.url.path)[.size] as? NSNumber,
              bytes.intValue == entry.bytes else { invalidate(item.trackId); return nil }
        return bypassedFiles.contains(entry.url) ? nil : entry.url
    }
    /// AVFoundation may reopen an asset later (including after a route change).
    /// Keep files referenced by installed items until those items are replaced.
    func protect(_ urls: Set<URL>) {
        protectedFiles = urls
        for url in Array(retiredFiles.keys) where !urls.contains(url) {
            try? FileManager.default.removeItem(at: url)
            retiredFiles.removeValue(forKey: url); bypassedFiles.remove(url)
        }
    }
    private func retire(_ entry: Entry) {
        if protectedFiles.contains(entry.url) { retiredFiles[entry.url] = entry.bytes }
        else { try? FileManager.default.removeItem(at: entry.url); bypassedFiles.remove(entry.url) }
    }
    /// A playback failure doesn't prove damaged bytes. Bypass this instance for
    /// recovery, retain it while installed, and let normal window eviction retire it.
    func bypass(_ id: Int, matching url: URL) {
        guard files[id]?.url == url else { return }
        bypassedFiles.insert(url)
        PlaybackDiagnostics.event("cache-bypassed reason=playback-failure")
    }
    func invalidate(_ id: Int, matching url: URL? = nil) {
        if let url, files[id]?.url != url { return }
        if let entry = files.removeValue(forKey: id) { retire(entry) }
        update(id, state: "retrying")
    }
    func reset() {
        generation = UUID(); fillGeneration = UUID()
        startupPending = false
        for task in downloads.values { task.cancel() }; downloads = [:]; downloadTokens = [:]
        files = [:]; items = []; protectedFiles = []; retiredFiles = [:]; bypassedFiles = []
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func prioritizePlaybackStartup() {
        startupPending = true
        pausePrefetch()
    }
    /// Switching to a book releases network work without discarding music already on disk.
    func pausePrefetch() {
        fillGeneration = UUID()
        if !downloads.isEmpty { PlaybackDiagnostics.event("cache-download-cancelled reason=priority pending=\(downloads.count)") }
        for task in downloads.values { task.cancel() }
        downloads = [:]; downloadTokens = [:]
        for index in items.indices where items[index].state == "downloading" { items[index].state = "queued" }
    }
    func playbackStarted() { startupPending = false }
    func fill(_ manifest: Manifest, api: APIClient, prioritizing ids: [Int]? = nil, onReady: (() async -> Void)? = nil) async {
        guard !startupPending else { return }
        let epoch = generation
        let pass = UUID(); fillGeneration = pass
        let ordered = ids.map { ids in ids.compactMap { id in manifest.items.first { $0.trackId == id } } } ?? manifest.items
        let window = Array(ordered.prefix(4)); let wanted = Set(window.map(\.trackId))
        let wantedKeys = Set(window.map { key($0) })
        for key in Array(downloads.keys) where !wantedKeys.contains(key) { downloads.removeValue(forKey: key)?.cancel(); downloadTokens.removeValue(forKey: key) }
        for id in Array(files.keys) where !wanted.contains(id) {
            if let old = files.removeValue(forKey: id) { retire(old) }
        }
        items = window.map { item in
            let ready = file(for: item) != nil
            return BufferEntry(id: item.trackId, loadedBytes: ready ? files[item.trackId]!.bytes : 0,
                               totalBytes: min(256 * 1024 * 1024, max(0, item.sizeBytes ?? 0)), state: ready ? "ready" : "queued")
        }
        for item in window {
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled else { return }
            if file(for: item) != nil { await onReady?(); continue }
            guard item.state == "ready", let size = item.sizeBytes, size > 0 else { continue }
            guard size <= 256 * 1024 * 1024 else { update(item.trackId, state: "oversized"); continue }
            guard files.values.reduce(0, { $0 + $1.bytes }) + retiredFiles.values.reduce(0, +) + size <= 512 * 1024 * 1024 else { update(item.trackId, state: "budget"); continue }
            let cacheKey = key(item)
            if downloads[cacheKey] == nil {
                update(item.trackId, state: "downloading")
                let token = UUID(); downloadTokens[cacheKey] = token
                downloads[cacheKey] = Task { [weak self] in
                    guard let self else { return }
                    defer { if self.downloadTokens[cacheKey] == token { self.downloads.removeValue(forKey: cacheKey); self.downloadTokens.removeValue(forKey: cacheKey) } }
                    do {
                        try Task.checkCancellation()
                        let remote = try await api.mediaURL(item)
                        try Task.checkCancellation()
                        PlaybackDiagnostics.event("cache-download-start bytes=\(size)")
                        let (temporary, response) = try await self.downloadOnAvailableRoute(remote, api: api, generation: epoch)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        guard self.generation == epoch, self.downloadTokens[cacheKey] == token, !Task.isCancelled else { return }
                        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                              (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.intValue == size else { throw APIError.invalidResponse }
                        let suffix = item.mimeType == "audio/flac" || item.mimeType == "audio/x-flac" ? ".flac" : item.mimeType == "audio/mpeg" ? ".mp3" : item.mimeType == "audio/mp4" ? ".m4a" : ["audio/wav", "audio/x-wav", "audio/wave"].contains(item.mimeType ?? "") ? ".wav" : ".audio"
                        let target = self.directory.appendingPathComponent(UUID().uuidString + suffix)
                        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temporary.path)
                        try FileManager.default.moveItem(at: temporary, to: target)
                        if let old = self.files[item.trackId] { self.retire(old) }
                        self.files[item.trackId] = Entry(key: cacheKey, url: target, bytes: size)
                        self.update(item.trackId, state: "ready", bytes: size)
                        PlaybackDiagnostics.event("cache-download-ready bytes=\(size)")
                    } catch {
                        guard self.generation == epoch, self.downloadTokens[cacheKey] == token, !Task.isCancelled else { return }
                        self.update(item.trackId, state: "retrying")
                        PlaybackDiagnostics.event("cache-download-failed \(DiagnosticError.fields(error))")
                    }
                }
            }
            // Cancellation of a stale queue reader does not cancel a useful
            // current/next download. reset() and window eviction do cancel it.
            await downloads[cacheKey]?.value
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled else { return }
            if file(for: item) != nil { await onReady?() }
        }
    }
    private func downloadOnAvailableRoute(_ url: URL, api: APIClient, generation epoch: UUID) async throws -> (URL, URLResponse) {
        do {
            let result = try await download(url)
            if let response = result.1 as? HTTPURLResponse, [502, 503, 504].contains(response.statusCode) {
                try? FileManager.default.removeItem(at: result.0)
                throw APIError.rejected(status: response.statusCode, code: "stream_unavailable", message: "Stream unavailable")
            }
            return result
        } catch {
            guard generation == epoch, !Task.isCancelled, !RequestCancellation.matches(error) else { throw CancellationError() }
            // The download is an idempotent GET. Alternate origins still require the pinned server proof.
            guard ReadRecovery.delay(error, attempt: 0) != nil,
                  let alternate = try await api.alternateMediaURL(url) else { throw error }
            guard generation == epoch, !Task.isCancelled else { throw CancellationError() }
            PlaybackDiagnostics.event("cache-download-route-retry")
            return try await download(alternate)
        }
    }
    private func update(_ id: Int, state: String, bytes: Int = 0) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state; items[index].loadedBytes = bytes
    }
}

private final class CacheMetrics: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        for event in NetworkDiagnosticMetrics.events(task: task, metrics: metrics, source: "cache") { PlaybackDiagnostics.writer.record(event) }
    }
}
