import Foundation
import Observation
import ArrifyCore

/// Bounded temporary read-ahead, scoped to this signed-in app lifetime.
/// Downloads go to disk, are size-checked, and are never counted as ready early.
@MainActor @Observable final class AudioCache {
    private struct Entry { let key: String; let url: URL; let bytes: Int }
    private var files: [Int: Entry] = [:]
    private var protectedFiles: Set<URL> = []
    private var retiredFiles: [URL: Int] = [:]
    private var bypassedFiles: Set<URL> = []
    private let directory: URL
    private let downloadSessions: [URLSession]
    private let download: @Sendable (URL, Bool, Bool) async throws -> (URL, URLResponse)
    private(set) var plan = PredictiveCachePlan()
    private var cellularPrefetch = false
    private var coverageItems: [MediaItem] = []
    private var coverageMetadata: [Int: MediaItem] = [:]
    private var coverageRevision = UUID()
    // Display evidence only; this never authorizes playback or a download.
    private struct CoverageWindow {
        var proof: AuthorizedQueueWindow
        let profile: String
        func ids(matching current: PlaybackState) -> [Int]? {
            guard let verified = proof.expanding(current),
                  let track = current.currentTrackId, let upcoming = current.upcomingTrackIds else { return nil }
            let ids = [track] + (verified.upcomingTrackIds ?? [])
            return ids.starts(with: [track] + upcoming) ? ids : nil
        }
    }
    private var coverageWindow: CoverageWindow?
    struct CoverageKey: Hashable {
        let metadata: UUID
        let owner: String?
        let epoch: Int?
        let revision: Int?
        let current: Int?
        let play: Int?
        let order: [Int]?
        let repeatMode: String?
        let positionBucket: Double
        let duration: Double
        let bytes: Int
    }
    // Current manifest priority followed by retained files from older windows.
    // A shorter manifest changes download eligibility, not completed-file lifetime.
    private var order: [Int] = []
    private static let maximumEntries = 64
    private let freeSpace: () -> Int64?
    private let uptime: () -> TimeInterval
    private struct FailedTransfer {
        let key: String
        let bytes: Int
        let attempts: Int
        let retryAfter: TimeInterval
    }
    // Temporary, representation-scoped retry history. A slow large file must
    // not restart from zero every scheduler pass and starve later small files.
    private var failedTransfers: [Int: FailedTransfer] = [:]
    private var lastNetworkPath: ResiliencePath?
    private var lastRecoveryAdmission = -Double.infinity
    private var generation = UUID()
    private var fillGeneration = UUID()
    private struct Download {
        let key: String
        let id: Int
        let bytes: Int
        let token: UUID
        let task: Task<Void, Never>
    }
    // Cancellation is a request, not completion. Retain this slot and its byte
    // reservation until the worker has disposed of any partial download.
    private var activeDownload: Download?
    private var wantedDownloadKeys: Set<String> = []
    var reservedBytes: Int { activeDownload?.bytes ?? 0 }
    private(set) var startupPending = false
    var items: [BufferEntry] = []
    var downloadedBytes: Int { files.values.reduce(0) { $0 + $1.bytes } + retiredFiles.values.reduce(0, +) }
    init(download: (@Sendable (URL) async throws -> (URL, URLResponse))? = nil,
         requestDownload: (@Sendable (URLRequest, Bool) async throws -> (URL, URLResponse))? = nil,
         freeSpace: @escaping () -> Int64? = {
             if let value = (try? URL(fileURLWithPath: NSTemporaryDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage { return value }
             return ((try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory()))?[.systemFreeSize] as? NSNumber)?.int64Value
         },
         onTransfer: @escaping @Sendable (Int64, Double) -> Void = { _, _ in },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         maintenance: CacheStartupMaintenance = .shared) {
        self.freeSpace = freeSpace
        self.uptime = uptime
        directory = maintenance.makeAudioDirectory()
        if let download {
            downloadSessions = []
            self.download = { url, _, _ in try await download(url) }
        } else {
            let execute: @Sendable (URLRequest, Bool) async throws -> (URL, URLResponse)
            if let requestDownload {
                downloadSessions = []; execute = requestDownload
            } else {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.urlCache = nil; configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = 180; configuration.httpMaximumConnectionsPerHost = 1
                configuration.allowsConstrainedNetworkAccess = false
                let session = URLSession(configuration: configuration, delegate: CacheMetrics(policy: .none, transfer: onTransfer), delegateQueue: nil)
                configuration.multipathServiceType = .handover
                let handover = URLSession(configuration: configuration, delegate: CacheMetrics(policy: .handover, transfer: onTransfer), delegateQueue: nil)
                downloadSessions = [session, handover]
                execute = { request, multipath in try await (multipath ? handover : session).download(for: request) }
            }
            self.download = { url, multipath, cellular in
                var request = URLRequest(url: url)
                request.allowsCellularAccess = cellular
                request.allowsExpensiveNetworkAccess = cellular
                request.allowsConstrainedNetworkAccess = false
                request.networkServiceType = .background
                return try await execute(request, multipath)
            }
        }

    }
    // Invalidation releases the metrics delegate and callback resources. Pausing
    // prefetch only cancels tasks; it must keep this reusable session alive.
    deinit { for session in downloadSessions { session.invalidateAndCancel() } }
    func configure(_ value: PredictiveCachePlan, cellular: Bool) {
        let revokedCellular = cellularPrefetch && !cellular
        plan = value; cellularPrefetch = cellular
        if !value.allowDownloads || revokedCellular { pausePrefetch() }
        trimToBudget()
        if let active = activeDownload, downloadedBytes + active.bytes > value.byteLimit {
            active.task.cancel(); update(active.id, state: "budget")
        }
    }
    private func trimToBudget() {
        for id in order.reversed() where downloadedBytes > plan.byteLimit {
            guard let entry = files[id], !protectedFiles.contains(entry.url) else { continue }
            files.removeValue(forKey: id); retire(entry)
            update(id, state: "budget")
        }
    }
    func coverage(current: Int?, position: Double, currentDuration: Double, queue: [Int]? = nil) -> Double {
        guard let current else { return 0 }
        let ids: [Int]
        if let queue { ids = queue }
        else {
            guard let index = coverageItems.firstIndex(where: { $0.trackId == current }) else { return 0 }
            ids = Array(coverageItems.dropFirst(index).map(\.trackId))
        }
        guard ids.first == current else { return 0 }
        let durations = ids.enumerated().map { index, id in index == 0 && currentDuration.isFinite && currentDuration > 0 ? currentDuration : coverageMetadata[id]?.durationSeconds }
        let ready = ids.map { id in
            guard let media = coverageMetadata[id], let entry = files[id] else { return false }
            return entry.key == key(media) && file(for: media) != nil
        }
        return CachedAudioCoverage.seconds(durations: durations, ready: ready, position: position)
    }
    func coverage(state: PlaybackState?, position: Double, currentDuration: Double) -> Double {
        guard let state, let current = state.currentTrackId else { return 0 }
        let verified = coverageWindow?.ids(matching: state)
        // A compact heartbeat can preserve an already verified queue through
        // PlaybackState.merging. It cannot establish a new queue by itself.
        guard !state.partial || verified != nil else { return 0 }
        let ids: [Int]
        if state.repeatMode == "one" { ids = [current] }
        else if let verified { ids = verified }
        else { ids = [current] + (state.upcomingTrackIds ?? []) }
        return coverage(current: current, position: position, currentDuration: currentDuration, queue: ids)
    }
    /// Readiness admission uses verified local representations, independent of
    /// optional duration metadata. Compact state cannot invent a queue proof.
    func readyPrefixCount(state: PlaybackState?) -> Int {
        guard let state, let current = state.currentTrackId else { return 0 }
        let verified = coverageWindow?.ids(matching: state)
        guard !state.partial || verified != nil else { return 0 }
        let ids = state.repeatMode == "one" ? [current] : verified ?? [current] + (state.upcomingTrackIds ?? [])
        return ids.prefix(Self.maximumEntries).prefix { id in
            guard let media = coverageMetadata[id] else { return false }
            return file(for: media) != nil
        }.count
    }
    func coverageKey(state: PlaybackState?, position: Double, currentDuration: Double) -> CoverageKey {
        CoverageKey(metadata: coverageRevision, owner: state?.ownerDeviceId, epoch: state?.ownerEpoch,
                    revision: state?.queueRevision, current: state?.currentTrackId, play: state?.playId,
                    order: state?.upcomingTrackIds, repeatMode: state?.repeatMode,
                    positionBucket: position.isFinite ? floor(max(0, position) / 15) : 0,
                    duration: currentDuration.isFinite ? max(0, currentDuration) : 0, bytes: downloadedBytes)
    }
    func rememberCoverage(_ manifest: Manifest, state: PlaybackState) {
        updateCoverageMetadata(manifest.items)
        if state.partial {
            // Preserve only an existing exact proof after compact-heartbeat
            // merging; a partial state cannot create or expand authorization.
            guard let previous = coverageWindow, let ids = previous.ids(matching: state),
                  manifest.ownerEpoch == state.ownerEpoch, manifest.queueRevision == state.queueRevision,
                  let prefix = manifest.queueTrackIds, !prefix.isEmpty,
                  (prefix.count == manifest.windowCount || prefix == ids), ids.starts(with: prefix),
                  prefix.allSatisfy({ id in manifest.items.contains { $0.trackId == id } }),
                  manifest.items.allSatisfy({ $0.profile == previous.profile }) else { coverageWindow = nil; return }
            return
        }
        guard let proof = AuthorizedQueueWindow(manifest: manifest, state: state),
              let verified = proof.expanding(state),
              let current = verified.currentTrackId, let profile = manifest.items.first?.profile,
              manifest.items.allSatisfy({ $0.profile == profile }) else { coverageWindow = nil; return }
        let ids = [current] + (verified.upcomingTrackIds ?? [])
        if let previous = coverageWindow, let previousIDs = previous.ids(matching: state), previous.profile == profile,
           previousIDs.starts(with: ids), ids.count == manifest.windowCount {
            // A requested four-item refresh is not evidence that the unchanged
            // revision's previously verified longer queue has been removed.
            return
        }
        coverageWindow = CoverageWindow(proof: proof, profile: profile)
    }
    func witnessedCoverageNext(from before: PlaybackState, to after: PlaybackState) {
        // Forward only a transition the player actually performed. The same
        // strict witness used for playback validates epoch/order/revision; file
        // residence and revision arithmetic alone never extend this display.
        coverageWindow?.proof.witnessedNext(from: before, to: after)
    }
    private func updateCoverageMetadata(_ media: [MediaItem]) {
        coverageMetadata = coverageMetadata.filter { files[$0.key] != nil }
        for var item in media.prefix(Self.maximumEntries) {
            if item.durationSeconds == nil, item.sourceRevision != nil,
               let previous = coverageMetadata[item.trackId], key(previous) == key(item),
               previous.sizeBytes == item.sizeBytes { item.durationSeconds = previous.durationSeconds }
            coverageMetadata[item.trackId] = item
        }
        coverageRevision = UUID()
    }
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
        trimToBudget()
    }
    private func retire(_ entry: Entry) {
        if protectedFiles.contains(entry.url) { retiredFiles[entry.url] = entry.bytes }
        else { try? FileManager.default.removeItem(at: entry.url); bypassedFiles.remove(entry.url) }
    }
    /// A playback failure doesn't prove damaged bytes. Bypass this instance for
    /// recovery, retain it while installed, and let capacity pressure retire it.
    func bypass(_ id: Int, matching url: URL) {
        guard files[id]?.url == url else { return }
        bypassedFiles.insert(url)
        coverageRevision = UUID()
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
        failedTransfers = [:]
        lastNetworkPath = nil; lastRecoveryAdmission = -Double.infinity
        activeDownload?.task.cancel(); wantedDownloadKeys = []
        files = [:]; items = []; coverageItems = []; coverageMetadata = [:]; coverageWindow = nil
        coverageRevision = UUID(); order = []; protectedFiles = []; retiredFiles = [:]; bypassedFiles = []
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func prioritizePlaybackStartup() {
        startupPending = true
        pausePrefetch()
    }
    /// The player has already verified a complete local successor. Pause new
    /// scheduling, but do not discard a useful transfer to protect nonexistent
    /// streaming traffic. The caller supplies the witnessed remaining queue.
    func prioritizeCachedTransition(keeping ids: Set<Int>) {
        startupPending = true
        fillGeneration = UUID()
        if let active = activeDownload, ids.contains(active.id) {
            wantedDownloadKeys = [active.key]
        } else {
            activeDownload?.task.cancel()
            wantedDownloadKeys = []
        }
    }
    /// Switching to a book releases network work without discarding music already on disk.
    func pausePrefetch() {
        fillGeneration = UUID()
        if activeDownload != nil { PlaybackDiagnostics.event("cache-download-cancelled reason=priority pending=1") }
        activeDownload?.task.cancel(); wantedDownloadKeys = []
        for index in items.indices where items[index].state == "downloading" { items[index].state = "queued" }
    }
    func playbackStarted() { startupPending = false }
    /// A genuinely different eligible path may recover a failed transfer. Keep
    /// its failure history and rate-limit these admissions across path flapping.
    @discardableResult func networkChanged(_ path: ResiliencePath) -> Bool {
        guard path != lastNetworkPath else { return false }
        lastNetworkPath = path
        let now = uptime()
        guard plan.allowDownloads, !path.constrained,
              ![.unknown, .unavailable].contains(path.interface),
              now - lastRecoveryAdmission >= 30,
              let id = order.first(where: { id in
                  guard let failure = failedTransfers[id], let media = coverageMetadata[id] else { return false }
                  return failure.retryAfter > now && media.state == "ready" &&
                      failure.key == key(media) && failure.bytes == media.sizeBytes
              }),
              let previous = failedTransfers[id] else { return false }
        lastRecoveryAdmission = now
        failedTransfers[id] = FailedTransfer(key: previous.key, bytes: previous.bytes,
            attempts: previous.attempts, retryAfter: now)
        return true
    }
    func fill(_ manifest: Manifest, api: APIClient, prioritizing ids: [Int]? = nil, position: Double = 0, currentDuration: Double = 0, onReady: (() async -> Void)? = nil) async {
        guard !startupPending, plan.allowDownloads else { return }
        let epoch = generation
        let pass = UUID(); fillGeneration = pass
        let preferred = ids ?? []
        var seen: Set<Int> = []
        let ordered = (preferred.compactMap { id in manifest.items.first { $0.trackId == id } } + manifest.items).filter { seen.insert($0.trackId).inserted }
        let requested = ordered.map(\.trackId)
        let wanted = Set(requested)
        order = requested + order.filter { !wanted.contains($0) && files[$0] != nil }
        coverageItems = ordered
        updateCoverageMetadata(ordered)
        let window = Array(ordered.prefix(min(Self.maximumEntries, max(0, plan.windowCount))))
        var covered = 0.0
        func completedSeconds(_ item: MediaItem, index: Int) -> Double {
            let duration = item.durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                ?? (index == 0 ? currentDuration : 0)
            guard duration.isFinite, duration > 0 else { return 0 }
            return max(0, duration - (index == 0 ? position : 0))
        }
        let wantedKeys = Set(window.map { key($0) })
        wantedDownloadKeys = wantedKeys
        if let active = activeDownload, !wantedKeys.contains(active.key) { active.task.cancel() }
        // An installed item that leaves the queue keeps its existing retirement
        // lifetime. Other complete files remain reusable until capacity is needed.
        for id in Array(files.keys) where !wanted.contains(id) && protectedFiles.contains(files[id]!.url) {
            if let old = files.removeValue(forKey: id) { retire(old) }
        }
        trimToBudget()
        items = window.map { item in
            let ready = file(for: item) != nil
            return BufferEntry(id: item.trackId, loadedBytes: ready ? files[item.trackId]!.bytes : 0,
                               totalBytes: min(256 * 1024 * 1024, max(0, item.sizeBytes ?? 0)), state: ready ? "ready" : "queued")
        }
        for (index, item) in window.enumerated() {
            guard index < plan.windowCount else { return }
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled, plan.allowDownloads, !startupPending else { return }
            // A prediction target counts completed usable files, never a long
            // unavailable/oversized/failed candidate that prevented later work.
            if let target = plan.targetSeconds, covered >= target {
                items = Array(items.prefix(index)); return
            }
            if file(for: item) != nil { covered += completedSeconds(item, index: index); await onReady?(); continue }
            guard item.state == "ready", let size = item.sizeBytes, size > 0 else { continue }
            guard size <= 256 * 1024 * 1024 else { update(item.trackId, state: "oversized"); continue }
            let cacheKey = key(item)
            // Keep cached lookup above this wait: playback must never join a
            // speculative transfer. All fill passes share one real worker,
            // including useful work retained after a reorder and cancellation
            // that the downloader has not acknowledged yet.
            while let active = activeDownload {
                await active.task.value
                guard epoch == generation, fillGeneration == pass, !Task.isCancelled,
                      plan.allowDownloads, !startupPending, index < plan.windowCount else { return }
            }
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled,
                  plan.allowDownloads, !startupPending, wantedDownloadKeys.contains(cacheKey) else { return }
            if file(for: item) != nil { covered += completedSeconds(item, index: index); await onReady?(); continue }
            if let failure = failedTransfers[item.trackId], failure.key == cacheKey,
               failure.bytes == size, uptime() < failure.retryAfter {
                update(item.trackId, state: "retrying")
                continue
            }
            guard canDownload(bytes: size, id: item.trackId) else {
                // A large file may not fit while a later smaller one can still
                // satisfy the same reserve. Every candidate is admitted anew.
                continue
            }
            do {
                update(item.trackId, state: "downloading")
                let token = UUID()
                let task = Task { [weak self] in
                    guard let self else { return }
                    defer { if self.activeDownload?.token == token { self.activeDownload = nil } }
                    do {
                        try Task.checkCancellation()
                        let remote = try await api.mediaURL(item)
                        let (temporary, response) = try await self.downloadOnAvailableRoute(remote, api: api,
                            generation: epoch, key: cacheKey, token: token, bytes: size, id: item.trackId)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        guard self.downloadIsCurrent(epoch: epoch, key: cacheKey, token: token) else { return }
                        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                              (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.intValue == size else { throw APIError.invalidResponse }
                        guard self.downloadedBytes + size <= self.plan.byteLimit,
                              self.files.count + self.retiredFiles.count < Self.maximumEntries else {
                            self.update(item.trackId, state: "budget"); return
                        }
                        // The temporary file is already on disk; require the
                        // remaining reserve without charging its size twice.
                        guard let available = self.freeSpace(), available >= 128 * 1024 * 1024 else {
                            self.update(item.trackId, state: "storage-full"); return
                        }
                        let suffix = item.mimeType == "audio/flac" || item.mimeType == "audio/x-flac" ? ".flac" : item.mimeType == "audio/mpeg" ? ".mp3" : item.mimeType == "audio/mp4" ? ".m4a" : ["audio/wav", "audio/x-wav", "audio/wave"].contains(item.mimeType ?? "") ? ".wav" : ".audio"
                        let target = self.directory.appendingPathComponent(UUID().uuidString + suffix)
                        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temporary.path)
                        try FileManager.default.moveItem(at: temporary, to: target)
                        if let old = self.files[item.trackId] { self.retire(old) }
                        self.files[item.trackId] = Entry(key: cacheKey, url: target, bytes: size)
                        self.failedTransfers.removeValue(forKey: item.trackId)
                        self.update(item.trackId, state: "ready", bytes: size)
                        PlaybackDiagnostics.event("cache-download-ready bytes=\(size)")
                    } catch {
                        guard self.downloadIsCurrent(epoch: epoch, key: cacheKey, token: token),
                              !RequestCancellation.matches(error) else { return }
                        self.deferFailedTransfer(id: item.trackId, key: cacheKey, bytes: size)
                        self.update(item.trackId, state: "retrying")
                        PlaybackDiagnostics.event("cache-download-failed \(DiagnosticError.fields(error))")
                    }
                }
                // No await separates admission, reservation and publication.
                activeDownload = Download(key: cacheKey, id: item.trackId, bytes: size, token: token, task: task)
                await task.value
            }
            // Cancellation of a stale queue reader does not cancel a useful
            // current/next download. reset() and window eviction do cancel it.
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled else { return }
            if file(for: item) != nil { covered += completedSeconds(item, index: index); await onReady?() }
        }
    }
    private func downloadIsCurrent(epoch: UUID, key: String, token: UUID) -> Bool {
        generation == epoch && activeDownload?.token == token && wantedDownloadKeys.contains(key) &&
            !Task.isCancelled && plan.allowDownloads
    }
    private func deferFailedTransfer(id: Int, key: String, bytes: Int) {
        let previous = failedTransfers[id]
        let attempts = previous?.key == key && previous?.bytes == bytes ? min(6, (previous?.attempts ?? 0) + 1) : 1
        let delay = min(900.0, 30 * pow(2, Double(attempts - 1)))
        failedTransfers[id] = FailedTransfer(key: key, bytes: bytes, attempts: attempts, retryAfter: uptime() + delay)
        if failedTransfers.count > Self.maximumEntries,
           let oldest = failedTransfers.min(by: { $0.value.retryAfter < $1.value.retryAfter })?.key {
            failedTransfers.removeValue(forKey: oldest)
        }
        PlaybackDiagnostics.event("cache-deferred reason=transfer-failure attempt=\(attempts) seconds=\(Int(delay))")
    }
    private func canDownload(bytes: Int, id: Int) -> Bool {
        guard bytes <= plan.byteLimit else { update(id, state: "budget"); return false }
        guard var available = freeSpace() else {
            update(id, state: "storage-full"); PlaybackDiagnostics.event("cache-deferred reason=storage"); return false
        }
        let reserve = Int64(128 * 1024 * 1024) + Int64(bytes)
        // Admit in queue order. Old unrequested files are last in `order` and
        // leave first; only later-priority requested files may then be reclaimed.
        // Never evict a nearer ready song merely to download a farther one.
        if let index = order.firstIndex(of: id) {
            let candidates = order.dropFirst(index + 1).reversed().compactMap { candidate -> (Int, Entry)? in
                guard let entry = files[candidate], !protectedFiles.contains(entry.url) else { return nil }
                return (candidate, entry)
            }
            let reclaimable = candidates.reduce(0) { $0 + $1.1.bytes }
            // Do not discard usable music if even reclaiming every eligible
            // file cannot admit this item alongside protected/nearer content.
            guard downloadedBytes - reclaimable + bytes <= plan.byteLimit,
                  files.count + retiredFiles.count - candidates.count < Self.maximumEntries else {
                update(id, state: "budget"); return false
            }
            guard available + Int64(reclaimable) >= reserve else {
                update(id, state: "storage-full"); return false
            }
            for (candidate, entry) in candidates {
                if downloadedBytes + bytes <= plan.byteLimit,
                   files.count + retiredFiles.count < Self.maximumEntries,
                   available >= reserve { break }
                files.removeValue(forKey: candidate); retire(entry)
                update(candidate, state: "budget")
                guard let remaining = freeSpace() else {
                    update(id, state: "storage-full"); return false
                }
                available = remaining
            }
        }
        guard downloadedBytes + bytes <= plan.byteLimit,
              files.count + retiredFiles.count < Self.maximumEntries else { update(id, state: "budget"); return false }
        guard available >= reserve else {
            update(id, state: "storage-full"); PlaybackDiagnostics.event("cache-deferred reason=storage"); return false
        }
        return true
    }
    private func downloadOnAvailableRoute(_ url: URL, api: APIClient, generation epoch: UUID,
                                         key: String, token: UUID, bytes: Int, id: Int) async throws -> (URL, URLResponse) {
        var transfer: APIClient.MediaTransferObservation?
        func validate() throws {
            guard downloadIsCurrent(epoch: epoch, key: key, token: token), canDownload(bytes: bytes, id: id) else { throw CancellationError() }
        }
        do {
            try validate()
            let permitted = await api.permitsMediaMultipath(url)
            try validate()
            let multipath = NetworkResilienceSettings.current.multipath && permitted && !ProcessInfo.processInfo.isLowPowerModeEnabled
            PlaybackDiagnostics.event("cache-download-start bytes=\(bytes)")
            transfer = try await api.beginMediaTransfer(url)
            try validate()
            let result = try await download(url, multipath, cellularPrefetch)
            if let response = result.1 as? HTTPURLResponse, [502, 503, 504].contains(response.statusCode) {
                try? FileManager.default.removeItem(at: result.0)
                throw APIError.rejected(status: response.statusCode, code: "stream_unavailable", message: "Stream unavailable")
            }
            return result
        } catch {
            guard downloadIsCurrent(epoch: epoch, key: key, token: token), !RequestCancellation.matches(error) else { throw CancellationError() }
            // The download is an idempotent GET. Alternate origins still require the pinned server proof.
            let evidence: APIClient.MediaRetryEvidence?
            if error is URLError { evidence = .transportFailure }
            else if case APIError.rejected(let status, _, _) = error, (500...599).contains(status) {
                evidence = .serverResponse(statusCode: status)
            } else { evidence = nil }
            guard ReadRecovery.delay(error, attempt: 0) != nil,
                  let alternate = try await api.alternateMediaURL(url, evidence: evidence, transfer: transfer) else { throw error }
            try validate()
            PlaybackDiagnostics.event("cache-download-route-retry")
            let permitted = await api.permitsMediaMultipath(alternate)
            try validate()
            let multipath = NetworkResilienceSettings.current.multipath && permitted && !ProcessInfo.processInfo.isLowPowerModeEnabled
            return try await download(alternate, multipath, cellularPrefetch)
        }
    }
    private func update(_ id: Int, state: String, bytes: Int = 0) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state; items[index].loadedBytes = bytes
    }
}

private final class CacheMetrics: NSObject, URLSessionTaskDelegate, Sendable {
    let policy: RequestMultipathPolicy
    let transfer: @Sendable (Int64, Double) -> Void
    init(policy: RequestMultipathPolicy, transfer: @escaping @Sendable (Int64, Double) -> Void) { self.policy = policy; self.transfer = transfer }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        for event in NetworkDiagnosticMetrics.events(task: task, metrics: metrics, source: "cache", configured: policy) { PlaybackDiagnostics.writer.record(event) }
        guard task.error == nil else { return }
        for value in metrics.transactionMetrics where !value.isProxyConnection {
            if let start = value.responseStartDate, let end = value.responseEndDate {
                transfer(value.countOfResponseBodyBytesReceived, end.timeIntervalSince(start))
            }
        }
    }
}


/// Process-owned disposable maintenance. Bulk I/O never executes on the caller's
/// actor, and every live audio instance is beneath the root pruning excludes.
final class CacheStartupMaintenance: @unchecked Sendable {
    static let shared = CacheStartupMaintenance()
    private static let processNamespace = UUID().uuidString
    let audioRoot: URL
    let artworkRoot: URL
    private let temporaryRoot: URL
    private let cachesRoot: URL
    private let queue = DispatchQueue(label: "Arrify.cache-startup-maintenance", qos: .utility)
    private let lock = NSLock()
    private var audioClaimed = false
    private var artworkClaimed = false
    private let enumerate: @Sendable (URL, @Sendable (URL) -> Void) -> Void
    private let remove: @Sendable (URL) -> Void

    init(temporaryRoot: URL = FileManager.default.temporaryDirectory,
         cachesRoot: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0],
         enumerate: @escaping @Sendable (URL, @Sendable (URL) -> Void) -> Void = CacheStartupMaintenance.enumerateCandidates,
         remove: @escaping @Sendable (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }) {
        self.temporaryRoot = temporaryRoot.standardizedFileURL
        self.cachesRoot = cachesRoot.standardizedFileURL
        audioRoot = temporaryRoot.appendingPathComponent("arrify-audio-" + Self.processNamespace, isDirectory: true).standardizedFileURL
        artworkRoot = cachesRoot.appendingPathComponent("ArrifyArtwork-v3", isDirectory: true)
        self.enumerate = enumerate; self.remove = remove
    }
    func makeAudioDirectory() -> URL {
        // Unique children are never adopted/reused. Creating this one empty
        // directory is independent of old-cache enumeration/deletion.
        let directory = audioRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lock.lock(); let schedule = !audioClaimed; audioClaimed = true; lock.unlock()
        if schedule { queue.async { [self] in pruneAudio() } }
        return directory
    }
    func retireLegacyArtwork() {
        lock.lock(); let schedule = !artworkClaimed; artworkClaimed = true; lock.unlock()
        if schedule {
            queue.async { [self] in
                // Exact obsolete thumbnail stores only; no account/current data.
                for version in [1, 2] {
                    remove(cachesRoot.appendingPathComponent("ArrifyArtwork-v\(version)", isDirectory: true))
                }
            }
        }
    }
    private func pruneAudio() {
        enumerate(temporaryRoot) { [self] candidate in
            let candidate = candidate.standardizedFileURL
            let name = candidate.lastPathComponent
            guard candidate.deletingLastPathComponent().path == temporaryRoot.path,
                  candidate.path != audioRoot.path, name.hasPrefix("arrify-audio-"),
                  UUID(uuidString: String(name.dropFirst("arrify-audio-".count))) != nil,
                  let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return }
            remove(candidate)
        }
    }
    private static func enumerateCandidates(_ root: URL, visit: @Sendable (URL) -> Void) {
        guard let entries = FileManager.default.enumerator(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        // Stream the complete top level: a once-owned job must not permanently
        // strand stale media behind unrelated entries or an arbitrary count cap.
        while true {
            let more = autoreleasepool {
                guard let url = entries.nextObject() as? URL else { return false }
                visit(url)
                return true
            }
            if !more { return }
        }
    }
    /// A test/maintenance drain; constructors and playback never await this.
    func waitForIdle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}
