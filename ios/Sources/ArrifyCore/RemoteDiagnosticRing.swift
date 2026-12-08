import Foundation

/// A small cross-process operational log. It cannot represent account, playback,
/// media or network identifiers, error descriptions, tokens, or arbitrary text.
public enum RemoteDiagnosticRing {
    public static let maximumBytes = 16 * 1024
    public static let maximumEvents = 64
    public enum Event: String, Codable, Sendable {
        case commandStarted, commandConfirmed, commandFailed, verificationFailed, authorizationFailed, requestRejected, requestFailed, sessionExpired, sessionEnded, tokenChanged, sessionRegistered, primaryRequested, primaryRequestFailed, primaryDeferred, primaryConfirmed, sessionRetained, verificationStarted
    }
    /// Optional closed metadata keeps existing event values and older exports
    /// readable. No operation may contribute arbitrary text or an identifier.
    public enum Process: String, Codable, Sendable { case application, remoteExtension }
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case discoveryProof, grantCreation, grantStorage, initialRead
        case systemList, systemStart, systemUpdate, systemEnd, systemPrimary, fallbackCleanup
        case extensionStartup, grantLoad, requestBuild, challenge, read, registration, control, receipt, end, localProof, responseDecode, stateValidation
    }
    public enum Action: String, Codable, Sendable { case challenge, read, register, control, receipt, end }
    public enum Failure: String, Codable, Sendable, CaseIterable {
        case cancelled, timeout, network, authorization, httpRejected, decoding, invalidData, systemInternal, other
        case storageMissing, storageLocked, storageDenied, expired
        public static func classify(_ error: any Error) -> Self {
            if RequestCancellation.matches(error) { return .cancelled }
            if error is DecodingError || error is EncodingError { return .decoding }
            if let error = error as? APIError {
                switch error {
                case .signInRequired: return .authorization
                case .invalidEndpoint, .invalidResponse: return .invalidData
                case .rejected(let status, _, _): return status == 401 || status == 403 ? .authorization : .httpRejected
                default: break
                }
            }
            let detail = error as NSError
            if detail.domain == NSURLErrorDomain {
                switch detail.code {
                case NSURLErrorTimedOut: return .timeout
                case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication: return .authorization
                case NSURLErrorBadURL, NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse: return .invalidData
                default: return .network
                }
            }
            return .other
        }
    }
    public struct Entry: Codable, Sendable {
        public let event: Event
        public let timestamp: Double
        /// 0: <250ms, 1: <1s, 2: <3s, 3: <10s, 4: >=10s. Never a raw URL/code.
        public let latencyBucket: Int?
        public let process: Process?
        public let stage: Stage?
        public let failure: Failure?
        public let action: Action?
        public init(event: Event, timestamp: Double, latencySeconds: Double? = nil,
                    process: Process? = nil, stage: Stage? = nil, failure: Failure? = nil, action: Action? = nil) {
            self.event = event; self.timestamp = timestamp.rounded(.down)
            self.process = process; self.stage = stage; self.failure = failure
            self.action = action
            if let seconds = latencySeconds, seconds.isFinite, seconds >= 0 {
                latencyBucket = seconds < 0.25 ? 0 : seconds < 1 ? 1 : seconds < 3 ? 2 : seconds < 10 ? 3 : 4
            } else { latencyBucket = nil }
        }
        fileprivate func valid(now: Double) -> Bool {
            timestamp.isFinite && now.isFinite && timestamp >= 0 && timestamp >= now - 7 * 86400 && timestamp <= now + 300
                && (latencyBucket.map { (0...4).contains($0) } ?? true)
        }
    }
    public static func decode(_ data: Data?, now: Double) -> [Entry] {
        guard let data, data.count <= maximumBytes, let values = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return Array(values.filter { $0.valid(now: now) }.suffix(maximumEvents))
    }
    public static func encode(_ values: [Entry], now: Double) -> Data {
        var safe = Array(values.filter { $0.valid(now: now) }.suffix(maximumEvents))
        while let data = try? JSONEncoder().encode(safe) {
            if data.count <= maximumBytes { return data }
            guard !safe.isEmpty else { break }; safe.removeFirst()
        }
        return Data("[]".utf8)
    }
}

/// Collection status is intentionally coarse: never include a path, credential,
/// underlying error description, or Keychain item identity in an export.
public struct DiagnosticCollection: Sendable {
    public enum Status: String, Sendable { case complete, empty, unavailable, invalid }
    public let data: Data
    public let count: Int
    public let status: Status
    public var readable: Bool { status == .complete || status == .empty }
    public init(data: Data, count: Int, status: Status) {
        self.data = data; self.count = count; self.status = status
    }
}

public enum DiagnosticCollectionFailure: String, Error, Sendable {
    case playbackUnavailable, playbackInvalid, performanceUnavailable, performanceInvalid, remoteUnavailable, remoteInvalid
}
