import Foundation

enum CacheTransferBudget {
    static let attemptSeconds: TimeInterval = 180
    static let activeSeconds: TimeInterval = 3300
    static let maximumAttempts = 20
    static func permitsAttempt(activeSeconds used: TimeInterval, attempts: Int) -> Bool {
        used.isFinite && used >= 0 && used + attemptSeconds <= activeSeconds &&
            attempts >= 0 && attempts < maximumAttempts
    }
}

/// Private, memory-only lifetime proof. Never export these values or resume data.
struct CachePartialIdentity: Equatable, Sendable {
    let accountGeneration: UUID // AudioCache.reset generation, not an account ID.
    let representation: String // track/sourceRevision/profile key; private only.
    let ownerEpoch: Int
    let playbackDeviceGeneration: UUID // opaque local authorization identity.
    let expectedBytes: Int64
}
struct CachePartialAuthorization: Sendable {
    let identity: CachePartialIdentity
    let stillInAuthorizedWindow: Bool
    let originalOriginStillPermitted: Bool
}
/// Public request flags declared when the original GET starts. These are
/// separate from URLSession configuration: opaque requests can override it.
struct CachePartialNetworkPolicy: Sendable {
    let cellular: Bool
    let expensive: Bool
    let constrained: Bool
    init(request: URLRequest) {
        cellular = request.allowsCellularAccess
        expensive = request.allowsExpensiveNetworkAccess
        constrained = request.allowsConstrainedNetworkAccess
    }
    init(cellular: Bool, expensive: Bool, constrained: Bool) {
        self.cellular = cellular; self.expensive = expensive; self.constrained = constrained
    }
    func allowsResume(under current: Self) -> Bool {
        (!cellular || current.cellular) && (!expensive || current.expensive) && (!constrained || current.constrained)
    }
}
struct CachePartial: Sendable {
    let identity: CachePartialIdentity
    let originalURL: URL // original signed URL remains private; NEVER rewrite opaque data.
    let originalGrantExpires: Date
    let validator: String // require recorded strong ETag for this backend.
    let requestPolicy: CachePartialNetworkPolicy
    let resumeData: Data // system-produced, unmodified; never log/parse.
    let lastObservedWrittenBytes: Int64
    let createdUptime: TimeInterval
    let activeTransferSeconds: TimeInterval
    let attempts: Int

    /// Full representation + metadata is deliberately conservative. Opaque
    /// platform partial paths cannot be inspected/deleted via public APIs.
    var reservation: Int64? {
        guard identity.expectedBytes > 0, resumeData.count <= 512 * 1024,
              lastObservedWrittenBytes >= 0, lastObservedWrittenBytes <= identity.expectedBytes else { return nil }
        let (bytes, overflow) = identity.expectedBytes.addingReportingOverflow(Int64(resumeData.count))
        return overflow ? nil : bytes
    }
    func mayResume(_ authorization: CachePartialAuthorization, now: Date,
                   nowUptime: TimeInterval, capacity: Int64, otherReservations: Int64) -> Bool {
        guard authorization.identity == identity, authorization.stillInAuthorizedWindow,
              authorization.originalOriginStillPermitted,
              originalURL.scheme?.lowercased() == "https",
              !resumeData.isEmpty, !validator.isEmpty, !validator.hasPrefix("W/"),
              originalGrantExpires.timeIntervalSince(now) > 30,
              nowUptime >= createdUptime, nowUptime - createdUptime < 3600,
              CacheTransferBudget.permitsAttempt(activeSeconds: activeTransferSeconds, attempts: attempts),
              otherReservations >= 0, capacity >= otherReservations,
              let reservation, reservation <= capacity - otherReservations else { return false }
        return true
    }
}
