import Foundation

struct CacheDownloadAttemptResult: @unchecked Sendable {
    let file: URL?
    let response: HTTPURLResponse?
    let error: (any Error)?
    let resumeData: Data?
    let totalWritten: Int64
    let resumedOffset: Int64
    let elapsed: TimeInterval
    let secondsSinceProgress: TimeInterval
    var newBytes: Int64 { max(0, totalWritten - resumedOffset) }
}

/// One bounded transfer attempt, not a second scheduler. The existing cache owns
/// logical retry/admission/authorization. All URLSession callbacks drain before
/// the awaiting worker gets its result and may relinquish its reservation.
final class CacheDownloadAttempt: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CacheDownloadAttemptResult, Never>?
    private let pool: CacheDownloadPool
    private var task: URLSessionDownloadTask?
    private var stopRequested = false
    private var preserve = true
    private var cancelCallbackPending = false
    private var cancelCallbackDone = false
    private var didComplete = false
    private var file: URL?
    private var response: HTTPURLResponse?
    private var error: (any Error)?
    private var opaque: Data?
    private var written: Int64 = 0
    private var offset: Int64 = 0
    private var started: TimeInterval = 0
    private var progressAt: TimeInterval = 0
    private var reportedAt: TimeInterval = 0
    private let staging: URL
    private let progress: @Sendable (Int64, Int64) -> Void
    private let metrics: @Sendable (URLSessionTask, URLSessionTaskMetrics) -> Void

    init(pool: CacheDownloadPool, staging: URL, progress: @escaping @Sendable (Int64, Int64) -> Void,
         metrics: @escaping @Sendable (URLSessionTask, URLSessionTaskMetrics) -> Void) {
        self.pool = pool; self.staging = staging; self.progress = progress; self.metrics = metrics
    }
    func run(request: URLRequest, resumeData: Data?, multipath: Bool, cellular: Bool) async -> CacheDownloadAttemptResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task: URLSessionDownloadTask
                do { task = try pool.makeTask(request: request, resumeData: resumeData, multipath: multipath,
                                              cellular: cellular, attempt: self) }
                catch {
                    continuation.resume(returning: CacheDownloadAttemptResult(file: nil, response: nil, error: error,
                        resumeData: nil, totalWritten: 0, resumedOffset: 0, elapsed: 0, secondsSinceProgress: 0))
                    return
                }
                lock.lock()
                self.continuation = continuation; self.task = task
                started = ProcessInfo.processInfo.systemUptime; progressAt = started
                let cancel = stopRequested
                lock.unlock()
                task.resume()
                if cancel { stop(preservingPartial: true) }
                completeIfReady() // shutdown can complete a suspended task before registration finishes
            }
        } onCancel: { self.stop(preservingPartial: true) }
    }
    /// Discard/revocation is irreversible, even if the parent cancellation
    /// handler concurrently requests resumable preemption later.
    func stop(preservingPartial requested: Bool) {
        lock.lock()
        stopRequested = true; preserve = preserve && requested
        let task = self.task
        let capture = preserve && !cancelCallbackPending && !didComplete && task != nil
        if capture { cancelCallbackPending = true }
        let discard = !preserve
        lock.unlock()
        guard let task else { return }
        if capture {
            task.cancel(byProducingResumeData: { [self] data in
                lock.lock(); if preserve, let data { opaque = data }; cancelCallbackDone = true; lock.unlock()
                completeIfReady()
            })
        } else if discard { task.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil) // preserve current no-cross-origin redirect boundary
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        lock.lock(); offset = max(0, fileOffset); written = offset
        progressAt = ProcessInfo.processInfo.systemUptime; lock.unlock()
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if totalBytesWritten > written { written = totalBytesWritten; progressAt = now }
        let publish = now - reportedAt >= 1
        if publish { reportedAt = now }
        lock.unlock()
        if publish { progress(max(0, totalBytesWritten), max(0, totalBytesExpectedToWrite)) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The system location disappears when this delegate callback returns.
        // Move synchronously before yielding. No completed/ready cache state yet.
        let destination = staging.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: destination.path)
            lock.lock(); file = destination; response = downloadTask.response as? HTTPURLResponse; lock.unlock()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            lock.lock(); self.error = error; lock.unlock()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        self.error = self.error ?? error; response = response ?? task.response as? HTTPURLResponse
        if preserve, opaque == nil, let data = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { opaque = data }
        didComplete = true
        lock.unlock()
        completeIfReady()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        self.metrics(task, metrics)
    }
    private func completeIfReady() {
        lock.lock()
        guard didComplete, !cancelCallbackPending || cancelCallbackDone, let continuation else { lock.unlock(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let result = CacheDownloadAttemptResult(file: file, response: response, error: error,
            resumeData: preserve ? opaque : nil, totalWritten: written, resumedOffset: offset,
            elapsed: max(0, now - started), secondsSinceProgress: max(0, now - progressAt))
        let task = self.task
        self.continuation = nil; self.task = nil; opaque = nil
        lock.unlock()
        if let task { pool.finished(task) }
        continuation.resume(returning: result)
    }
}

/// Reusable cache-owned connections. One current cache worker remains the only
/// scheduler; this pool only dispatches callbacks to their exact attempt object.
final class CacheDownloadPool: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let resourceTimeout: TimeInterval
    init(resourceTimeout: TimeInterval = CacheTransferBudget.attemptSeconds) {
        self.resourceTimeout = resourceTimeout.isFinite ? max(0.1, min(CacheTransferBudget.attemptSeconds, resourceTimeout)) : CacheTransferBudget.attemptSeconds
        super.init()
    }
    private struct Key: Hashable { let multipath: Bool; let cellular: Bool }
    private let lock = NSLock()
    private let queue: OperationQueue = {
        let value = OperationQueue(); value.maxConcurrentOperationCount = 1; value.qualityOfService = .utility; return value
    }()
    private var sessions: [Key: URLSession] = [:]
    private var attempts: [ObjectIdentifier: CacheDownloadAttempt] = [:]
    private var closed = false
    func makeTask(request: URLRequest, resumeData: Data?, multipath: Bool, cellular: Bool,
                  attempt: CacheDownloadAttempt) throws -> URLSessionDownloadTask {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw URLError(.cancelled) }
        let key = Key(multipath: multipath, cellular: cellular)
        let session: URLSession
        if let existing = sessions[key] { session = existing }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = resourceTimeout
            configuration.httpMaximumConnectionsPerHost = 1
            // Cellular restrictions cap even requests embedded in resume data.
            // Expensive access additionally requires original-policy validation.
            configuration.allowsCellularAccess = cellular; configuration.allowsExpensiveNetworkAccess = cellular
            configuration.allowsConstrainedNetworkAccess = false
            configuration.multipathServiceType = multipath ? .handover : .none
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            sessions[key] = session
        }
        let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: request)
        attempts[ObjectIdentifier(task)] = attempt
        return task
    }
    func finished(_ task: URLSessionTask) { lock.lock(); attempts.removeValue(forKey: ObjectIdentifier(task)); lock.unlock() }
    private func attempt(_ task: URLSessionTask) -> CacheDownloadAttempt? {
        lock.lock(); defer { lock.unlock() }; return attempts[ObjectIdentifier(task)]
    }
    /// Explicit owner shutdown breaks the session/delegate retain cycle. Keep
    /// callback routing until cancellation/drain completes each awaiting task.
    func shutdown() {
        lock.lock(); closed = true
        let sessions = Array(self.sessions.values), attempts = Array(self.attempts.values)
        self.sessions = [:]; lock.unlock()
        for attempt in attempts { attempt.stop(preservingPartial: false) }
        for session in sessions { session.invalidateAndCancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        attempt(downloadTask)?.urlSession(session, downloadTask: downloadTask, didResumeAtOffset: fileOffset, expectedTotalBytes: expectedTotalBytes)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        attempt(downloadTask)?.urlSession(session, downloadTask: downloadTask, didWriteData: bytesWritten,
            totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        attempt(downloadTask)?.urlSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        attempt(task)?.urlSession(session, task: task, didCompleteWithError: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        attempt(task)?.urlSession(session, task: task, didFinishCollecting: metrics)
    }
}
