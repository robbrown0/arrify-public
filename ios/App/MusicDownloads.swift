import Foundation
import Observation
import CryptoKit
import ArrifyCore

struct MusicDownloadStatus {
    enum Phase: Equatable { case downloaded, downloading, finishing, queued, waitingForPlayback, paused, retrying, interrupted }
    let phase: Phase
    let ready: Int
    let total: Int
    let receivedBytes: Int64
    let totalBytes: Int64
    let message: String?
    var fraction: Double { totalBytes > 0 ? min(1, max(0, Double(receivedBytes) / Double(totalBytes))) : 0 }
    var finished: Bool { phase == .downloaded }
    var canPause: Bool { !finished && phase != .finishing }
    var needsResume: Bool { phase == .paused || phase == .interrupted }
    var title: String {
        switch phase {
        case .downloaded: "Downloaded"
        case .downloading: "Downloading"
        case .finishing: "Finishing download"
        case .queued: "Queued"
        case .waitingForPlayback: "Waiting to download"
        case .paused: "Download paused"
        case .retrying: "Retrying download"
        case .interrupted: "Download interrupted"
        }
    }
    var countLabel: String { "\(ready) of \(total) \(total == 1 ? "song" : "songs")" }
    var sizeLabel: String {
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        if finished { return total }
        return ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file) + " of " + total
    }
    var actionTitle: String { phase == .interrupted ? "Retry download" : needsResume ? "Resume download" : "Pause download" }
}

@MainActor @Observable final class MusicDownloads {
    private let api: APIClient
    private let configuration: @MainActor (String) -> URLSessionConfiguration
    private let base: URL
    private var scope: String?
    private var epoch = UUID()
    private var authority: MusicDownloadAuthority?
    private var disk: MusicDownloadFiles?
    private var delegate: MusicDownloadDelegate?
    private var session: URLSession?
    private var scheduler: Task<Void, Never>?
    private var scheduling = UUID()
    private var retryTask: Task<Void, Never>?
    private var individualTask: Task<Void, Never>?
    private var pauseIntents: [String: Bool] = [:]
    private var pauseSequence: UInt64 = 0
    private var userPausing: [String: Task<Data?, Never>] = [:]
    private var playbackCheckpointTask: Task<Void, Never>?
    private var playbackCheckpointIdentity: String?
    private(set) var savedPlayback: DownloadedMusicCheckpoint?
    private var pending: [DownloadedSong] = []
    private var pendingIndex = 0
    private var active: [String: (song: DownloadedSong, task: URLSessionDownloadTask)] = [:]
    private var finishing: Set<String> = []
    private var receipts: [String: MusicDownloadedFile] = [:]
    private(set) var readyTrackIDs: Set<Int> = []
    private var protectedKeys: Set<String> = []
    private var knownSongs: [String: DownloadedSong] = [:]
    private var desiredKeys: Set<String> = []
    private var needsPrune = false
    private var policyCanceled: Set<String> = []
    private var explicitPriorities: Set<UUID> = []
    private var deferNonessential = false
    private var failures: [String: Int] = [:]
    private var retryAfter: [String: Date] = [:]
    private struct Checkpoint {
        let data: Data
        let ticket: MusicDownloadDelegate.Ticket
        let created: Date
    }
    private var checkpoints: [String: Checkpoint] = [:]
    private var observations: [String: APIClient.MediaTransferObservation] = [:]
    private(set) var collections: [String: MusicDownloadCollection] = [:]
    private(set) var preparing: Set<String> = []
    private(set) var preparingSongs: Set<Int> = []
    private(set) var progress: [String: (Int64, Int64)] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading = false
    var allowCellular = UserDefaults.standard.bool(forKey: "musicDownloads.allowCellular") {
        didSet {
            guard oldValue != allowCellular else { return }
            UserDefaults.standard.set(allowCellular, forKey: "musicDownloads.allowCellular")
            // Opaque resume data retains the original request flags. Recreate
            // tasks when policy changes instead of relabeling old requests.
            checkpoints.removeAll()
            scheduling = UUID(); scheduler?.cancel(); scheduler = nil
            for (attempt, value) in active { policyCanceled.insert(attempt); value.task.cancel() }
            failures.removeAll(); retryAfter.removeAll(); errors.removeAll()
            rebuildPending(); schedule()
        }
    }
    init(api: APIClient, root: URL = URL.applicationSupportDirectory.appending(path: "MusicDownloads"),
         configuration: @escaping @MainActor (String) -> URLSessionConfiguration = { URLSessionConfiguration.background(withIdentifier: $0) }) {
        self.api = api; self.base = root; self.configuration = configuration
    }
    var sortedCollections: [MusicDownloadCollection] { collections.values.sorted { $0.savedAt > $1.savedAt } }
    var baseDirectory: URL { base }
    var storedBytes: Int64 { receipts.values.reduce(0) { $0 + $1.sizeBytes } }
    var transferring: Bool { !active.isEmpty || !preparing.isEmpty || !finishing.isEmpty }
    func collection(for source: LibrarySource) -> MusicDownloadCollection? { collections[Self.key(source)] }
    static let individualSource = LibrarySource(kind: "tracks", id: "downloaded-songs")
    var individualCollection: MusicDownloadCollection? { collection(for: Self.individualSource) }
    func hasIndividualDownload(_ trackID: Int) -> Bool { individualCollection?.songs.contains { $0.id == trackID } == true }
    func isDownloaded(_ trackID: Int) -> Bool { readyTrackIDs.contains(trackID) }
    static func key(_ source: LibrarySource) -> String {
        SHA256.hash(data: Data((source.kind + "\n" + source.id).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func readyCount(_ collection: MusicDownloadCollection) -> Int { collection.songs.filter { receipts[$0.key] != nil }.count }
    func complete(_ collection: MusicDownloadCollection) -> Bool { readyCount(collection) == collection.songs.count }
    func isReady(_ song: DownloadedSong) -> Bool { receipts[song.key] != nil }
    /// Presentation follows actual transfer state. A scheduled automatic retry
    /// is not a user pause, and a failed request does not prove a network outage.
    func status(_ collection: MusicDownloadCollection) -> MusicDownloadStatus {
        // At most two active/finishing transfers; avoid allocating a large key
        // set or repeatedly scanning a long playlist on each progress update.
        let transferring = Set(active.values.map { $0.song.key }).union(finishing)
        var ready = 0, hasActiveTransfer = false, hasRetry = false, interrupted = false
        var allRemainingFinishing = true
        var total: Int64 = 0, received: Int64 = 0
        var failureMessage: String?
        for song in collection.songs {
            total += song.sizeBytes
            if isReady(song) { ready += 1; received += song.sizeBytes }
            else {
                received += min(song.sizeBytes, max(0, progress[song.key]?.0 ?? 0))
                allRemainingFinishing = allRemainingFinishing && finishing.contains(song.key)
            }
            hasActiveTransfer = hasActiveTransfer || transferring.contains(song.key)
            hasRetry = hasRetry || errors[song.key] != nil
            if !interrupted, (failures[song.key] ?? 0) >= 5 {
                interrupted = true; failureMessage = errors[song.key]
            }
        }
        let phase: MusicDownloadStatus.Phase
        let message: String?
        if ready == collection.songs.count, ready > 0 { phase = .downloaded; message = "Available offline." }
        else if collection.userPaused == true { phase = .paused; message = "Completed songs are available offline." }
        else if interrupted { phase = .interrupted; message = failureMessage }
        else if allRemainingFinishing, ready < collection.songs.count {
            phase = .finishing; message = "Completed audio is being saved."
        }
        else if !explicitPriorities.isEmpty || deferNonessential {
            phase = .waitingForPlayback; message = "Playback has priority. Downloads resume automatically."
        } else if hasActiveTransfer {
            phase = .downloading; message = nil
        } else if hasRetry {
            phase = .retrying; message = "Trying again automatically. Completed songs are saved."
        } else { phase = .queued; message = nil }
        return MusicDownloadStatus(phase: phase, ready: ready, total: collection.songs.count,
                                  receivedBytes: received, totalBytes: total, message: message)
    }
    func song(for media: MediaItem) -> DownloadedSong? {
        guard media.profile == "original", let revision = media.sourceRevision,
              let song = knownSongs[String(media.trackId) + "-" + revision] ?? media.legacySourceRevision.flatMap({ knownSongs[String(media.trackId) + "-" + $0] }),
              media.sizeBytes.map({ Int64($0) == song.sizeBytes }) ?? true else { return nil }
        return song
    }
    func url(for song: DownloadedSong) -> URL? { disk?.file(song) }
    func savedSongs(_ ids: [Int], preferring existing: [DownloadedSong]) -> [DownloadedSong]? {
        guard !ids.isEmpty, ids.count <= 10000, Set(ids).count == ids.count else { return nil }
        let wanted = Set(ids)
        var byID = Dictionary(existing.filter { isReady($0) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for song in knownSongs.values where wanted.contains(song.id) && byID[song.id] == nil && isReady(song) { byID[song.id] = song }
        let result = ids.compactMap { byID[$0] }
        return result.count == ids.count ? result : nil
    }
    func file(_ song: DownloadedSong) -> URL? {
        guard let disk, let receipt = receipts[song.key] else { return nil }
        let file = disk.file(song)
        return receipt.matches(song, at: file) ? file : nil
    }
    func protect(_ songs: [DownloadedSong]) {
        protectedKeys = Set(songs.map(\.key)); authority?.protect(protectedKeys)
        if needsPrune { prune() }
    }
    func setExplicitPlaybackPriority(_ token: UUID, enabled: Bool) {
        if enabled { explicitPriorities.insert(token) } else { explicitPriorities.remove(token) }
        reconcileTasks(); if !enabled { schedule() }
    }
    func updateNetworkPolicy(_ plan: PredictiveCachePlan) {
        deferNonessential = plan.deferNonessential && [.preparing, .degraded].contains(plan.mode)
        reconcileTasks(); if !deferNonessential { schedule() }
    }
    func configure() async {
        guard let current = await api.musicCacheScope() else { clear(); return }
        if scope == current {
            let ticket = epoch
            while loading && epoch == ticket && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return
        }
        clear(); scope = current; loading = true
        let ticket = epoch
        defer { if epoch == ticket { loading = false } }
        let digest = SHA256.hash(data: Data(current.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = base.appending(path: digest), authority = MusicDownloadAuthority()
        let disk = MusicDownloadFiles(root: root, authority: authority)
        self.authority = authority; self.disk = disk
        do {
            let loaded = try await disk.load()
            guard epoch == ticket, current == (await api.musicCacheScope()) else { authority.invalidate(); return }
            collections = Dictionary(uniqueKeysWithValues: loaded.collections.map { ($0.id, $0) }); receipts = loaded.receipts
            readyTrackIDs = Set(loaded.receipts.keys.compactMap { Int($0.prefix(while: { $0 != "-" })) })
            savedPlayback = try await disk.savedPlayback()
            guard epoch == ticket else { return }
            rebuildPending()
            let addresses = await api.connectionAddresses()
            guard epoch == ticket else { return }
            let origins = Set([addresses?.publicAddress, addresses?.homeAddress].compactMap { $0 }.compactMap(URL.init(string:)).compactMap(MusicDownloadDelegate.origin))
            let identifier = "com.robnets.arrify.musicdownloads." + digest
            let handler = MusicDownloadDelegate(root: root, identifier: identifier, songs: songMap(), origins: origins,
                progress: { [weak self] key, attempt, bytes, total in
                    Task { @MainActor in
                        guard let self, self.epoch == ticket, self.active[attempt]?.song.key == key,
                              self.wanted(key), self.userPausing[attempt] == nil else { return }
                        self.progress[key] = (bytes, total)
                    }
                }, completed: { [weak self] result in
                    Task { @MainActor in await self?.finished(result, generation: ticket) }
                })
            delegate = handler
            let config = configuration(identifier)
            config.sessionSendsLaunchEvents = true; config.isDiscretionary = false; config.waitsForConnectivity = true
            config.allowsCellularAccess = true; config.httpMaximumConnectionsPerHost = 2
            config.httpCookieStorage = nil; config.httpShouldSetCookies = false; config.urlCache = nil
            config.timeoutIntervalForResource = 3600; config.multipathServiceType = .none
            let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: config, delegate: handler, delegateQueue: queue); self.session = session
            let tasks = await session.allTasks
            guard epoch == ticket else { return }
            for case let task as URLSessionDownloadTask in tasks {
                guard let restored = handler.restore(task), ![.completed, .canceling].contains(task.state) else { task.cancel(); continue }
                active[restored.attempt] = (restored.song, task)
                if task.originalRequest?.allowsCellularAccess != allowCellular {
                    policyCanceled.insert(restored.attempt); task.cancel()
                }
            }
            handler.cleanStaging(); reconcileTasks(); needsPrune = true; prune(); schedule()
        } catch {
            if epoch == ticket { errors["storage"] = "Music downloads are unavailable. Check device storage and try again." }
        }
    }
    /// Keeps completed files in their account directory; another account never
    /// receives their collection metadata or active background session.
    func clear() {
        individualTask?.cancel(); individualTask = nil; preparingSongs.removeAll()
        for task in userPausing.values { task.cancel() }
        userPausing.removeAll(); pauseIntents.removeAll(); pauseSequence = 0
        playbackCheckpointTask?.cancel(); playbackCheckpointTask = nil; playbackCheckpointIdentity = nil; savedPlayback = nil
        epoch = UUID(); authority?.invalidate(); delegate?.invalidate()
        scheduling = UUID(); scheduler?.cancel(); scheduler = nil; retryTask?.cancel(); retryTask = nil
        session?.invalidateAndCancel(); session = nil; delegate = nil; authority = nil; disk = nil; scope = nil
        collections.removeAll(); receipts.removeAll(); readyTrackIDs.removeAll(); active.removeAll(); finishing.removeAll(); progress.removeAll()
        pending.removeAll(); pendingIndex = 0; preparing.removeAll(); checkpoints.removeAll(); observations.removeAll()
        failures.removeAll(); retryAfter.removeAll(); errors.removeAll(); protectedKeys.removeAll(); explicitPriorities.removeAll()
        knownSongs.removeAll(); desiredKeys.removeAll(); policyCanceled.removeAll(); needsPrune = false; deferNonessential = false
        loading = false
    }
    func rememberPlayback(_ queue: DownloadedMusicQueue, position: Double, version: Int) {
        guard let disk else { return }
        let identity = queue.id.uuidString + ":" + String(version) + ":" + (queue.yearRevision?.uuidString ?? "")
        let candidate = identity == playbackCheckpointIdentity ? savedPlayback?.movingCursor(to: position) : DownloadedMusicCheckpoint(queue: queue, position: position)
        guard let checkpoint = candidate else { return }
        let previous = playbackCheckpointTask, ticket = epoch
        savedPlayback = checkpoint; playbackCheckpointIdentity = identity
        playbackCheckpointTask = Task { [weak self] in
            await previous?.value
            guard let self, self.epoch == ticket, !Task.isCancelled else { return }
            do { try await disk.rememberPlayback(checkpoint, version: version) }
            catch { /* A cursor write cannot interrupt the verified local file. */ }
        }
    }
    func eraseAccountFiles() async {
        guard let disk else { return }
        // Caller stops playback before erasing its account's files.
        delegate?.invalidate(); session?.invalidateAndCancel()
        try? await disk.removeAll()
        clear()
    }
    func download(_ source: LibrarySource) async {
        await configure()
        let id = Self.key(source)
        guard let disk, collections[id] == nil, !preparing.contains(id), collections.count < 256 else { return }
        let ticket = epoch; preparing.insert(id); errors[id] = nil
        defer { if epoch == ticket { preparing.remove(id) } }
        do {
            var songs: [DownloadedSong] = [], offset = 0
            var first: MusicDownloadPage?
            while true {
                let page = try await collectionPage(source, offset: offset, revision: first?.revision, generation: ticket)
                guard epoch == ticket, !Task.isCancelled else { return }
                if first == nil { first = page }
                guard page.revision == first?.revision, page.total == first?.total else { throw APIError.invalidResponse }
                songs += page.items.map(\.song)
                guard let next = page.nextOffset else { break }
                offset = next
            }
            guard let first, songs.count == first.total, Set(songs.map(\.key)).count == songs.count,
                  Set(songMap().keys).union(songs.map(\.key)).count <= 50000 else { throw APIError.invalidResponse }
            let collection = MusicDownloadCollection(id: id, source: source, item: first.item, revision: first.revision, songs: songs)
            try await disk.save(collection)
            guard epoch == ticket else { return }
            collections[id] = collection; rebuildPending(); schedule()
        } catch {
            if epoch == ticket {
                recordFailure(error, stage: "collection")
                errors[id] = "Couldn’t prepare this download. Try again."
            }
        }
    }
    /// Individual selections share one bounded collection, so downloading songs
    /// does not consume an album slot per track. Serialize explicit edits to
    /// preserve concurrent selections and recheck account authority after awaits.
    func download(_ track: Track) async {
        await configure()
        guard let disk, track.id > 0, !preparingSongs.contains(track.id) else { return }
        let generation = epoch, previous = individualTask
        preparingSongs.insert(track.id)
        let operation = Task {
            await previous?.value
            guard epoch == generation, !Task.isCancelled else { return }
            defer { if epoch == generation { preparingSongs.remove(track.id) } }
            let id = Self.key(Self.individualSource)
            do {
                let page = try await api.musicDownloads(ids: [track.id])
                guard epoch == generation, !Task.isCancelled, let song = page.items.first?.song else { return }
                let existing = individualCollection
                var songs = (existing?.songs ?? []).filter { $0.id != song.id }; songs.append(song)
                guard songs.count <= 10000, existing != nil || collections.count < 256,
                      Set(knownSongs.keys).union(songs.map(\.key)).count <= 50000 else { throw APIError.invalidResponse }
                var value = individualSelection(songs, revision: page.revision, savedAt: existing?.savedAt ?? Date())
                try await disk.save(value)
                guard epoch == generation, !Task.isCancelled else { return }
                value.userPaused = pauseIntents[id] ?? value.userPaused
                collections[id] = value; errors[id] = nil
                rebuildPending()
                for (_, transfer) in active where knownSongs[transfer.song.key] == nil { transfer.task.cancel() }
                checkpoints = checkpoints.filter { knownSongs[$0.key] != nil }
                needsPrune = true; prune(); schedule()
            } catch {
                if epoch == generation { recordFailure(error, stage: "selection"); errors[id] = "Couldn’t download this song. Try again." }
            }
        }
        individualTask = operation
        await operation.value
    }
    func removeSong(_ trackID: Int) async {
        let generation = epoch, previous = individualTask
        let operation = Task {
            await previous?.value
            guard epoch == generation, !Task.isCancelled, let disk, let existing = individualCollection else { return }
            let songs = existing.songs.filter { $0.id != trackID }
            guard songs.count != existing.songs.count else { return }
            if songs.isEmpty { await remove(existing.id); return }
            do {
                var value = individualSelection(songs, revision: existing.revision, savedAt: existing.savedAt)
                try await disk.save(value)
                guard epoch == generation, !Task.isCancelled else { return }
                value.userPaused = pauseIntents[existing.id] ?? value.userPaused
                collections[existing.id] = value; errors[existing.id] = nil
                rebuildPending()
                for (_, transfer) in active where knownSongs[transfer.song.key] == nil { transfer.task.cancel() }
                checkpoints = checkpoints.filter { knownSongs[$0.key] != nil }
                needsPrune = true; prune(); schedule()
            } catch { if epoch == generation { errors[existing.id] = "Couldn’t remove this song download. Try again." } }
        }
        individualTask = operation
        await operation.value
    }
    private func individualSelection(_ songs: [DownloadedSong], revision: String, savedAt: Date) -> MusicDownloadCollection {
        let source = Self.individualSource
        return MusicDownloadCollection(id: Self.key(source), source: source,
            item: LibraryEntry(id: source.id, kind: source.kind, name: "Downloaded songs", trackCount: songs.count),
            revision: revision, songs: songs, savedAt: savedAt,
            userPaused: pauseIntents[Self.key(source)] ?? individualCollection?.userPaused ?? false)
    }
    func pause(_ id: String, paused: Bool) async {
        guard var collection = collections[id], let disk else { return }
        let ticket = epoch
        pauseSequence += 1; let revision = pauseSequence
        pauseIntents[id] = paused; collection.userPaused = paused
        errors[id] = nil
        // Both transfer cancellation and durable intent are independent of a
        // pending metadata fetch. Publication merges the latest intent too.
        collections[id] = collection; rebuildPending(); reconcileTasks()
        do {
            try await disk.setPaused(id, paused: paused, revision: revision)
            guard epoch == ticket else { return }
            if collections[id]?.userPaused != true {
                for song in collections[id]?.songs ?? [] {
                    errors[song.key] = nil; failures[song.key] = nil; retryAfter[song.key] = nil
                }
            }
            reconcileTasks(); rebuildPending(); schedule()
        } catch { if epoch == ticket { errors[id] = "Couldn’t save this download change. Try again." } }
    }
    func remove(_ id: String) async {
        guard collections[id] != nil, let disk else { return }
        let ticket = epoch
        do {
            try await disk.removeCollection(id)
            guard epoch == ticket else { return }
            collections.removeValue(forKey: id); errors[id] = nil; pauseIntents[id] = nil
            rebuildPending()
            let keys = Set(songMap().keys)
            for value in active.values where !keys.contains(value.song.key) { value.task.cancel() }
            checkpoints = checkpoints.filter { keys.contains($0.key) }
            rebuildPending(); needsPrune = true; prune(); schedule()
        } catch { if epoch == ticket { errors[id] = "Couldn’t remove this download. Try again." } }
    }
    private func songMap() -> [String: DownloadedSong] {
        knownSongs
    }
    private func wanted(_ key: String) -> Bool {
        desiredKeys.contains(key)
    }
    private func reconcileTasks() {
        var budget = 2
        for (attempt, value) in active.sorted(by: { $0.key < $1.key }) {
            guard userPausing[attempt] == nil else { continue }
            if !wanted(value.song.key) {
                // User Pause terminates the transfer and retains Foundation's
                // resumable checkpoint instead of leaving a background request
                // suspended. Completion waits for the checkpoint callback.
                let task = value.task
                userPausing[attempt] = Task { await Self.pauseTransfer(task) }
                continue
            }
            let permitted = budget > 0 && wanted(value.song.key) && explicitPriorities.isEmpty && !deferNonessential
            if permitted { budget -= 1 }
            if permitted && value.task.state == .suspended { value.task.resume() }
            else if !permitted && value.task.state == .running { value.task.suspend() }
        }
    }
    /// Wait for Foundation to finish cancellation before consuming its opaque
    /// checkpoint or admitting a replacement task for the same file.
    nonisolated static func pauseTransfer(_ task: URLSessionDownloadTask) async -> Data? {
        await withCheckedContinuation { continuation in
            task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
        }
    }
    private func rebuildPending() {
        knownSongs.removeAll(keepingCapacity: true); desiredKeys.removeAll(keepingCapacity: true)
        for collection in collections.values {
            for song in collection.songs {
                knownSongs[song.key] = song
                if collection.userPaused != true { desiredKeys.insert(song.key) }
            }
        }
        authority?.retain(Set(knownSongs.keys))
        var seen: Set<String> = []
        pending.removeAll(keepingCapacity: true)
        for collection in sortedCollections where collection.userPaused != true {
            for song in collection.songs where receipts[song.key] == nil && seen.insert(song.key).inserted { pending.append(song) }
        }
        pendingIndex = 0
    }
    private func prune() {
        guard let disk else { return }
        let keys = Set(songMap().keys), protection = protectedKeys, ticket = epoch
        receipts = receipts.filter { keys.contains($0.key) || protection.contains($0.key) }
        readyTrackIDs = knownSongs.values.reduce(into: Set<Int>()) { if receipts[$1.key] != nil { $0.insert($1.id) } }
        Task {
            guard epoch == ticket else { return }
            try? await disk.prune(keeping: keys, protected: protection)
            if epoch == ticket { needsPrune = !protectedKeys.subtracting(knownSongs.keys).isEmpty }
        }
    }
    private func schedule() {
        guard scheduler == nil, let session, let delegate, let disk, explicitPriorities.isEmpty, !deferNonessential else { return }
        let generation = epoch
        let operation = UUID(); scheduling = operation
        scheduler = Task {
            defer {
                if epoch == generation, scheduling == operation {
                    scheduler = nil; scheduleRetry()
                    if pendingIndex < pending.count && active.count + finishing.count < 2 { schedule() }
                }
            }
            while !Task.isCancelled, epoch == generation, scheduling == operation, active.count + finishing.count < 2,
                  pendingIndex < pending.count, explicitPriorities.isEmpty, !deferNonessential {
                let song = pending[pendingIndex]; pendingIndex += 1
                guard wanted(song.key), receipts[song.key] == nil, !active.values.contains(where: { $0.song.key == song.key }),
                      !finishing.contains(song.key), (failures[song.key] ?? 0) < 5,
                      (retryAfter[song.key] ?? .distantPast) <= Date() else { continue }
                retryAfter[song.key] = nil
                var preparationStage = "manifest"
                do {
                    let config: MusicDownloadDelegate.Ticket
                    let resume: Data?
                    if let checkpoint = checkpoints.removeValue(forKey: song.key), checkpoint.ticket.expires.timeIntervalSinceNow > 30,
                       checkpoint.created.timeIntervalSinceNow > -3600,
                       !checkpoint.ticket.cellular || allowCellular {
                        config = checkpoint.ticket; resume = checkpoint.data
                    } else {
                        let page = try await api.musicDownloads(ids: [song.id])
                        guard epoch == generation, scheduling == operation, !Task.isCancelled, wanted(song.key) else { return }
                        guard let asset = page.items.first, asset.song.key == song.key, asset.song.sizeBytes == song.sizeBytes else {
                            PlaybackDiagnostics.event("music-download-failed stage=manifest reason=source-changed")
                            failures[song.key] = 5; errors[song.key] = "This song changed. Remove and download this collection again to get the updated file."; continue
                        }
                        let url = try await api.musicDownloadURL(asset)
                        config = MusicDownloadDelegate.Ticket(song: song, url: url, expires: Date(timeIntervalSince1970: asset.urlExpires), etag: nil, cellular: allowCellular)
                        resume = nil
                    }
                    guard epoch == generation, scheduling == operation, !Task.isCancelled, wanted(song.key) else { return }
                    preparationStage = "storage"
                    let space = try? disk.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
                    let reserved = active.values.reduce(Int64(0)) { $0 + $1.song.sizeBytes }
                    if let space, space < song.sizeBytes + reserved + 64 * 1024 * 1024 {
                        PlaybackDiagnostics.event("music-download-failed stage=storage reason=space")
                        failures[song.key] = 5; errors[song.key] = "Free some device storage, then resume this download."; continue
                    }
                    preparationStage = "routing"
                    let observation = try await api.beginMediaTransfer(config.url)
                    guard epoch == generation, scheduling == operation, !Task.isCancelled, wanted(song.key) else { return }
                    preparationStage = "request"
                    let attempt = UUID().uuidString.lowercased()
                    let task: URLSessionDownloadTask
                    if let resume { task = session.downloadTask(withResumeData: resume) }
                    else {
                        var request = URLRequest(url: config.url); request.httpMethod = "GET"; request.networkServiceType = .background
                        request.allowsCellularAccess = allowCellular; request.allowsExpensiveNetworkAccess = allowCellular
                        request.allowsConstrainedNetworkAccess = false; request.setValue("prefetch", forHTTPHeaderField: "X-Arrify-Work")
                        task = session.downloadTask(with: request)
                    }
                    task.taskDescription = song.key + "." + attempt; task.priority = URLSessionTask.lowPriority
                    delegate.register(config, attempt: attempt); observations[attempt] = observation
                    active[attempt] = (song, task); errors[song.key] = nil
                    PlaybackDiagnostics.event("music-download-start bytes=\(song.sizeBytes) resumed=\(resume != nil)")
                    if explicitPriorities.isEmpty && !deferNonessential && wanted(song.key) { task.resume() }
                } catch {
                    guard epoch == generation, !Task.isCancelled else { return }
                    recordFailure(error, stage: preparationStage)
                    failed(song.key)
                }
            }
        }
    }
    private func failed(_ key: String) {
        let count = (failures[key] ?? 0) + 1; failures[key] = count
        retryAfter[key] = Date().addingTimeInterval(min(60, pow(2, Double(count))))
        errors[key] = count < 5 ? "Trying again automatically. Completed songs are saved." : "Couldn’t finish this download. Tap Retry to try again."
    }
    private func recordFailure(_ error: any Error, stage: String) {
        let status: Int, kind: String
        var check = 0
        switch error {
        case MusicDownloadStorageError.invalidStaging(let value): status = 0; kind = "invalid-response"; check = value
        case APIError.rejected(let value, _, _): status = value; kind = "http"
        case APIError.invalidResponse: status = 0; kind = "invalid-response"
        case is DecodingError: status = 0; kind = "invalid-response"
        case APIError.invalidEndpoint: status = 0; kind = "invalid-endpoint"
        case APIError.signInRequired: status = 0; kind = "authentication"
        default: status = 0; kind = error is URLError ? "transport" : "local"
        }
        PlaybackDiagnostics.event("music-download-failed stage=\(stage) kind=\(kind) http=\(status) code=\((error as NSError).code) check=\(check)")
    }
    private func scheduleRetry() {
        guard retryTask == nil, let date = retryAfter.filter({ wanted($0.key) && receipts[$0.key] == nil && (failures[$0.key] ?? 0) < 5 }).values.min() else { return }
        let generation = epoch
        retryTask = Task {
            do { try await Task.sleep(for: .seconds(max(1, date.timeIntervalSinceNow))) } catch { return }
            guard epoch == generation else { return }
            retryTask = nil; rebuildPending(); schedule()
        }
    }
    private func finished(_ result: MusicDownloadCompletion, generation: UUID) async {
        let handler = epoch == generation ? delegate : nil
        defer { handler?.acknowledged(result.attempt) }
        guard epoch == generation else {
            if let file = result.file { try? FileManager.default.removeItem(at: file) }; return
        }
        let pause = userPausing[result.attempt]
        let pausedData = await pause?.value
        guard epoch == generation else {
            if let file = result.file { try? FileManager.default.removeItem(at: file) }; return
        }
        userPausing[result.attempt] = nil
        active.removeValue(forKey: result.attempt)
        if pause == nil { progress[result.song.key] = nil }
        let observation = observations.removeValue(forKey: result.attempt)
        guard let disk, knownSongs[result.song.key] != nil else {
            progress[result.song.key] = nil
            if let file = result.file { try? FileManager.default.removeItem(at: file) }; schedule(); return
        }
        if policyCanceled.remove(result.attempt) != nil {
            progress[result.song.key] = nil
            if let file = result.file { try? FileManager.default.removeItem(at: file) }
            rebuildPending(); schedule(); return
        }
        finishing.insert(result.song.key)
        defer { if epoch == generation { finishing.remove(result.song.key); reconcileTasks(); schedule() } }
        if result.error == nil, let file = result.file {
            progress[result.song.key] = (result.song.sizeBytes, result.song.sizeBytes)
            defer { if epoch == generation { progress[result.song.key] = nil } }
            do {
                let receipt = try await disk.publish(file, song: result.song)
                guard epoch == generation else { return }
                guard knownSongs[result.song.key] != nil else { needsPrune = true; prune(); return }
                receipts[result.song.key] = receipt; failures[result.song.key] = nil; retryAfter[result.song.key] = nil
                readyTrackIDs.insert(result.song.id)
                errors[result.song.key] = nil; checkpoints[result.song.key] = nil
                PlaybackDiagnostics.event("music-download-ready bytes=\(receipt.sizeBytes)")
                return
            } catch {
                try? FileManager.default.removeItem(at: file)
                guard epoch == generation else { return }
                recordFailure(error, stage: "publication"); failed(result.song.key); return
            }
        }
        guard epoch == generation else { return }
        if let data = pausedData ?? result.resumeData, !data.isEmpty, data.count <= 512 * 1024,
           let etag = result.etag, !etag.isEmpty, !etag.hasPrefix("W/"), result.expires.timeIntervalSinceNow > 30 {
            if checkpoints.count >= 4, let oldest = checkpoints.min(by: { $0.value.created < $1.value.created })?.key { checkpoints[oldest] = nil }
            checkpoints[result.song.key] = Checkpoint(data: data,
                ticket: MusicDownloadDelegate.Ticket(song: result.song, url: result.url, expires: result.expires, etag: etag, cellular: result.cellular), created: Date())
        }
        if pause != nil {
            if checkpoints[result.song.key] == nil { progress[result.song.key] = nil }
            errors[result.song.key] = nil; failures[result.song.key] = nil; retryAfter[result.song.key] = nil
            rebuildPending(); schedule()
            return
        }
        if let observation, let error = result.error, !RequestCancellation.matches(error) {
            recordFailure(error, stage: "transfer")
            try? await api.recordMediaTransferFailure(observation, evidence: .transportFailure)
            guard epoch == generation else { return }
        }
        if result.error == nil {
            PlaybackDiagnostics.event("music-download-failed stage=verification http=\(result.status) check=\(result.verificationFailure)")
        }
        failed(result.song.key)
    }
    private func collectionPage(_ source: LibrarySource, offset: Int, revision: String?, generation: UUID) async throws -> MusicDownloadPage {
        for attempt in 0..<4 {
            guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
            do { return try await api.musicDownloads(source: source, offset: offset, revision: revision) }
            catch APIError.rejected(let status, _, _) where [429, 503].contains(status) && attempt < 3 {
                try await Task.sleep(for: .seconds(status == 429 ? 60 : 5))
            }
        }
        throw APIError.invalidResponse
    }
}
