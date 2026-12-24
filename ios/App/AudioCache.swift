import Foundation
import Observation
import ArrifyCore

/// Bounded read-ahead. Completed bytes can survive restart in an account scope.
/// Downloads go to disk, are size-checked, and are never counted as ready early.
@MainActor @Observable final class AudioCache {
    private struct Entry { let key: String; let url: URL; let bytes: Int; let media: MediaItem }
    private var files: [Int: Entry] = [:]
    private var protectedFiles: Set<URL> = []
    private var retiredFiles: [URL: Int] = [:]
    private var bypassedFiles: Set<URL> = []
    private var lastMisses: [Int: String] = [:]
    private var scheduledKeys: [Int: String] = [:]
    private var directory: URL
    private let maintenance: CacheStartupMaintenance
    private let persistence: MusicCachePersistence
    private var persistenceScope: String?
    private var savedPlayback: MusicCacheSnapshot.Playback?
    private var persistenceRevoked = false
    private var restoreTicket = UUID()
    private var persistenceRestoring = false
    private let resumable: CacheResumableDownloads?
    private let transferMeasurement: @Sendable (Int64, Double, UUID) -> Void
    private var measurementTicket = UUID()
    private var partialEligibility: Set<String> = []
    private var manifestOwnerEpoch: Int?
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
        let requestedPlayback: UUID?
        let task: Task<Void, Never>
    }
    // Cancellation is a request, not completion. Retain this slot and its byte
    // reservation until the worker has disposed of any partial download.
    private var activeDownload: Download?
    private var wantedDownloadKeys: Set<String> = []
    var reservedBytes: Int {
        (activeDownload?.bytes ?? 0) + Int(resumable?.reservation(excluding: activeDownload?.key) ?? 0)
    }
    private var mediaStartupPending = false
    private var commandPriority: UUID?
    private var priorityDeferredUntil = -Double.infinity
    var startupPending: Bool { mediaStartupPending || commandPriority != nil }
    var items: [BufferEntry] = []
    var onStatusChange: (@MainActor () -> Void)?
    var downloadedBytes: Int { files.values.reduce(0) { $0 + $1.bytes } + retiredFiles.values.reduce(0, +) }
    init(download: (@Sendable (URL) async throws -> (URL, URLResponse))? = nil,
         requestDownload: (@Sendable (URLRequest, Bool) async throws -> (URL, URLResponse))? = nil,
         freeSpace: @escaping () -> Int64? = {
             if let value = (try? URL(fileURLWithPath: NSTemporaryDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage { return value }
             return ((try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory()))?[.systemFreeSize] as? NSNumber)?.int64Value
         },
         onTransfer: @escaping @Sendable (Int64, Double, UUID) -> Void = { _, _, _ in },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         maintenance: CacheStartupMaintenance = .shared,
         resumableDownloads: CacheResumableDownloads? = nil,
         persistence: MusicCachePersistence = MusicCachePersistence()) {
        self.persistence = persistence
        self.maintenance = maintenance
        self.transferMeasurement = onTransfer
        self.freeSpace = freeSpace
        self.uptime = uptime
        directory = maintenance.makeAudioDirectory()
        resumable = resumableDownloads ?? (download == nil && requestDownload == nil ? CacheResumableDownloads() : nil)
        if let download {
            downloadSessions = []
            self.download = { url, _, _ in try await download(url) }
        } else {
            let execute: @Sendable (URLRequest, Bool) async throws -> (URL, URLResponse)
            if let requestDownload {
                downloadSessions = []; execute = requestDownload
            } else {
                // Production uses the reusable resumable bridge below. Keep
                // existing injected download/requestDownload paths unchanged.
                downloadSessions = []
                execute = { _, _ in throw APIError.invalidResponse }
            }
            self.download = { url, multipath, cellular in
                var request = URLRequest(url: url)
                request.setValue("prefetch", forHTTPHeaderField: "X-Arrify-Work")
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
    deinit { resumable?.shutdown(); for session in downloadSessions { session.invalidateAndCancel() } }
    /// Called after credentials were restored locally, before polling/downloads.
    /// No server request or token refresh is required to reopen completed files.
    func restorePersistence(scope: String, isCurrent: @MainActor () -> Bool = { true }) async -> MusicCacheSnapshot.Playback? {
        guard isCurrent() else { return nil }
        guard !scope.isEmpty, persistenceScope != scope else { return savedPlayback }
        if persistenceScope != nil { reset() }
        let ticket = UUID(); restoreTicket = ticket
        generation = UUID(); pausePrefetch()
        persistenceRestoring = true
        defer { if restoreTicket == ticket { persistenceRestoring = false } }
        let token = generation
        let snapshot = await persistence.restore(scope: scope)
        guard generation == token, restoreTicket == ticket, isCurrent(), persistence.canAdopt(scope: scope),
              !Task.isCancelled else { return nil }
        directory = persistence.directory(scope: scope); persistenceScope = scope
        files = [:]; coverageMetadata = [:]; order = []
        for file in snapshot?.files ?? [] {
            files[file.media.trackId] = Entry(key: key(file.media), url: directory.appendingPathComponent(file.name), bytes: file.bytes, media: file.media)
            coverageMetadata[file.media.trackId] = file.media
            order.append(file.media.trackId)
        }
        savedPlayback = snapshot?.playback
        persistenceRevoked = snapshot?.denied ?? false
        coverageRevision = UUID()
        onStatusChange?()
        PlaybackDiagnostics.event("cache-restored files=\(files.count) bytes=\(downloadedBytes)")
        return savedPlayback
    }
    func rememberPlayback(_ value: MusicCacheSnapshot.Playback?) {
        guard !persistenceRevoked else { return }
        savedPlayback = value
        persistCompletedFiles()
    }
    @discardableResult func revokePersistedPlayback() -> Bool {
        guard !persistenceRevoked else { return true }
        persistenceRevoked = true; savedPlayback = nil
        if let scope = persistenceScope {
            let fenced = persistence.revoke(scope: scope)
            persistCompletedFiles()
            return fenced
        }
        return true
    }
    @discardableResult func forgetPlaybackCheckpoint() -> Bool {
        guard savedPlayback != nil else { return true }
        savedPlayback = nil
        if let scope = persistenceScope {
            let fenced = persistence.invalidatePlayback(scope: scope)
            persistCompletedFiles()
            return fenced
        }
        return true
    }
    func confirmPersistedPlayback() {
        persistenceRevoked = false
        if let scope = persistenceScope { persistence.confirm(scope: scope) }
    }
    private func persistCompletedFiles() {
        guard let scope = persistenceScope else { return }
        let records = order.compactMap { id -> MusicCacheSnapshot.File? in
            guard let entry = files[id], !bypassedFiles.contains(entry.url) else { return nil }
            let media = entry.media
            guard let revision = media.sourceRevision, !revision.isEmpty else { return nil }
            return .init(name: entry.url.lastPathComponent, media: media.localCacheMetadata(), bytes: entry.bytes)
        }
        persistence.save(MusicCacheSnapshot(files: records, playback: savedPlayback), scope: scope)
    }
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
        if downloadedBytes + (activeDownload?.bytes ?? 0) + Int(resumable?.reservation(excluding: activeDownload?.key) ?? 0) > plan.byteLimit { resumable?.dropPartial() }
        for id in order.reversed() where downloadedBytes > plan.byteLimit {
            guard let entry = files[id], !protectedFiles.contains(entry.url) else { continue }
            files.removeValue(forKey: id); retire(entry)
            rememberMiss(id, reason: "evicted-budget")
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
        var metadataChanged = false
        for var item in media.prefix(Self.maximumEntries) {
            if item.durationSeconds == nil, item.sourceRevision != nil,
               let previous = coverageMetadata[item.trackId], key(previous) == key(item),
               previous.sizeBytes == item.sizeBytes { item.durationSeconds = previous.durationSeconds }
            coverageMetadata[item.trackId] = item
            if let entry = files[item.trackId], entry.key != key(item), matchesLegacy(entry, item),
               lookup(item).url != nil {
                files[item.trackId] = Entry(key: key(item), url: entry.url, bytes: entry.bytes, media: item.localCacheMetadata())
                metadataChanged = true
            } else if let entry = files[item.trackId], entry.key == key(item),
                      item.sizeBytes == entry.bytes, let incoming = item.track, incoming.id == item.trackId {
                // Research can add/correct/remove a year without changing audio.
                // Refresh only display metadata for these exact completed bytes.
                var metadata = entry.media
                if var retained = metadata.track {
                    guard retained.id == item.trackId, retained.releaseYear != incoming.releaseYear else { continue }
                    retained.releaseYear = incoming.releaseYear
                    metadata.track = retained
                } else {
                    metadata.track = item.localCacheMetadata().track
                }
                files[item.trackId] = Entry(key: entry.key, url: entry.url, bytes: entry.bytes, media: metadata)
                metadataChanged = true
            }
        }
        if metadataChanged { persistCompletedFiles() }
        coverageRevision = UUID()
        onStatusChange?()
    }
    private func key(_ item: MediaItem) -> String { "\(item.trackId):\(item.sourceRevision ?? ""):\(item.profile)" }
    private func matchesLegacy(_ entry: Entry, _ item: MediaItem) -> Bool {
        guard let revision = item.sourceRevision, !revision.isEmpty,
              let legacy = item.legacySourceRevision, !legacy.isEmpty,
              entry.media.profile == item.profile, item.sizeBytes == entry.bytes else { return false }
        return entry.media.sourceRevision == legacy
    }
    private func matchesStoredLegacy(_ entry: Entry, _ item: MediaItem) -> Bool {
        // A persisted playback checkpoint may still name the previous version
        // scheme. Keep the server-proven alias with the canonical local receipt.
        guard let legacy = entry.media.legacySourceRevision, !legacy.isEmpty,
              entry.media.profile == item.profile, item.sizeBytes == entry.bytes else { return false }
        return item.sourceRevision == legacy
    }
    /// Representation metadata for completed bytes, including files retained
    /// across a short manifest refresh. Callers must separately establish the
    /// authorized current song/ordered queue; this never grants a new queue.
    func completedMedia(_ id: Int) -> MediaItem? {
        guard let item = files[id]?.media, file(for: item) != nil else { return nil }
        return item
    }
    /// One eligibility check backs both playback and the readiness display.
    /// Presentation uses the read-only result; playback may retire missing bytes.
    private func lookup(_ item: MediaItem) -> (url: URL?, reason: String?) {
        guard let entry = files[item.trackId] else { return (nil, lastMisses[item.trackId] ?? "not-cached") }
        guard entry.media.profile == item.profile else { return (nil, "quality-changed") }
        guard entry.key == key(item) || matchesLegacy(entry, item) || matchesStoredLegacy(entry, item) else { return (nil, "revision-changed") }
        guard let bytes = try? FileManager.default.attributesOfItem(atPath: entry.url.path)[.size] as? NSNumber else {
            return (nil, "file-missing")
        }
        guard bytes.intValue == entry.bytes else { return (nil, "size-mismatch") }
        guard !bypassedFiles.contains(entry.url) else { return (nil, "bypassed") }
        return (entry.url, nil)
    }
    func file(for item: MediaItem) -> URL? {
        let result = lookup(item)
        if result.reason == "file-missing" || result.reason == "size-mismatch" {
            invalidate(item.trackId)
            rememberMiss(item.trackId, reason: result.reason!)
        }
        return result.url
    }
    private func rememberMiss(_ id: Int, reason: String) {
        if lastMisses[id] == nil, lastMisses.count >= Self.maximumEntries, let old = lastMisses.keys.first {
            lastMisses.removeValue(forKey: old)
        }
        lastMisses[id] = reason
    }
    /// Missing manifest metadata cannot revoke previously authenticated bytes.
    /// A known changed representation must still match its own completed file.
    func playbackMedia(_ id: Int, preferred: MediaItem?) -> MediaItem? {
        let candidate = preferred ?? coverageMetadata[id]
        if let candidate, let revision = candidate.sourceRevision, !revision.isEmpty { return candidate }
        guard let completed = completedMedia(id), candidate.map({ $0.profile == completed.profile }) ?? true else { return nil }
        return completed
    }
    func traceLookup(_ media: MediaItem?, purpose: String) {
        let reason = media.map { lookup($0).reason ?? "ready" } ?? "metadata-missing"
        var detail = ""
        if reason == "revision-changed", let media, let entry = files[media.trackId] {
            // Bounded source fingerprints distinguish a source change from
            // missing metadata without exposing songs or media addresses.
            func fingerprint(_ revision: String?) -> String {
                guard let revision, revision.count == 64,
                      revision.allSatisfy({ "0123456789abcdef".contains($0) }) else { return "unknown" }
                return String(revision.prefix(12))
            }
            detail = " cached-revision=\(fingerprint(entry.media.sourceRevision)) requested-revision=\(fingerprint(media.sourceRevision)) same-size=\(media.sizeBytes == entry.bytes)"
        }
        PlaybackDiagnostics.event("cache-lookup purpose=\(purpose) reason=\(reason)\(detail)")
    }
    /// Queue-aligned status is independent of the last scheduling pass. Never
    /// label the old fill window as Current/Next after an offline transition.
    func statusItems(state: PlaybackState?, profile: String) -> [BufferEntry] {
        guard let state, let current = state.currentTrackId else { return [] }
        let verified = coverageWindow?.ids(matching: state)
        guard !state.partial || verified != nil else { return [] }
        let ids = state.repeatMode == "one" ? [current] : verified ?? [current] + (state.upcomingTrackIds ?? [])
        return ids.prefix(Self.maximumEntries).map { id in
            let preferred = coverageMetadata[id]
            let media: MediaItem?
            if let preferred, let revision = preferred.sourceRevision, !revision.isEmpty { media = preferred }
            else if let completed = files[id]?.media, preferred.map({ $0.profile == completed.profile }) ?? true { media = completed }
            else { media = nil }
            let local = media.flatMap { $0.profile == profile ? lookup($0).url : nil }
            let scheduled = items.first { $0.id == id }
            let sameRepresentation = media.map { scheduledKeys[id] == key($0) && $0.profile == profile } ?? false
            let phase = sameRepresentation ? scheduled?.state : nil
            return BufferEntry(id: id, loadedBytes: local != nil ? files[id]?.bytes ?? 0 : (phase == "downloading" ? scheduled?.loadedBytes ?? 0 : 0),
                totalBytes: min(256 * 1024 * 1024, max(0, local != nil ? files[id]?.bytes ?? 0 : media?.sizeBytes ?? 0)),
                state: local != nil ? "ready" : (phase == "ready" ? "retrying" : phase ?? "queued"))
        }
    }
    /// The UI represents occurrences; the existing server report represents
    /// unique resident files and must never count repeated songs twice.
    func bufferItems(state: PlaybackState?, profile: String) -> [BufferEntry] {
        var seen: Set<Int> = []
        return statusItems(state: state, profile: profile).filter { seen.insert($0.id).inserted }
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
        persistCompletedFiles()
    }
    /// A playback failure doesn't prove damaged bytes. Bypass this instance for
    /// recovery, retain it while installed, and let capacity pressure retire it.
    func bypass(_ id: Int, matching url: URL) {
        guard files[id]?.url == url else { return }
        bypassedFiles.insert(url)
        update(id, state: "retrying")
        persistCompletedFiles()
        coverageRevision = UUID()
        PlaybackDiagnostics.event("cache-bypassed reason=playback-failure")
    }
    func invalidate(_ id: Int, matching url: URL? = nil) {
        if let url, files[id]?.url != url { return }
        if let entry = files.removeValue(forKey: id) { retire(entry) }
        rememberMiss(id, reason: "invalidated")
        update(id, state: "retrying")
    }
    func reset() {
        restoreTicket = UUID()
        persistenceRestoring = false
        if let scope = persistenceScope { persistence.clear(scope: scope) }
        else { try? FileManager.default.removeItem(at: directory) }
        persistenceScope = nil; savedPlayback = nil; persistenceRevoked = false
        measurementTicket = UUID()
        resumable?.revoke(); partialEligibility = []; manifestOwnerEpoch = nil
        generation = UUID(); fillGeneration = UUID()
        mediaStartupPending = false; commandPriority = nil; priorityDeferredUntil = -Double.infinity
        failedTransfers = [:]
        lastNetworkPath = nil; lastRecoveryAdmission = -Double.infinity
        activeDownload?.task.cancel(); wantedDownloadKeys = []
        lastMisses = [:]; scheduledKeys = [:]
        files = [:]; items = []; coverageItems = []; coverageMetadata = [:]; coverageWindow = nil
        coverageRevision = UUID(); order = []; protectedFiles = []; retiredFiles = [:]; bypassedFiles = []
        // Persistent cleanup is ordered with pending saves off the main actor.
        // Reuse a fresh temporary namespace until credentials are configured.
        directory = maintenance.makeAudioDirectory()
        onStatusChange?()
    }
    func prioritizePlaybackStartup() {
        mediaStartupPending = true
        pausePrefetch()
    }
    /// The player has already verified a complete local successor. Pause new
    /// scheduling, but do not discard a useful transfer to protect nonexistent
    /// streaming traffic. The caller supplies the witnessed remaining queue.
    func prioritizeCachedTransition(keeping ids: Set<Int>) {
        mediaStartupPending = true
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
    /// An output handoff revokes the old grant/partial, unlike an ordinary
    /// cached skip. Keep complete files and the active slot until it drains.
    func revokePrefetchAuthorization() {
        guard manifestOwnerEpoch != nil || !partialEligibility.isEmpty || !wantedDownloadKeys.isEmpty else { return }
        pausePrefetch()
        resumable?.revoke()
        partialEligibility = []; manifestOwnerEpoch = nil
    }
    /// A command can wait for state/ownership without a new media item yet.
    /// Its token must not release a newer command or an unrelated media startup.
    func prioritizePlaybackCommand(_ token: UUID, retainingActiveDownload: Bool) {
        commandPriority = token
        if retainingActiveDownload {
            fillGeneration = UUID()
            wantedDownloadKeys = activeDownload.map { [$0.key] } ?? []
        } else { pausePrefetch() }
    }
    func permitsRequestedPlayback(_ token: UUID) -> Bool {
        !mediaStartupPending && commandPriority == token
    }
    func cancelRequestedPlayback(_ token: UUID) {
        guard let active = activeDownload, active.requestedPlayback == token else { return }
        // Keep the real worker/reservation until it drains, but do not join it
        // when the server is ready to authorize streaming the requested song.
        fillGeneration = UUID(); wantedDownloadKeys.remove(active.key); active.task.cancel()
    }
    func requestedPlaybackRetryDelay(for media: MediaItem, token: UUID) -> TimeInterval? {
        guard permitsRequestedPlayback(token), let failure = failedTransfers[media.trackId],
              failure.key == key(media), failure.bytes == media.sizeBytes else { return nil }
        return max(0, failure.retryAfter - uptime())
    }
    func finishPlaybackCommand(_ token: UUID) {
        if commandPriority == token { commandPriority = nil }
    }
    func playbackStarted() { mediaStartupPending = false }
    /// A genuinely different eligible path may recover a failed transfer. Keep
    /// its failure history and rate-limit these admissions across path flapping.
    @discardableResult func networkChanged(_ path: ResiliencePath, measurementTicket: UUID? = nil) -> Bool {
        if let measurementTicket { self.measurementTicket = measurementTicket }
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
    func fill(_ manifest: Manifest, api: APIClient, prioritizing ids: [Int]? = nil, position: Double = 0, currentDuration: Double = 0,
              requestedPlayback: (token: UUID, trackId: Int)? = nil, onReady: (() async -> Void)? = nil) async {
        func admissionIsCurrent() -> Bool {
            if let request = requestedPlayback { return permitsRequestedPlayback(request.token) }
            return !startupPending
        }
        guard !persistenceRestoring, admissionIsCurrent(), plan.allowDownloads, uptime() >= priorityDeferredUntil else { return }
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
        // Explicit Next can need one newly witnessed successor while earlier
        // cached acknowledgements drain. This is the requested media, not a
        // permission to restart the rest of the speculative window.
        let eligible = requestedPlayback.map { request in ordered.filter { $0.trackId == request.trackId } } ?? ordered
        let window = Array(eligible.prefix(min(Self.maximumEntries, max(0, plan.windowCount))))
        var covered = 0.0
        func completedSeconds(_ item: MediaItem, index: Int) -> Double {
            let duration = item.durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                ?? (index == 0 ? currentDuration : 0)
            guard duration.isFinite, duration > 0 else { return 0 }
            return max(0, duration - (index == 0 ? position : 0))
        }
        let wantedKeys = Set(window.map { key($0) })
        if manifestOwnerEpoch != manifest.ownerEpoch { resumable?.revoke() }
        manifestOwnerEpoch = manifest.ownerEpoch
        partialEligibility = wantedKeys
        resumable?.retainOnly(wantedKeys, capacity: Int64(max(0, plan.byteLimit - downloadedBytes)))
        wantedDownloadKeys = wantedKeys
        if let active = activeDownload, !wantedKeys.contains(active.key) { active.task.cancel() }
        // A shorter manifest only changes download eligibility. In particular,
        // keep installed successors discoverable after their AVPlayerItems are
        // released. Actual budget pressure, replacement or invalid bytes retire
        // completed files; omission from a response does not.
        trimToBudget()
        scheduledKeys = Dictionary(window.map { ($0.trackId, key($0)) }, uniquingKeysWith: { first, _ in first })
        items = window.map { item in
            let ready = file(for: item) != nil
            return BufferEntry(id: item.trackId, loadedBytes: ready ? files[item.trackId]!.bytes : 0,
                               totalBytes: min(256 * 1024 * 1024, max(0, item.sizeBytes ?? 0)), state: ready ? "ready" : "queued")
        }
        for (index, item) in window.enumerated() {
            guard index < plan.windowCount, uptime() >= priorityDeferredUntil else { return }
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled, plan.allowDownloads, admissionIsCurrent() else { return }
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
                      plan.allowDownloads, admissionIsCurrent(), index < plan.windowCount else { return }
            }
            guard epoch == generation, fillGeneration == pass, !Task.isCancelled,
                  plan.allowDownloads, admissionIsCurrent(), wantedDownloadKeys.contains(cacheKey) else { return }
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
                            generation: epoch, key: cacheKey, token: token, bytes: size, id: item.trackId, media: item)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        guard self.downloadIsCurrent(epoch: epoch, key: cacheKey, token: token) else { return }
                        guard let http = response as? HTTPURLResponse,
                              http.statusCode == 200 || (http.statusCode == 206 && self.resumable != nil),
                              (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.intValue == size else { throw APIError.invalidResponse }
                        guard self.downloadedBytes + Int(self.resumable?.reservation(excluding: cacheKey) ?? 0) + size <= self.plan.byteLimit,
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
                        self.files[item.trackId] = Entry(key: cacheKey, url: target, bytes: size, media: item)
                        self.persistCompletedFiles()
                        self.lastMisses.removeValue(forKey: item.trackId)
                        self.failedTransfers.removeValue(forKey: item.trackId)
                        self.update(item.trackId, state: "ready", bytes: size)
                        PlaybackDiagnostics.event("cache-download-ready bytes=\(size)")
                    } catch {
                        guard self.downloadIsCurrent(epoch: epoch, key: cacheKey, token: token),
                              !RequestCancellation.matches(error) else { return }
                        if let deferral = error as? CachePlaybackPriorityDeferral {
                            self.deferForPlaybackPriority(id: item.trackId, key: cacheKey, bytes: size, seconds: deferral.seconds)
                            self.update(item.trackId, state: "retrying")
                        } else {
                            self.deferFailedTransfer(id: item.trackId, key: cacheKey, bytes: size)
                            self.update(item.trackId, state: "retrying")
                            PlaybackDiagnostics.event("cache-download-failed \(DiagnosticError.fields(error))")
                        }
                    }
                }
                // No await separates admission, reservation and publication.
                activeDownload = Download(key: cacheKey, id: item.trackId, bytes: size, token: token, requestedPlayback: requestedPlayback?.token, task: task)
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
    private func deferForPlaybackPriority(id: Int, key: String, bytes: Int, seconds: TimeInterval) {
        priorityDeferredUntil = max(priorityDeferredUntil, uptime() + seconds)
        let previous = failedTransfers[id]
        let attempts = previous?.key == key && previous?.bytes == bytes ? previous?.attempts ?? 0 : 0
        failedTransfers[id] = FailedTransfer(key: key, bytes: bytes, attempts: attempts,
            retryAfter: uptime() + seconds)
        if failedTransfers.count > Self.maximumEntries,
           let oldest = failedTransfers.min(by: { $0.value.retryAfter < $1.value.retryAfter })?.key {
            failedTransfers.removeValue(forKey: oldest)
        }
        PlaybackDiagnostics.event("cache-deferred reason=priority seconds=\(Int(seconds.rounded(.up)))")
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
        let representation = coverageMetadata[id].map { key($0) }
        let partialBytes = Int(resumable?.reservation(excluding: representation) ?? 0)
        guard bytes <= plan.byteLimit else { update(id, state: "budget"); return false }
        guard var available = freeSpace() else {
            update(id, state: "storage-full"); PlaybackDiagnostics.event("cache-deferred reason=storage"); return false
        }
        let reserve = Int64(128 * 1024 * 1024) + Int64(bytes)
        // Admit in queue order. Old unrequested files are last in `order` and
        // leave first; only later-priority requested files may then be reclaimed.
        // Never evict a nearer ready song merely to download a farther one.
        if let index = order.firstIndex(of: id) {
            var candidates: [(Int, Entry)] = []
            // A real replacement download may reclaim its older representation
            // when the byte/entry budget requires it. Mere lookup never does.
            if let representation, let old = files[id], (old.key != representation || bypassedFiles.contains(old.url)),
               !protectedFiles.contains(old.url) { candidates.append((id, old)) }
            candidates += order.dropFirst(index + 1).reversed().compactMap { candidate -> (Int, Entry)? in
                guard let entry = files[candidate], !protectedFiles.contains(entry.url) else { return nil }
                return (candidate, entry)
            }
            let reclaimable = candidates.reduce(0) { $0 + $1.1.bytes }
            // Do not discard usable music if even reclaiming every eligible
            // file cannot admit this item alongside protected/nearer content.
            guard downloadedBytes - reclaimable + partialBytes + bytes <= plan.byteLimit,
                  files.count + retiredFiles.count - candidates.count < Self.maximumEntries else {
                update(id, state: "budget"); return false
            }
            guard available + Int64(reclaimable) >= reserve else {
                update(id, state: "storage-full"); return false
            }
            for (candidate, entry) in candidates {
                if downloadedBytes + partialBytes + bytes <= plan.byteLimit,
                   files.count + retiredFiles.count < Self.maximumEntries,
                   available >= reserve { break }
                files.removeValue(forKey: candidate); retire(entry)
                rememberMiss(candidate, reason: "evicted-budget")
                update(candidate, state: "budget")
                guard let remaining = freeSpace() else {
                    update(id, state: "storage-full"); return false
                }
                available = remaining
            }
        }
        guard downloadedBytes + partialBytes + bytes <= plan.byteLimit,
              files.count + retiredFiles.count < Self.maximumEntries else { update(id, state: "budget"); return false }
        guard available >= reserve else {
            update(id, state: "storage-full"); PlaybackDiagnostics.event("cache-deferred reason=storage"); return false
        }
        return true
    }
    private func downloadOnAvailableRoute(_ url: URL, api: APIClient, generation epoch: UUID,
                                         key: String, token: UUID, bytes: Int, id: Int, media: MediaItem) async throws -> (URL, URLResponse) {
        var transferObservation: APIClient.MediaTransferObservation?
        func validate() throws {
            guard downloadIsCurrent(epoch: epoch, key: key, token: token), canDownload(bytes: bytes, id: id) else { throw CancellationError() }
        }
        do {
            try validate()
            let permitted = await api.permitsMediaMultipath(url)
            try validate()
            let multipath = NetworkResilienceSettings.current.multipath && permitted && !ProcessInfo.processInfo.isLowPowerModeEnabled
            PlaybackDiagnostics.event("cache-download-start bytes=\(bytes)")
            let result = try await transfer(url, api: api, multipath: multipath, epoch: epoch, key: key, token: token, media: media, observed: { transferObservation = $0 })
            if let response = result.1 as? HTTPURLResponse,
               let deferred = CachePlaybackPriorityDeferral(response: response) {
                try? FileManager.default.removeItem(at: result.0)
                throw deferred
            }
            if let response = result.1 as? HTTPURLResponse, [502, 503, 504].contains(response.statusCode) {
                try? FileManager.default.removeItem(at: result.0)
                throw APIError.rejected(status: response.statusCode, code: "stream_unavailable", message: "Stream unavailable")
            }
            return result
        } catch {
            guard downloadIsCurrent(epoch: epoch, key: key, token: token), !RequestCancellation.matches(error) else { throw CancellationError() }
            // Deliberate supporting-work admission is not route failure and
            // must never create alternate-route traffic or extend failure backoff.
            if error is CachePlaybackPriorityDeferral { throw error }
            // The download is an idempotent GET. Alternate origins still require the pinned server proof.
            let evidence: APIClient.MediaRetryEvidence?
            if error is URLError { evidence = .transportFailure }
            else if case APIError.rejected(let status, _, _) = error, (500...599).contains(status) {
                evidence = .serverResponse(statusCode: status)
            } else { evidence = nil }
            // Preserve useful progress without hiding a real request outcome.
            // Healthy checkpoint continuations never reach this catch.
            if resumable?.hasPartial(for: key) == true {
                if let evidence, let transferObservation {
                    try await api.recordMediaTransferFailure(transferObservation, evidence: evidence)
                }
                throw error
            }
            guard ReadRecovery.delay(error, attempt: 0) != nil,
                  let alternate = try await api.alternateMediaURL(url, evidence: evidence, transfer: transferObservation) else { throw error }
            try validate()
            PlaybackDiagnostics.event("cache-download-route-retry")
            let permitted = await api.permitsMediaMultipath(alternate)
            try validate()
            let multipath = NetworkResilienceSettings.current.multipath && permitted && !ProcessInfo.processInfo.isLowPowerModeEnabled
            return try await transfer(alternate, api: api, multipath: multipath, epoch: epoch, key: key, token: token, media: media, observed: { transferObservation = $0 })
        }
    }
    private func transfer(_ url: URL, api: APIClient, multipath: Bool, epoch: UUID, key: String,
                          token: UUID, media: MediaItem,
                          observed: @escaping @MainActor (APIClient.MediaTransferObservation) -> Void) async throws -> (URL, URLResponse) {
        guard let resumable else {
            observed(try await api.beginMediaTransfer(url))
            try Task.checkCancellation()
            guard downloadIsCurrent(epoch: epoch, key: key, token: token) else { throw CancellationError() }
            return try await download(url, multipath, cellularPrefetch)
        }
        guard let ownerEpoch = manifestOwnerEpoch, let expected = media.sizeBytes else { throw APIError.invalidResponse }
        let identity = CachePartialIdentity(accountGeneration: epoch, representation: key, ownerEpoch: ownerEpoch,
            playbackDeviceGeneration: epoch, expectedBytes: Int64(expected))
        let expires = media.urlExpires.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        let policy: RequestMultipathPolicy = multipath ? .handover : .none
        let completion = try await resumable.download(originalURL: url, expires: expires, identity: identity,
            staging: directory, multipath: multipath, cellular: cellularPrefetch,
            valid: { [weak self] in
                guard let self else { return false }
                // Intentionally independent of parent Task cancellation and
                // pausePrefetch's wantedKeys reset: pausing need not revoke data.
                return self.generation == epoch && self.activeDownload?.token == token &&
                    self.manifestOwnerEpoch == ownerEpoch && self.partialEligibility.contains(key)
            }, canRetain: { [weak self] reservation in
                guard let self, media.sourceRevision != nil else { return false }
                let capacity = Int64(self.plan.byteLimit), complete = Int64(self.downloadedBytes)
                let other = resumable.reservation(excluding: key)
                guard capacity >= complete, capacity - complete >= other else { return false }
                return reservation <= capacity - complete - other
            }, progress: { [weak self] written, _ in
                Task { @MainActor in
                    guard let self, self.downloadIsCurrent(epoch: epoch, key: key, token: token) else { return }
                    self.update(media.trackId, state: "downloading", bytes: Int(min(max(0, written), Int64(expected))))
                }
            }, beforeAttempt: { actualURL in
                observed(try await api.beginMediaTransfer(actualURL))
            }, metricsForAttempt: { [weak self] in
                let ticket = self?.measurementTicket ?? UUID()
                let admittedPath = self?.lastNetworkPath
                let observer = self?.transferMeasurement
                return { task, metrics in
                    for event in NetworkDiagnosticMetrics.events(task: task, metrics: metrics, source: "cache", configured: policy) {
                        PlaybackDiagnostics.writer.record(event)
                    }
                    // Diagnostic events above retain failed/mixed transport
                    // evidence; only clean successful samples inform policy.
                    guard task.error == nil,
                          let response = task.response as? HTTPURLResponse, [200, 206].contains(response.statusCode),
                          let admittedPath, [.wifi, .wired, .cellular].contains(admittedPath.interface) else { return }
                    let samples = metrics.transactionMetrics.filter { !$0.isProxyConnection }
                    guard !samples.isEmpty, samples.allSatisfy({ value in
                        guard let response = value.response as? HTTPURLResponse else { return false }
                        return [200, 206].contains(response.statusCode) && !value.isMultipath &&
                            value.isCellular == (admittedPath.interface == .cellular) &&
                            value.isExpensive == admittedPath.expensive && value.isConstrained == admittedPath.constrained
                    }) else { return }
                    for value in samples {
                        if let start = value.responseStartDate, let end = value.responseEndDate,
                           end > start, value.countOfResponseBodyBytesReceived > 0 {
                            observer?(value.countOfResponseBodyBytesReceived, end.timeIntervalSince(start), ticket)
                        }
                    }
                }
            })
        return (completion.file, completion.response)
    }
    private func update(_ id: Int, state: String, bytes: Int = 0) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state; items[index].loadedBytes = bytes
        onStatusChange?()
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
