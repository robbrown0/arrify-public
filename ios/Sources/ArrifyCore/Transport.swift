import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPResult: Sendable {
    public let status: Int
    public let data: Data
    public let retryAfterSeconds: Double?
    public let playbackPriorityDeferred: Bool
    public init(status: Int, data: Data, retryAfterSeconds: Double? = nil, playbackPriorityDeferred: Bool = false) { self.status = status; self.data = data; self.retryAfterSeconds = retryAfterSeconds; self.playbackPriorityDeferred = status == 503 && playbackPriorityDeferred }
}
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResult
    func send(_ request: URLRequest, multipath: RequestMultipathPolicy) async throws -> HTTPResult
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws
}
enum ListeningEventPolicy {
    // The server may be silent between its ten-second keepalives. Ordinary
    // eight-second API reads must not override this stream's idle allowance.
    static let idleTimeout: TimeInterval = 25
    static let resourceTimeout: TimeInterval = 120
}
private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    let diagnostic: (@Sendable (String) -> Void)?
    let source: String
    let policy: RequestMultipathPolicy
    init(source: String = "api", policy: RequestMultipathPolicy = .none, diagnostic: (@Sendable (String) -> Void)? = nil) {
        self.source = source; self.policy = policy; self.diagnostic = diagnostic
    }
    #if !canImport(FoundationNetworking)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let diagnostic else { return }
        for event in NetworkDiagnosticMetrics.events(task: task, metrics: metrics, source: source, configured: policy) { diagnostic(event) }
    }
    #endif
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
public final class SessionTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let images: URLSession
    private let commands: URLSession
    private let multipathEnabled: @Sendable () -> Bool
    public init(diagnostic: (@Sendable (String) -> Void)? = nil, multipathEnabled: (@Sendable () -> Bool)? = nil) {
        // Foundation is available on the macOS contract-test host too, but its
        // multipathServiceType configuration API is iOS-only. Unsupported hosts
        // keep the ordinary transport and truthful configured-policy diagnostics.
        #if os(iOS) && !targetEnvironment(macCatalyst)
        self.multipathEnabled = multipathEnabled ?? { false }
        let commandPolicy: RequestMultipathPolicy = multipathEnabled == nil ? .none : .interactive
        #else
        self.multipathEnabled = { false }
        let commandPolicy: RequestMultipathPolicy = .none
        #endif
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: RejectRedirects(diagnostic: diagnostic), delegateQueue: nil)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if commandPolicy == .interactive { config.multipathServiceType = .interactive }
        #endif
        commands = URLSession(configuration: config, delegate: RejectRedirects(policy: commandPolicy, diagnostic: diagnostic), delegateQueue: nil)
        let artwork = URLSessionConfiguration.ephemeral
        artwork.urlCache = nil; artwork.httpCookieStorage = nil; artwork.httpShouldSetCookies = false
        artwork.timeoutIntervalForRequest = 5; artwork.timeoutIntervalForResource = 8
        artwork.httpMaximumConnectionsPerHost = 3
        images = URLSession(configuration: artwork, delegate: RejectRedirects(source: "artwork", diagnostic: diagnostic), delegateQueue: nil)
    }
    static func isArtwork(_ path: String) -> Bool {
        path.hasPrefix("/api/v1/artwork/") || path.hasPrefix("/api/v1/artist-artwork/") || path.hasPrefix("/api/v1/audiobooks/cover/") || path == "/api/v1/branding/icon" || path == "/api/v1/branding"
    }
    public func send(_ request: URLRequest) async throws -> HTTPResult {
        try await send(request, multipath: .none)
    }
    public func send(_ request: URLRequest, multipath: RequestMultipathPolicy) async throws -> HTTPResult {
        let artwork = Self.isArtwork(request.url?.path ?? "")
        var request = request
        if artwork { request.timeoutInterval = 5; request.networkServiceType = .background }
        let selected = artwork ? images : multipath == .interactive && multipathEnabled() ? commands : session
        let (data, response) = try await selected.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        return Self.received(data, response: response)
    }
    static func received(_ data: Data, response: HTTPURLResponse) -> HTTPResult {
        HTTPResult(status: response.statusCode, data: data,
            retryAfterSeconds: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init),
            playbackPriorityDeferred: response.statusCode == 503 && response.value(forHTTPHeaderField: "X-Arrify-Deferred") == "playback-priority")
    }
    public func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {
        #if canImport(FoundationNetworking)
        throw APIError.unsupportedServer
        #else
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = ListeningEventPolicy.idleTimeout
        config.timeoutIntervalForResource = ListeningEventPolicy.resourceTimeout
        let events = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { events.invalidateAndCancel() }
        let (bytes, response) = try await events.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard response.statusCode == 200 else {
            throw APIError.rejected(status: response.statusCode, code: "events_unavailable", message: "Live updates unavailable.")
        }
        guard response.mimeType == "text/event-stream" else { throw APIError.invalidResponse }
        var parser = ListeningEventParser(); var line: [UInt8] = []
        for try await byte in bytes {
            try Task.checkCancellation()
            if byte == 10 {
                if parser.line(String(decoding: line, as: UTF8.self)) { await changed() }
                line.removeAll(keepingCapacity: true)
            } else if byte != 13 {
                guard line.count < 1024 else { throw APIError.invalidResponse }
                line.append(byte)
            }
        }
        #endif
    }
    deinit { session.invalidateAndCancel(); images.invalidateAndCancel(); commands.invalidateAndCancel() }
}
public protocol CredentialStore: Sendable {
    func load() async throws -> Credential?
    func save(_ credential: Credential) async throws
    func clear() async throws
}

public extension HTTPTransport {
    func send(_ request: URLRequest, multipath: RequestMultipathPolicy) async throws -> HTTPResult { try await send(request) }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {
        throw APIError.unsupportedServer
    }
}

/// The server emits account-scoped invalidation versions, never playback commands.
public struct ListeningEventParser: Sendable {
    private var event = ""
    private var data = ""
    private var previous: String?
    public init() {}
    public mutating func line(_ line: String) -> Bool {
        if line.isEmpty {
            defer { event = ""; data = "" }
            guard event == "session", !data.isEmpty, data.allSatisfy(\.isNumber), data != previous else { return false }
            previous = data; return true
        }
        if line.hasPrefix("event:") { event = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if line.hasPrefix("data:") { data = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
        return false
    }
}
