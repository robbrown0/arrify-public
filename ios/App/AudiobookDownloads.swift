import SwiftUI
import ArrifyCore
import CryptoKit
@preconcurrency import Intents

/// Explicit full-book downloads live separately from the temporary music cache.
@MainActor @Observable final class AudiobookDownloads {
    struct Record: Codable {
        var manifest: AudiobookManifest
        var addresses: [String]
        var transferId: String
        var lastPosition: Double?
        var remoteStamp: Double?
        var finished: Bool?
        var latestBook: Audiobook? = nil
        // A policy change must never turn a user's Pause into a resumed transfer.
        // Optional fields keep existing on-disk records decodable.
        var userPaused: Bool? = nil
        var networkDeferred: Bool? = nil
        var book: Audiobook {
            var value = manifest.book
            if let lastPosition {
                value.progress = AudiobookProgress(currentTime:lastPosition,lastUpdate:remoteStamp ?? value.progress?.lastUpdate ?? 0,isFinished:finished ?? value.progress?.isFinished ?? false)
            }
            return value
        }
    }
    private let api: APIClient
    enum TransferAction: Equatable { case suspend, resume }
    private let taskScheduling: @MainActor (URLSessionDownloadTask, TransferAction) -> Void
    private let makeDownloadTask: @MainActor (URLSession, URL, Data?) -> URLSessionDownloadTask
    private let enumerateTasks: @MainActor (URLSession) async -> [URLSessionTask]
    private let configuration: @MainActor (String) -> URLSessionConfiguration
    private var root: URL?
    private var session: URLSession?
    private var delegate: BookDownloadDelegate?
    private var epoch = UUID()
    private(set) var records: [String: Record] = [:]
    private var editionReads: [String: Date] = [:]
    private(set) var working: Set<String> = []
    private(set) var errors: [String: String] = [:]
    private var transferProgress: [String: (Int64, Int64)] = [:]
    private struct PriorityTransfer {
        let task: URLSessionDownloadTask
        let epoch: UUID
        let name: String
        let book: String
        var suspendedForPlayback = false
    }
    private var explicitPlaybackPriorities: Set<UUID> = []
    private var priorityTransfers: [Int: PriorityTransfer] = [:]
    private var removing: [String: UUID] = [:]
    private var removalGenerations: [String: UUID] = [:]
    func setExplicitPlaybackPriority(_ token: UUID, enabled: Bool) {
        if enabled { explicitPlaybackPriorities.insert(token) }
        else { explicitPlaybackPriorities.remove(token) }
        reconcilePriorityTransfers()
        if explicitPlaybackPriorities.isEmpty {
            let ticket = epoch
            Task { [weak self] in
                guard let self, self.epoch == ticket, self.explicitPlaybackPriorities.isEmpty else { return }
                await self.resumeNextDeferred()
            }
        }
    }
    private func knownTransfer(_ task: URLSessionDownloadTask) -> PriorityTransfer? {
        guard let name = task.taskDescription else { return nil }
        let pieces = name.split(separator: "/")
        guard pieces.count == 3, let record = records[String(pieces[0])],
              record.transferId == String(pieces[1]),
              record.manifest.book.parts?.contains(where: { partName($0) == String(pieces[2]) }) == true else { return nil }
        return PriorityTransfer(task: task, epoch: epoch, name: name, book: String(pieces[0]))
    }
    private func reconcilePriorityTransfers() {
        for (id, var transfer) in priorityTransfers {
            guard transfer.epoch == epoch, transfer.task.taskDescription == transfer.name,
                  knownTransfer(transfer.task) != nil, removing[transfer.book] == nil,
                  ![.canceling, .completed].contains(transfer.task.state) else {
                priorityTransfers.removeValue(forKey: id); continue
            }
            let policyAllows = !deferNonessential || transfer.book == priorityDownloadID
            if !explicitPlaybackPriorities.isEmpty || records[transfer.book]?.userPaused == true {
                if transfer.task.state == .running {
                    taskScheduling(transfer.task, .suspend); transfer.suspendedForPlayback = true
                }
                // A task newly created or reattached suspended has not received
                // suspend(). Its single pending resume is owned by this ledger.
            } else if transfer.suspendedForPlayback, errors[transfer.book] == nil, policyAllows {
                if transfer.task.state == .suspended { taskScheduling(transfer.task, .resume) }
                transfer.suspendedForPlayback = false
            }
            priorityTransfers[id] = transfer
        }
    }
    private var priorityBook: Audiobook?
    private var priorityPosition = 0.0
    private var priorityRate = 1.0
    private var deferNonessential = false
    private var deferredTask: Task<Void, Never>?
    private var deferredGeneration = UUID()
    private(set) var revision = 0
    init(api: APIClient, configuration: @escaping @MainActor (String) -> URLSessionConfiguration = { URLSessionConfiguration.background(withIdentifier:$0) },
         taskScheduling: @escaping @MainActor (URLSessionDownloadTask, TransferAction) -> Void = { task, action in
             switch action { case .suspend: task.suspend(); case .resume: task.resume() }
         }, makeDownloadTask: @escaping @MainActor (URLSession, URL, Data?) -> URLSessionDownloadTask = { session, url, data in
             if let data { return session.downloadTask(withResumeData: data) }
             return session.downloadTask(with: url)
         }, enumerateTasks: @escaping @MainActor (URLSession) async -> [URLSessionTask] = { await $0.allTasks }) {
        self.api = api; self.configuration = configuration; self.taskScheduling = taskScheduling
        self.makeDownloadTask = makeDownloadTask; self.enumerateTasks = enumerateTasks
    }
    func configure() async {
        guard let scope = try? await api.sessionScope() else { return }
        let key = SHA256.hash(data:Data(scope.utf8)).map { String(format:"%02x", $0) }.joined()
        let directory = URL.applicationSupportDirectory.appending(path:"Audiobooks/" + key)
        if root == directory { return }
        session?.invalidateAndCancel(); epoch = UUID(); let ticket = epoch
        deferredTask?.cancel(); deferredTask = nil; deferredGeneration = UUID()
        if root != nil { priorityBook = nil; explicitPlaybackPriorities.removeAll() }
        priorityTransfers.removeAll(); removing.removeAll(); removalGenerations.removeAll()
        root = directory; records = [:]; editionReads = [:]; errors = [:]; working = []; transferProgress = [:]
        do {
            try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:true,
                attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            var url = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true; try url.setResourceValues(values)
            for file in try FileManager.default.contentsOfDirectory(at:directory, includingPropertiesForKeys:nil) where file.pathExtension == "json" {
                if let data = try? Data(contentsOf:file), let value = try? JSONDecoder().decode(Record.self, from:data) { records[value.manifest.book.id] = value }
            }
            let identifier = "com.robnets.arrify.books." + key
            let handler = BookDownloadDelegate(root:directory, identifier:identifier, progress:{ [weak self] name, received, expected in
                Task { @MainActor in
                    let parts = name.split(separator:"/"); guard parts.count == 3 else { return }; let book = String(parts[0])
                    guard let self, self.epoch == ticket, self.removing[book] == nil, self.records[book]?.transferId == String(parts[1]) else { return }
                    self.transferProgress[book] = (received, expected)
                }
            }) { [weak self] name, error in
                Task { @MainActor in
                    let parts = name.split(separator:"/"); guard parts.count == 3 else { return }; let book = String(parts[0])
                    guard let self, self.epoch == ticket, self.removing[book] == nil, self.records[book]?.transferId == String(parts[1]) else { return }
                    self.priorityTransfers = self.priorityTransfers.filter { $0.value.name != name }
                    self.working.remove(book); self.errors[book] = error
                    // A paused transfer keeps its last byte count for the progress
                    // pie. A resumed task replaces it with observed transfer data.
                    if error == nil { self.transferProgress.removeValue(forKey:book) }
                    self.revision += 1
                    if error == nil {
                        await self.schedule(book)
                        await self.resumeNextDeferred()
                    }
                }
            }
            delegate = handler
            let config = configuration(identifier)
            config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
            config.waitsForConnectivity = true; config.httpMaximumConnectionsPerHost = 2
            config.timeoutIntervalForResource = 3600; config.httpCookieStorage = nil; config.urlCache = nil
            // Keep durable system-managed downloads on their established transport.
            // Foreground Multipath configuration does not apply to this session.
            config.multipathServiceType = .none
            let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
            let value = URLSession(configuration:config, delegate:handler, delegateQueue:queue); session = value
            let tasks = await enumerateTasks(value)
            guard epoch == ticket, session === value else { return }
            for case let task as URLSessionDownloadTask in tasks {
                guard var transfer = knownTransfer(task), ![.canceling, .completed].contains(task.state) else { continue }
                working.insert(transfer.book)
                if task.state == .suspended { transfer.suspendedForPlayback = true }
                priorityTransfers[task.taskIdentifier] = transfer
            }
            reconcilePriorityTransfers()
        } catch { errors["storage"] = "Downloads are unavailable. Free some device storage and try again." }
    }
    private func partName(_ part: AudiobookPart) -> String {
        let ext: String
        switch part.mime { case "audio/mpeg": ext = "mp3"; case "audio/flac", "audio/x-flac": ext = "flac"; case "audio/wav", "audio/x-wav": ext = "wav"; case "audio/aac": ext = "aac"; case "audio/ogg": ext = "ogg"; default: ext = "m4b" }
        return String(part.index) + "." + ext
    }
    private func path(_ id: String, _ part: AudiobookPart) -> URL? {
        guard let record = records[id] else { return nil }
        return root?.appending(path:id + "/" + record.transferId + "/" + partName(part))
    }
    func file(_ book: Audiobook, part: AudiobookPart) -> URL? {
        guard let record = records[book.id], AudiobookEdition.matches(record.manifest.book,book),
              let file = path(book.id, part),
              let bytes = (try? file.resourceValues(forKeys:[.fileSizeKey]))?.fileSize, bytes > 0,
              part.sizeBytes == nil || part.sizeBytes == 0 || Int64(bytes) == part.sizeBytes else { return nil }
        return file
    }
    func complete(_ id: String) -> Bool {
        guard let book = records[id]?.manifest.book, let parts = book.parts, !parts.isEmpty else { return false }
        return parts.allSatisfy { file(book, part:$0) != nil }
    }
    func needsUpdate(_ book: Audiobook) -> Bool {
        guard let stored = records[book.id]?.book, book.sourceRevision != nil || book.audioRevision != nil else { return false }
        return !AudiobookEdition.matches(stored,book)
    }
    func observeCurrentEdition(_ book: Audiobook, readStartedAt: Date = Date()) {
        guard records[book.id] != nil, book.sourceRevision != nil || book.audioRevision != nil,
              readStartedAt >= (editionReads[book.id] ?? .distantPast) else { return }
        // Remember the server edition separately from the manifest proving the
        // saved audio. A metadata read must never relabel or remove those files.
        records[book.id]?.latestBook = book
        editionReads[book.id] = readStartedAt
        try? persist(book.id)
    }
    func latestBook(for fallback: Audiobook) -> Audiobook {
        guard let record = records[fallback.id], var latest = record.latestBook else { return fallback }
        if AudiobookEdition.matches(record.manifest.book,latest), let local = record.book.progress,
           (local.lastUpdate ?? 0) >= (latest.progress?.lastUpdate ?? 0) { latest.progress = local }
        return latest
    }
    func complete(_ book: Audiobook) -> Bool { !needsUpdate(book) && complete(book.id) }
    func isDeferred(_ id: String) -> Bool {
        records[id]?.networkDeferred == true && records[id]?.userPaused != true &&
            !working.contains(id) && errors[id] == nil
    }
    func completedParts(_ id: String) -> Int {
        guard let book = records[id]?.manifest.book else { return 0 }
        return book.parts?.filter { file(book, part:$0) != nil }.count ?? 0
    }
    func fraction(_ id: String) -> Double {
        guard let book = records[id]?.manifest.book, let parts = book.parts, !parts.isEmpty else { return 0 }
        if complete(id) { return 1 }
        let progress = transferProgress[id]
        let total = parts.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
        if total > 0 {
            let completed = parts.filter { file(book, part:$0) != nil }.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
            return min(0.99, Double(completed+(progress?.0 ?? 0))/Double(total))
        }
        let current = (progress?.1 ?? 0) > 0 ? Double(progress?.0 ?? 0)/Double(progress!.1) : 0
        return min(0.99,(Double(completedParts(id))+current)/Double(parts.count))
    }
    /// Advisory scheduling only. No new book, manifest/grant request, playback
    /// command, or cancellation is caused by a prediction. Music cache Off is
    /// intentionally independent of an already requested permanent book download.
    func updatePlaybackPriority(book: Audiobook?, position: Double, rate: Double, plan: PredictiveCachePlan) {
        if let book, position.isFinite, position >= 0, rate.isFinite, rate > 0 {
            priorityBook = book; priorityPosition = position; priorityRate = rate
        } else { priorityBook = nil; priorityPosition = 0; priorityRate = 1 }
        // Music prefetch eligibility (including the default cellular opt-out)
        // does not change a user's permanent-book data policy. Only an actual
        // prediction temporarily gives current listening priority over other books.
        deferNonessential = plan.deferNonessential && [.preparing, .degraded].contains(plan.mode)
        reconcilePriorityTransfers()
        guard deferredTask == nil, working.isEmpty, records.contains(where: { id, record in
            record.networkDeferred == true && record.userPaused != true && errors[id] == nil &&
            (!deferNonessential || id == priorityDownloadID)
        }) else { return }
        let ticket = epoch, generation = UUID(); deferredGeneration = generation
        deferredTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.deferredGeneration == generation { self.deferredTask = nil } }
            guard self.epoch == ticket, !Task.isCancelled else { return }
            await self.resumeNextDeferred()
        }
    }
    func clearPlaybackPriority() {
        // A music handoff can leave the network plan unchanged. Retain that
        // advice, but stop exempting the departed book from its scheduling rule.
        priorityBook = nil; priorityPosition = 0; priorityRate = 1
    }
    /// Only contiguous complete files of the selected edition count as playable
    /// coverage. A gap, partial download or malformed duration ends the estimate.
    var playbackCoverageSeconds: Double {
        guard let book = priorityBook, let saved = records[book.id]?.manifest.book,
              AudiobookEdition.matches(saved, book), let parts = saved.parts else { return 0 }
        var cursor = priorityPosition
        let start = cursor
        for part in parts.sorted(by: { $0.start < $1.start }) {
            guard part.start.isFinite, part.duration.isFinite, part.duration > 0,
                  (part.start + part.duration).isFinite else { return 0 }
            let end = part.start + part.duration
            if end <= cursor { continue }
            guard part.start <= cursor + 0.05, file(saved, part: part) != nil else { break }
            cursor = end
        }
        return max(0, cursor - start) / priorityRate
    }
    private var priorityDownloadID: String? {
        guard let book = priorityBook, let saved = records[book.id]?.manifest.book,
              AudiobookEdition.matches(saved, book) else { return nil }
        return book.id
    }
    private func resumeNextDeferred() async {
        // Existing in-flight parts finish normally. Resume at most one deferred
        // book after a completion, so recovery does not launch a request burst.
        guard explicitPlaybackPriorities.isEmpty, working.isEmpty, !Task.isCancelled else { return }
        let ids = records.keys.sorted { first, second in
            let firstPreferred = first == priorityDownloadID, secondPreferred = second == priorityDownloadID
            if firstPreferred != secondPreferred { return firstPreferred }
            return first < second
        }
        guard let id = ids.first(where: { id in
            records[id]?.networkDeferred == true && records[id]?.userPaused != true && errors[id] == nil &&
            (!deferNonessential || id == priorityDownloadID)
        }) else { return }
        await schedule(id)
    }
    private func persist(_ id: String) throws {
        guard let root, let record = records[id] else { return }
        try JSONEncoder().encode(record).write(to:root.appending(path:id + ".json"), options:[.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    func download(_ id: String) async {
        await configure(); guard root != nil, removing[id] == nil else { return }
        // Deferred work is already requested. Its visible Pause action remains
        // available, and repeated calls must not refresh the same grant in a loop.
        if isDeferred(id), let saved = records[id], !needsUpdate(latestBook(for:saved.book)) {
            await schedule(id); return
        }
        let ticket = epoch
        var removalGeneration = removalGenerations[id]
        do {
            let manifest = try await api.audiobookDownload(id)
            var urls: [String] = []
            for part in manifest.book.parts ?? [] {
                guard let path = part.url else { throw APIError.invalidEndpoint }
                urls.append(try await self.api.audiobookMediaURL(path).absoluteString)
            }
            guard epoch == ticket, removing[id] == nil, removalGenerations[id] == removalGeneration, let root else { return }
            let size = (manifest.book.parts ?? []).reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
            let storage = try root.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            let capacity = storage.volumeAvailableCapacityForImportantUsage ?? Int64(storage.volumeAvailableCapacity ?? 0)
            guard capacity > min(size, Int64.max - 256*1024*1024) + 256*1024*1024 else {
                errors[id] = "There isn’t enough free space to download this book."; return
            }
            if let old = records[id], !AudiobookEdition.matches(old.manifest.book,manifest.book) {
                // Only this removal's successful completion authorizes replacing
                // its edition. A newer user removal or account change wins.
                guard let completedRemoval = await remove(id), epoch == ticket,
                      removing[id] == nil, removalGenerations[id] == completedRemoval,
                      self.root == root else { return }
                removalGeneration = completedRemoval
            }
            let old = records[id]
            if old?.addresses != urls || old?.manifest.lease != manifest.lease {
                transferProgress.removeValue(forKey:id)
                // Resume data is opaque. A changed origin/grant starts a fresh transfer.
                if let transfer = old?.transferId, let files = try? FileManager.default.contentsOfDirectory(at:root.appending(path:id + "/" + transfer), includingPropertiesForKeys:nil) {
                    for file in files where file.pathExtension == "resume" { try? FileManager.default.removeItem(at:file) }
                }
            }
            records[id] = Record(manifest:manifest, addresses:urls, transferId:old?.transferId ?? UUID().uuidString.lowercased(),
                lastPosition:old?.lastPosition, remoteStamp:old?.remoteStamp, finished:old?.finished,
                latestBook:manifest.book, userPaused:false, networkDeferred:false); errors[id] = nil
            editionReads[id] = Date()
            try persist(id); reconcilePriorityTransfers(); await schedule(id)
        } catch where RequestCancellation.matches(error) {} catch {
            if epoch == ticket, removing[id] == nil, removalGenerations[id] == removalGeneration {
                errors[id] = "Download paused. Your completed parts are saved. Try again when connected."
            }
        }
    }
    private func schedule(_ id: String) async {
        guard removing[id] == nil, !working.contains(id), errors[id] == nil, let record = records[id], record.userPaused != true,
              let session, let root else { return }
        var parts = record.manifest.book.parts ?? []
        if let book = priorityBook, book.id == id, AudiobookEdition.matches(book, record.manifest.book) {
            // Finish currently requested work, then favor the current/next parts
            // over earlier missing chapters. Opaque resume files stay untouched.
            let future = parts.filter { $0.start.isFinite && $0.duration.isFinite && $0.start + $0.duration > priorityPosition }
            let futureIDs = Set(future.map(\.index))
            let earlier = parts.filter { !futureIDs.contains($0.index) }
            parts = future + earlier
        }
        guard let part = parts.first(where:{ file(record.manifest.book, part:$0) == nil }) else {
            records[id]?.networkDeferred = false; try? persist(id); revision += 1; return
        }
        if !explicitPlaybackPriorities.isEmpty || (deferNonessential && id != priorityDownloadID) {
            records[id]?.networkDeferred = true; try? persist(id); revision += 1; return
        }
        guard record.addresses.indices.contains(part.index), let url = URL(string:record.addresses[part.index]) else { return }
        do {
            try FileManager.default.createDirectory(at:root.appending(path:id + "/" + record.transferId), withIntermediateDirectories:true,
                attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
            let name = id + "/" + record.transferId + "/" + partName(part)
            let resume = root.appending(path:name + ".resume")
            records[id]?.networkDeferred = false; try persist(id)
            let task = makeDownloadTask(session, url, try? Data(contentsOf: resume))
            task.taskDescription = name; task.priority = URLSessionTask.lowPriority
            working.insert(id)
            if var transfer = knownTransfer(task) {
                transfer.suspendedForPlayback = !explicitPlaybackPriorities.isEmpty
                priorityTransfers[task.taskIdentifier] = transfer
            }
            if explicitPlaybackPriorities.isEmpty { taskScheduling(task, .resume) }
        } catch { errors[id] = "Download paused. Check available device storage." }
    }
    func pause(_ id: String) async {
        records[id]?.userPaused = true; records[id]?.networkDeferred = false; try? persist(id)
        guard let session, let root else { return }
        let ticket = epoch
        for task in await enumerateTasks(session) where task.taskDescription?.hasPrefix(id + "/") == true {
            if let download = task as? URLSessionDownloadTask {
                let name = task.taskDescription ?? ""
                let data = await download.cancelByProducingResumeData()
                guard epoch == ticket, let transfer = records[id]?.transferId else { return }
                if let data, name.hasPrefix(id + "/" + transfer + "/") { try? data.write(to:root.appending(path:name + ".resume"), options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication]) }
            }
        }
        guard epoch == ticket else { return }
        priorityTransfers = priorityTransfers.filter { $0.value.book != id }
        working.remove(id)
    }
    @discardableResult func remove(_ id: String) async -> UUID? {
        guard let root else { return nil }; let ticket = epoch, intent = UUID()
        // Fence priority release and completion callbacks before enumerating.
        // Even an outstanding grant read must not recreate the removed record.
        removing[id] = intent; removalGenerations[id] = intent
        records[id]?.userPaused = true; records[id]?.networkDeferred = false; try? persist(id)
        priorityTransfers = priorityTransfers.filter { $0.value.book != id }
        if let session {
            let tasks = await enumerateTasks(session)
            guard epoch == ticket, removing[id] == intent else { return nil }
            for task in tasks where task.taskDescription?.hasPrefix(id + "/") == true { task.cancel() }
        }
        guard epoch == ticket, removing[id] == intent else { return nil }
        records.removeValue(forKey:id); editionReads.removeValue(forKey:id); working.remove(id); errors.removeValue(forKey:id); transferProgress.removeValue(forKey:id)
        try? FileManager.default.removeItem(at:root.appending(path:id)); try? FileManager.default.removeItem(at:root.appending(path:id + ".json")); revision += 1
        removing[id] = nil
        return intent
    }
    func clear() {
        deferredGeneration = UUID(); deferredTask?.cancel(); deferredTask = nil; priorityBook = nil
        explicitPlaybackPriorities.removeAll(); priorityTransfers.removeAll(); removing.removeAll(); removalGenerations.removeAll()
        epoch = UUID(); delegate?.invalidate(); session?.invalidateAndCancel(); session = nil; delegate = nil
        if let root { try? FileManager.default.removeItem(at:root) }
        root = nil; records = [:]; editionReads = [:]; working = []; errors = [:]; transferProgress = [:]; revision += 1
    }
    func checkpoint(_ id: String, position: Double? = nil, remoteStamp: Double? = nil, finished: Bool? = nil) {
        guard records[id] != nil else { return }
        if let position { records[id]?.lastPosition = position }
        if let remoteStamp { records[id]?.remoteStamp = remoteStamp }
        if let finished { records[id]?.finished = finished }
        try? persist(id)
    }
}

/// The system calls this delegate while the UI may be suspended. Move files before
/// returning; hand observation changes back to the UI actor. Never log URLs/tokens.
private final class BookDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let root: URL
    let identifier: String
    let completion: @Sendable (String, String?) -> Void
    let progress: @Sendable (String, Int64, Int64) -> Void
    private let lock = NSLock()
    private var valid = true
    private var progressAt: [Int:TimeInterval] = [:]
    init(root: URL, identifier: String, progress: @escaping @Sendable (String, Int64, Int64) -> Void, completion: @escaping @Sendable (String, String?) -> Void) {
        self.root = root; self.identifier = identifier; self.progress = progress; self.completion = completion
    }
    func invalidate() { lock.lock(); defer { lock.unlock() }; valid = false }
    private func name(_ task: URLSessionTask) -> String? {
        guard let value = task.taskDescription, value.range(of:"^[A-Za-z0-9_-]{1,128}/[a-f0-9-]{36}/[0-9]{1,4}\\.(mp3|m4b|flac|wav|aac|ogg)$", options:.regularExpression) != nil else { return nil }; return value
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock(); defer { lock.unlock() }
        let now = Date.timeIntervalSinceReferenceDate
        guard valid, let name = name(downloadTask), now-(progressAt[downloadTask.taskIdentifier] ?? 0) >= 0.25 else { return }
        progressAt[downloadTask.taskIdentifier] = now
        progress(name, max(0,totalBytesWritten), max(0,totalBytesExpectedToWrite))
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock(); defer { lock.unlock() }; guard valid, let name = name(downloadTask),
            let response = downloadTask.response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { return }
        do {
            let bytes = try location.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            guard bytes > 0 else { return }
            let destination = root.appending(path:name)
            try? FileManager.default.removeItem(at:destination)
            try FileManager.default.moveItem(at:location, to:destination)
            try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath:destination.path)
            try? FileManager.default.removeItem(at:root.appending(path:name + ".resume"))
        } catch { completion(name, "Download paused. Check device storage.") }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock(); defer { lock.unlock() }; guard valid, let name = name(task) else { return }
        progressAt.removeValue(forKey:task.taskIdentifier)
        if let data = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? data.write(to:root.appending(path:name + ".resume"), options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        }
        let code = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let message = error == nil && (200..<300).contains(code) && FileManager.default.fileExists(atPath:root.appending(path:name).path) ? nil : "Download paused. Your completed parts are saved."
        completion(name, message)
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [identifier] in AudiobookBackgroundEvents.finish(identifier) }
    }
}

@MainActor enum AudiobookBackgroundEvents {
    private static var handlers: [String: () -> Void] = [:]
    static func receive(_ id: String, handler: @escaping () -> Void) { handlers[id] = handler }
    static func finish(_ id: String) { handlers.removeValue(forKey:id)?() }
}
@MainActor final class ArrifyApplicationDelegate: NSObject, UIApplicationDelegate {
    private lazy var mediaIntentHandler = SiriMediaIntentHandler(model: AppRuntime.model)
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INPlayMediaIntent ? mediaIntentHandler : nil
    }
    func application(_ application: UIApplication, handle intent: INIntent, completionHandler: @escaping (INIntentResponse) -> Void) {
        guard let intent = intent as? INPlayMediaIntent else {
            completionHandler(INPlayMediaIntentResponse(code: .failure, userActivity: nil)); return
        }
        Task { completionHandler(await mediaIntentHandler.handle(intent: intent)) }
    }
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        guard connectingSceneSession.role == .windowApplication else { return connectingSceneSession.configuration }
        let configuration = UISceneConfiguration(name: connectingSceneSession.configuration.name,
                                                  sessionRole: connectingSceneSession.role)
        configuration.delegateClass = HomeScreenQuickActionSceneDelegate.self
        return configuration
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        AudiobookBackgroundEvents.receive(identifier, handler:completionHandler)
    }
}
