import Foundation

/// A small cross-process operational log. It cannot represent account, playback,
/// media or network identifiers, error descriptions, tokens, or arbitrary text.
public enum RemoteDiagnosticRing {
    public static let maximumBytes = 16 * 1024
    public static let maximumEvents = 64
    public enum Event: String, Codable, Sendable {
        case commandStarted, commandConfirmed, commandFailed, verificationFailed, authorizationFailed, requestRejected, requestFailed, sessionExpired, sessionEnded, tokenChanged, sessionRegistered, primaryRequested, primaryRequestFailed, primaryDeferred, primaryConfirmed, sessionRetained, verificationStarted
        case listenerReady, listenerWaiting, listenerFailed, presencePublished
    }
    /// Optional closed metadata keeps existing event values and older exports
    /// readable. No operation may contribute arbitrary text or an identifier.
    public enum Process: String, Codable, Sendable { case application, remoteExtension }
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case discoveryProof, grantCreation, grantStorage, initialRead
        case systemList, systemStart, systemUpdate, systemEnd, systemPrimary, fallbackCleanup
        case extensionStartup, grantLoad, requestBuild, challenge, read, registration, control, receipt, end, localProof, responseDecode, stateValidation
        case ownerListener, ownerPublication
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
    /// This is evidence only, never routing policy, authorization, or an error
    /// description. Unknown domains contribute no numeric code. DNS names are
    /// deliberately not classified as public: they can resolve to a home server.
    public struct ErrorDetail: Codable, Sendable, Equatable {
        public enum Domain: String, Codable, Sendable { case url, posix, cocoa, avFoundation, osStatus, cfNetwork }
        public enum EndpointKind: String, Codable, Sendable { case privateAddress, address, localName, dnsName, loopback, unknown }
        public enum Scheme: String, Codable, Sendable { case http, https, unknown }
        public enum Rejection: String, Codable, Sendable {
            case localNetworkRequired = "local_network_required"
            case ownerSessionRequired = "owner_session_required"
            case accountUnavailable = "account_unavailable"
            case unauthenticated, invalidGrant = "invalid_grant", playbackChanged = "playback_changed", rateLimited = "rate_limited"
        }
        public let domain: Domain?
        public let code: Int?
        public let underlyingDomain: Domain?
        public let underlyingCode: Int?
        public let httpStatus: Int?
        public let rejection: Rejection?
        public let endpointKind: EndpointKind?
        public let scheme: Scheme?

        public init(_ error: any Error, endpoint: String? = nil, httpStatus: Int? = nil, rejection: Rejection? = nil) {
            let detail = error as NSError
            let top = Self.safeCode(detail)
            domain = top?.0; code = top?.1
            let underlying = (detail.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap(Self.safeCode)
            underlyingDomain = underlying?.0; underlyingCode = underlying?.1
            if let apiError = error as? APIError, case let .rejected(status, value, _) = apiError {
                self.httpStatus = (100...599).contains(status) ? status : nil
                self.rejection = Rejection(rawValue: value)
            } else {
                self.httpStatus = httpStatus.flatMap { (100...599).contains($0) ? $0 : nil }
                self.rejection = rejection
            }
            if let endpoint {
                let url = URL(string: endpoint)
                scheme = Scheme(rawValue: url?.scheme?.lowercased() ?? "") ?? .unknown
                endpointKind = Self.endpointKind(url?.host)
            } else { endpointKind = nil; scheme = nil }
        }
        private static func safeCode(_ error: NSError) -> (Domain, Int)? {
            let domains: [String: Domain] = [NSURLErrorDomain: .url, NSPOSIXErrorDomain: .posix,
                NSCocoaErrorDomain: .cocoa, "AVFoundationErrorDomain": .avFoundation, "NSOSStatusErrorDomain": .osStatus,
                "kCFErrorDomainCFNetwork": .cfNetwork]
            guard let domain = domains[error.domain], (-2_147_483_648...2_147_483_647).contains(error.code) else { return nil }
            return (domain, error.code)
        }
        private static func endpointKind(_ value: String?) -> EndpointKind {
            guard let host = value?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !host.isEmpty else { return .unknown }
            if host == "localhost" || host == "::1" { return .loopback }
            if host.hasSuffix(".local") { return .localName }
            let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
            let octets = pieces.compactMap { Int($0) }
            if pieces.count == 4, octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
                if octets[0] == 127 { return .loopback }
                if octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
                    (octets[0] == 192 && octets[1] == 168) || (octets[0] == 169 && octets[1] == 254) { return .privateAddress }
                return .address
            }
            if host.contains(":") {
                if host.hasPrefix("fc") || host.hasPrefix("fd") || ["fe8", "fe9", "fea", "feb"].contains(where: { host.hasPrefix($0) }) { return .privateAddress }
                return .address
            }
            return .dnsName
        }
        fileprivate var valid: Bool {
            let validCode: (Int?) -> Bool = { $0.map { (-2_147_483_648...2_147_483_647).contains($0) } ?? true }
            return (domain == nil) == (code == nil) && (underlyingDomain == nil) == (underlyingCode == nil) &&
                validCode(code) && validCode(underlyingCode) && (httpStatus.map { (100...599).contains($0) } ?? true)
        }
    }
    public struct Entry: Codable, Sendable {
        public let event: Event
        public let timestamp: Double
        /// 0: <250ms, 1: <1s, 2: <3s, 3: <10s, 4: >=10s.
        public let latencyBucket: Int?
        public let process: Process?
        public let stage: Stage?
        public let failure: Failure?
        public let action: Action?
        public let detail: ErrorDetail?
        public init(event: Event, timestamp: Double, latencySeconds: Double? = nil,
                    process: Process? = nil, stage: Stage? = nil, failure: Failure? = nil, action: Action? = nil,
                    detail: ErrorDetail? = nil) {
            self.event = event; self.timestamp = timestamp.rounded(.down)
            self.process = process; self.stage = stage; self.failure = failure
            self.action = action
            self.detail = detail
            if let seconds = latencySeconds, seconds.isFinite, seconds >= 0 {
                latencyBucket = seconds < 0.25 ? 0 : seconds < 1 ? 1 : seconds < 3 ? 2 : seconds < 10 ? 3 : 4
            } else { latencyBucket = nil }
        }
        fileprivate func valid(now: Double) -> Bool {
            timestamp.isFinite && now.isFinite && timestamp >= 0 && timestamp >= now - 7 * 86400 && timestamp <= now + 300
                && (latencyBucket.map { (0...4).contains($0) } ?? true)
                && (detail?.valid ?? true)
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
