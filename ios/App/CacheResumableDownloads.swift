import Foundation
import ArrifyCore

/// A verified server may deliberately defer speculative work for current Play.
/// Keep this distinct from real transfer failures and authorization cooldowns.
struct CachePlaybackPriorityDeferral: Error {
    let seconds: TimeInterval
    init?(response: HTTPURLResponse) {
        guard response.statusCode == 503,
              response.value(forHTTPHeaderField: "X-Arrify-Deferred") == "playback-priority" else { return nil }
        let requested = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 1
        seconds = requested.isFinite ? min(5, max(1, requested)) : 1
    }
}

@MainActor final class CacheResumableDownloads {
    enum Failure: Error { case busy, invalidRepresentation, workBudget, response(Int), invalidCompletion }
    struct Completion {
        let file: URL
        let response: HTTPURLResponse
        let resumedWholeFile: Bool
    }
    typealias AttemptOperation = @MainActor (CacheDownloadAttempt, URLRequest, Data?, Bool, Bool) async -> CacheDownloadAttemptResult
    typealias CheckpointPause = @MainActor () async throws -> Void
    private let perform: AttemptOperation
    private let checkpointPause: CheckpointPause
    init(perform: @escaping AttemptOperation = { attempt, request, resumeData, multipath, cellular in
        await attempt.run(request: request, resumeData: resumeData, multipath: multipath, cellular: cellular)
    }, checkpointPause: @escaping CheckpointPause = { try await Task.sleep(for: .seconds(1)) }) {
        self.perform = perform; self.checkpointPause = checkpointPause
    }
    nonisolated let pool = CacheDownloadPool()
    nonisolated func shutdown() { pool.shutdown() }
    private var partial: CachePartial?
    private var active: CacheDownloadAttempt?
    private var revocation = UUID()
    var reservedPartialBytes: Int64 { partial?.reservation ?? 0 }
    func reservation(excluding representation: String?) -> Int64 {
        partial?.identity.representation == representation ? 0 : reservedPartialBytes
    }
    func retainOnly(_ representations: Set<String>, capacity: Int64) {
        if let partial, !representations.contains(partial.identity.representation) || (partial.reservation ?? .max) > capacity { self.partial = nil }
    }
    /// Synchronous revocation fence precedes cancellation/draining. Late old
    /// callbacks may complete but cannot restore a previous account's partial.
    func revoke() { revocation = UUID(); partial = nil; active?.stop(preservingPartial: false) }
    func dropPartial() { partial = nil }
    func hasPartial(for representation: String) -> Bool { partial?.identity.representation == representation }

    func download(originalURL freshURL: URL, expires: Date?, identity: CachePartialIdentity,
                  staging: URL, multipath: Bool, cellular: Bool,
                  valid: @escaping @MainActor () -> Bool,
                  canRetain: @escaping @MainActor (Int64) -> Bool,
                  progress: @escaping @Sendable (Int64, Int64) -> Void,
                  beforeAttempt: @escaping @MainActor (URL) async throws -> Void,
                  metricsForAttempt: @escaping @MainActor () -> @Sendable (URLSessionTask, URLSessionTaskMetrics) -> Void) async throws -> Completion {
        guard active == nil else { throw Failure.busy }
        let ticket = revocation
        let now = Date(), uptime = ProcessInfo.processInfo.systemUptime
        let currentRequestPolicy = CachePartialNetworkPolicy(cellular: cellular, expensive: cellular, constrained: false)
        var saved: CachePartial?
        if let partial, partial.identity.representation == identity.representation {
            let authorization = CachePartialAuthorization(identity: identity, stillInAuthorizedWindow: valid(),
                originalOriginStillPermitted: Self.origin(partial.originalURL) == Self.origin(freshURL))
            if partial.requestPolicy.allowsResume(under: currentRequestPolicy),
               partial.mayResume(authorization, now: now, nowUptime: uptime,
                                 capacity: .max, otherReservations: 0), canRetain(partial.reservation ?? .max) {
                saved = partial
            } else { self.partial = nil }
            // Keep the eligible record until the actual task starts: cancellation
            // or failed proof while awaiting beforeAttempt must not lose it.
        }
        var url = saved?.originalURL ?? freshURL
        var grantExpiry = saved?.originalGrantExpires ?? expires
        let created = saved?.createdUptime ?? uptime
        var totalWork = saved?.activeTransferSeconds ?? 0
        var attempts = saved?.attempts ?? 0
        var freshFallbackUsed = false
        while true {
            try Task.checkCancellation()
            guard revocation == ticket, valid() else { throw CancellationError() }
            guard CacheTransferBudget.permitsAttempt(activeSeconds: totalWork, attempts: attempts) else { throw Failure.workBudget }
            if let grantExpiry, grantExpiry.timeIntervalSinceNow <= 30 { throw Failure.invalidRepresentation }
            attempts += 1
            var request = URLRequest(url: url)
            request.httpMethod = "GET"; request.networkServiceType = .background
            // Advisory demotion only; normal grant/owner checks still apply.
            // Foundation retains this original request in its opaque resume data.
            request.setValue("prefetch", forHTTPHeaderField: "X-Arrify-Work")
            request.allowsCellularAccess = currentRequestPolicy.cellular
            request.allowsExpensiveNetworkAccess = currentRequestPolicy.expensive
            request.allowsConstrainedNetworkAccess = currentRequestPolicy.constrained
            try await beforeAttempt(url) // root API transfer-provenance ticket before this actual GET
            try Task.checkCancellation()
            guard revocation == ticket, valid() else { throw CancellationError() }
            let metrics = metricsForAttempt() // capture current path ticket now, never at late metrics delivery
            let attempt = CacheDownloadAttempt(pool: pool, staging: staging, progress: progress, metrics: metrics)
            active = attempt
            if partial?.identity.representation == identity.representation { partial = nil }
            let resumed = saved != nil
            let result = await perform(attempt, request, saved?.resumeData, multipath, cellular)
            active = nil // callback+download task are drained; no new transfer is started yet
            totalWork += min(max(0, result.elapsed), CacheTransferBudget.attemptSeconds)
            guard revocation == ticket, valid() else {
                if let file = result.file { try? FileManager.default.removeItem(at: file) }
                throw CancellationError()
            }
            // A failed resumed connection may return new opaque data before
            // any headers. Carry forward only its already validated metadata;
            // a response with changed/missing validators never inherits it.
            let priorWithoutHeaders = result.response == nil ? saved : nil
            let etag = result.response?.value(forHTTPHeaderField: "ETag") ?? priorWithoutHeaders?.validator
            let strongETag = etag.flatMap { !$0.isEmpty && !$0.hasPrefix("W/") ? $0 : nil }
            let sameValidator = saved == nil || strongETag == saved?.validator
            // HTTP error bodies are completed downloads too. Classify them
            // before whole-file validation, preserving actual status evidence.
            let status = result.response?.statusCode ?? 0
            if let response = result.response, let deferred = CachePlaybackPriorityDeferral(response: response) {
                if let file = result.file { try? FileManager.default.removeItem(at: file) }
                // The error body supplies no media validators/resume state.
                // Preserve the old checkpoint, but charge this actual attempt
                // and work so repeated priority responses cannot reset its cap.
                if let saved {
                    guard CacheTransferBudget.permitsAttempt(activeSeconds: totalWork, attempts: attempts) else {
                        throw Failure.workBudget
                    }
                    let charged = CachePartial(identity: saved.identity, originalURL: saved.originalURL,
                        originalGrantExpires: saved.originalGrantExpires, validator: saved.validator,
                        requestPolicy: saved.requestPolicy, resumeData: saved.resumeData,
                        lastObservedWrittenBytes: saved.lastObservedWrittenBytes, createdUptime: saved.createdUptime,
                        activeTransferSeconds: totalWork, attempts: attempts)
                    if let reservation = charged.reservation, canRetain(reservation) { partial = charged }
                }
                throw deferred
            }
            if status >= 300 {
                if let file = result.file { try? FileManager.default.removeItem(at: file) }
                if resumed, status == 416, !freshFallbackUsed {
                    freshFallbackUsed = true; saved = nil; url = freshURL; grantExpiry = expires
                    continue
                }
                throw APIError.rejected(status: status, code: "cache_http_failure", message: "The download could not be completed.")
            }
            if result.error == nil, let file = result.file, let response = result.response {
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
                let allowedStatus = response.statusCode == 200 || (resumed && response.statusCode == 206 && sameValidator &&
                    Self.validRange(response, offset: result.resumedOffset, expected: identity.expectedBytes))
                guard allowedStatus, sameValidator, size == identity.expectedBytes,
                      response.url == url else {
                    try? FileManager.default.removeItem(at: file); throw Failure.invalidCompletion
                }
                return Completion(file: file, response: response, resumedWholeFile: resumed && response.statusCode == 206)
            }
            if let file = result.file { try? FileManager.default.removeItem(at: file) }
            let code = result.response?.statusCode ?? 0
            let wasAuthorizedResponse = code == 200 || code == 206 || priorWithoutHeaders != nil
            let rangeSupported = result.response?.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes" || priorWithoutHeaders != nil
            let retainedWritten = max(result.totalWritten, priorWithoutHeaders?.lastObservedWrittenBytes ?? 0)
            var retained: CachePartial?
            if let data = result.resumeData, let grantExpiry, let strongETag,
               wasAuthorizedResponse, sameValidator,
               rangeSupported, retainedWritten > 0,
               CacheTransferBudget.permitsAttempt(activeSeconds: totalWork, attempts: attempts) {
                let candidate = CachePartial(identity: identity, originalURL: url,
                    originalGrantExpires: grantExpiry, validator: strongETag,
                    // A less-restricted new preference must not falsely label
                    // the old opaque request as more permissive than it was.
                    requestPolicy: saved?.requestPolicy ?? CachePartialNetworkPolicy(request: request), resumeData: data,
                    lastObservedWrittenBytes: retainedWritten, createdUptime: created,
                    activeTransferSeconds: totalWork, attempts: attempts)
                if let bytes = candidate.reservation, canRetain(bytes) { retained = candidate }
            }
            // Preserve before propagating cancellation: parent Task cancellation
            // does not mean the file was corrupt or its useful prefix vanished.
            // A farther asset must not overwrite/discard an earlier retained
            // prefix merely because the one worker continued past its backoff.
            if partial == nil || partial?.identity.representation == identity.representation { partial = retained }
            if Task.isCancelled { throw CancellationError() }
            let checkpoint = (result.error as? URLError)?.code == .timedOut && result.elapsed >= 175 &&
                result.secondsSinceProgress < 30 && result.newBytes > 0
            if checkpoint, let retained {
                saved = retained
                try await checkpointPause() // retain through cancellation while yielding
                if partial?.identity.representation == identity.representation { partial = nil }
                continue
            }
            // Unsupported resume/temp eviction/416 gets at most one fresh
            // attempt. Real network failure after that returns to existing backoff.
            if resumed, retained == nil, !freshFallbackUsed, code != 401, code != 403 {
                freshFallbackUsed = true; saved = nil; url = freshURL; grantExpiry = expires
                continue
            }
            if let error = result.error { throw error }
            throw Failure.response(code)
        }
    }
    private static func origin(_ url: URL) -> String? {
        guard let host = url.host, url.scheme?.lowercased() == "https" else { return nil }
        return "https://" + host.lowercased() + ":" + String(url.port ?? 443)
    }
    private static func validRange(_ response: HTTPURLResponse, offset: Int64, expected: Int64) -> Bool {
        guard let header = response.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
              header.hasPrefix("bytes "), expected > 0 else { return false }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int64(parts[1]) == expected else { return false }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        return bounds.count == 2 && Int64(bounds[0]) == offset && offset >= 0 && offset < expected &&
            Int64(bounds[1]) == expected - 1
    }
}
