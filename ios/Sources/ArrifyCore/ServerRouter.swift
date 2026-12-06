import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ServerConnection: Equatable, Sendable {
    public var degraded = false
    public var detail: String {
        if !connected { return "The server could not be reached. Cached playback may continue. Check your connection or server." }
        if degraded { return "Recent server requests were slow or temporarily failed. This measures server responsiveness, not Wi-Fi signal strength." }
        return "Connected via " + (home ? "your local network." : "your public server address.")
    }
    public var address: String?
    public var home: Bool
    public var connected: Bool
    public var homeNotice: String?
    public init(address: String? = nil, home: Bool = false, connected: Bool = false, homeNotice: String? = nil) {
        self.address = address; self.home = home; self.connected = connected; self.homeNotice = homeNotice
    }
}

/// Identity is enrolled from the public HTTPS origin. An alternate origin never
/// receives account credentials until it proves possession of that signing key.
actor ServerRouter {
    private let transport: any HTTPTransport
    private var primary: Endpoint?
    private var home: Endpoint?
    private var serverID = ""
    private var publicKey: String?
    private var status = ServerConnection()
    private var lastCheck = Date.distantPast
    private var homeRetry = Date.distantPast
    private var proofCooldown: [URL:Date] = [:]
    private var selection: Task<Endpoint, Error>?
    private var generation = UUID()
    init(transport: any HTTPTransport) { self.transport = transport }
    func configure(primary: Endpoint, home: Endpoint?, id: String, key: String?) {
        generation = UUID(); selection?.cancel(); selection = nil
        self.primary = primary; self.home = home; serverID = id; publicKey = key
        proofCooldown = [:]
        status = ServerConnection(address: primary.url.absoluteString); slowResponses = 0; lastCheck = .distantPast; homeRetry = .distantPast
    }
    func reset() {
        generation = UUID(); selection?.cancel(); selection = nil
        primary = nil; home = nil; status = ServerConnection(); lastCheck = .distantPast
        proofCooldown = [:]
    }
    /// Request-start order and configuration identity fence late results. A timeout
    /// from an older request must not overwrite a newer successful response.
    struct Observation: Sendable { let generation: UUID; let sequence: UInt64 }
    private var observationSequence: UInt64 = 0
    private var completedObservation: UInt64 = 0
    func beginObservation() -> Observation {
        observationSequence += 1
        return Observation(generation: generation, sequence: observationSequence)
    }
    private func accepts(_ observation: Observation?) -> Bool {
        guard let observation else { return true }
        guard observation.generation == generation, observation.sequence >= completedObservation else { return false }
        completedObservation = observation.sequence
        return true
    }
    private var events: (@Sendable (String) -> Void)?
    func setEvents(_ handler: @escaping @Sendable (String) -> Void) { events = handler }
    private func report(_ stage: String, observation: Observation? = nil) {
        events?("server-route-result stage=\(stage) request=\(observation?.sequence ?? 0) connected=\(status.connected) degraded=\(status.degraded) local=\(status.home)")
    }
    private var slowResponses = 0
    func observed(_ endpoint: Endpoint, seconds: TimeInterval, statusCode: Int, observation: Observation? = nil) {
        guard status.address == endpoint.url.absoluteString, accepts(observation) else { report("stale", observation: observation); return }
        defer { report("response", observation: observation) }
        if statusCode >= 500 { status.connected = true; status.degraded = true; return }
        slowResponses = seconds > 2 ? slowResponses + 1 : max(0, slowResponses - 1)
        status.connected = true
        status.degraded = slowResponses >= 2
    }
    /// A deliberate supporting-work deferral supplies a newer response ordering
    /// fence, while preserving the selected route's existing health evidence.
    func deferred(_ endpoint: Endpoint, observation: Observation) {
        guard status.address == endpoint.url.absoluteString, accepts(observation) else {
            report("stale", observation: observation); return
        }
        report("deferred", observation: observation)
    }
    func snapshot() -> ServerConnection { status }
    func invalidate() {
        guard !Task.isCancelled else { return }
        generation = UUID(); selection?.cancel(); selection = nil
        lastCheck = .distantPast; homeRetry = .distantPast
    }
    func failed(_ endpoint: Endpoint, observation: Observation? = nil) {
        guard accepts(observation) else { report("stale", observation: observation); return }
        defer { report("transport", observation: observation) }
        if endpoint.url == home?.url { homeRetry = Date().addingTimeInterval(30) }
        if status.address == endpoint.url.absoluteString { status.connected = false; status.degraded = true; lastCheck = .distantPast }
    }
    /// A media player making no progress is not evidence that an HTTP request
    /// failed. Reconsider the selected route with the existing fallback timing,
    /// retaining its last reachability evidence until a real probe completes.
    func reconsiderMediaRoute(_ endpoint: Endpoint, observation: Observation) {
        guard !Task.isCancelled, status.address == endpoint.url.absoluteString,
              endpoint.url == primary?.url || endpoint.url == home?.url,
              accepts(observation) else { return }
        if endpoint.url == home?.url { homeRetry = Date().addingTimeInterval(30) }
        lastCheck = .distantPast
        report("media-retry", observation: observation)
    }
    func selected() async throws -> Endpoint {
        if let selection { return try await selection.value }
        if status.connected, Date().timeIntervalSince(lastCheck) < 30, let address = status.address { return try Endpoint(address) }
        guard let primary else { throw APIError.signInRequired }
        let token = generation
        let observation = beginObservation()
        let home = home; let serverID = serverID; let publicKey = publicKey; let retry = homeRetry
        let task = Task<Endpoint, Error> {
            var notice: String?
            var homeTransportFailed = false
            if let home, Date() >= retry, Date() >= (proofCooldown[home.url] ?? .distantPast) {
                do {
                    guard publicKey != nil else { throw APIError.unsupportedServer }
                    try await Self.verify(home, id: serverID, key: publicKey, transport: transport)
                    guard token == generation, !Task.isCancelled else { throw CancellationError() }
                    if accepts(observation) {
                        let degraded = status.address == home.url.absoluteString && status.degraded
                        status = ServerConnection(address: home.url.absoluteString, home: true, connected: true)
                        status.degraded = degraded
                        lastCheck = Date(); report("probe", observation: observation)
                    }
                    return home
                } catch is CancellationError { throw CancellationError() }
                catch APIError.serverChanged { notice = "Local network address did not verify as this server. Using public." }
                catch APIError.unsupportedServer { notice = "Update your server to enable verified local network connections." }
                catch APIError.retryDeferred(let until) { proofCooldown[home.url] = until; notice = "Local server is busy. Using public." }
                catch {
                    homeTransportFailed = error is URLError && !RequestCancellation.matches(error)
                    notice = "Local network address unavailable. Using public."
                }
                // Avoid probing an unavailable LAN address again on every read.
                guard token == generation, !Task.isCancelled else { throw CancellationError() }
                homeRetry = Date().addingTimeInterval(30)
            } else if home != nil { notice = "Local network address unavailable. Using public." }
            if let until = proofCooldown[primary.url], Date() < until { throw APIError.retryDeferred(until:until) }
            do { try await Self.verify(primary, id:serverID, key:publicKey, transport:transport) }
            catch APIError.retryDeferred(let until) { proofCooldown[primary.url] = until; throw APIError.retryDeferred(until:until) }
            catch {
                // The local cooldown avoids redundant LAN probes while public
                // fallback works. When both transports failed, it must not hide
                // a recovered home route on the next coalesced selection. Do
                // not reset identity/rate-limit failures or newer observations.
                if homeTransportFailed, error is URLError, !RequestCancellation.matches(error),
                   token == generation, !Task.isCancelled,
                   observation.sequence >= completedObservation {
                    homeRetry = .distantPast
                }
                throw error
            }
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            if accepts(observation) {
                let degraded = status.address == primary.url.absoluteString && status.degraded
                status = ServerConnection(address: primary.url.absoluteString, home: false, connected: true, homeNotice: notice)
                status.degraded = degraded
                lastCheck = Date(); report("probe", observation: observation)
            }
            return primary
        }
        selection = task
        do {
            let endpoint = try await task.value
            if token == generation { selection = nil }
            return endpoint
        } catch {
            if token == generation {
                selection = nil
                if accepts(observation) { status.connected = false; report("probe", observation: observation) }
            }
            throw error
        }
    }
    static func verify(_ endpoint: Endpoint, id: String, key: String?, transport: any HTTPTransport) async throws {
        var request: URLRequest
        if let key {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            request = URLRequest(url: endpoint.url.appendingPathComponent("api/v1/native/server-proof"))
            request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": nonce])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.timeoutInterval = 2
            let result = try await transport.send(request)
            if result.status == 429 {
                throw APIError.retryDeferred(until:Date().addingTimeInterval(min(3600,max(1,result.retryAfterSeconds ?? 1))))
            }
            guard result.status == 200 else {
                throw APIError.rejected(status:result.status, code:"server_verification_unavailable", message:"Arrify is reconnecting to your server.")
            }
            guard result.data.count < 4096 else { throw APIError.invalidResponse }
            struct Proof: Decodable { let server_id: String; let nonce: String; let signature: String }
            let proof: Proof
            do { proof = try JSONDecoder().decode(Proof.self, from:result.data) }
            catch { throw APIError.invalidResponse }
            guard proof.server_id == id, proof.nonce == nonce,
                  let bytes = Data(base64Encoded: key), let signature = Data(base64Encoded: proof.signature) else { throw APIError.serverChanged }
            #if canImport(CryptoKit)
            let signer = try P256.Signing.PublicKey(derRepresentation: bytes)
            let signed = try P256.Signing.ECDSASignature(derRepresentation: signature)
            let message = Data("arrify-server-proof-v1\n\(id)\n\(nonce)".utf8)
            guard signer.isValidSignature(signed, for: message) else { throw APIError.serverChanged }
            #else
            throw APIError.unsupportedServer
            #endif
        } else {
            // Compatibility for an existing single-origin server. Never used for home.
            request = URLRequest(url: endpoint.url.appendingPathComponent("api/v1/native/capabilities")); request.timeoutInterval = 2
            let result = try await transport.send(request)
            struct Identity: Decodable { let server_id: String }
            guard result.status == 200, result.data.count < 16384,
                  try JSONDecoder().decode(Identity.self, from: result.data).server_id == id else { throw APIError.serverChanged }
        }
    }
}
