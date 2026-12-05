import Foundation
import NowPlaying
import ArrifyCore

struct RemoteMediaState: Codable, Sendable {
    let id: String
    let owner: String
    let epoch: Int
    let trackID: String
    let title: String
    let artist: String
    let album: String
    let destination: String
    let playing: Bool
    let position: Double
    let duration: Double
    let timestamp: Double
    let artwork: String?
    let verifiedUntil: Double?
    let playID: String?
    let kind: String?
    let sessionID: String?
    let rate: Double?
    let backInterval: Double?
    let forwardInterval: Double?
    var isAudiobook: Bool { kind == "audiobook" }
    var playbackRate: Float { Float(min(3, max(0.5, rate ?? 1))) }
    var identity: [String:String] {
        ["trackID":trackID, "playID":playID ?? "", "epoch":String(epoch),
         "sessionID":sessionID ?? "", "kind":kind ?? "music"]
    }
}

@available(iOS 27.0, *)
extension RemoteMediaState: RemoteMediaSessionAttributes {}

/// The extension has no playback engine and never activates an audio session.
@MainActor final class RemoteMediaClient {
    let id: String
    private let session: URLSession
    private let transport: (any HTTPTransport)?
    private let loadAccess: (String) throws -> RemoteMediaAccess
    private let removeAccess: (RemoteMediaAccess) -> Void
    init(id: String, transport: (any HTTPTransport)? = nil,
         loadAccess: @escaping (String) throws -> RemoteMediaAccess = { try RemoteMediaVault.load($0) },
         removeAccess: @escaping (RemoteMediaAccess) -> Void = { RemoteMediaVault.remove($0) }) {
        self.id=id
        self.transport = transport; self.loadAccess = loadAccess; self.removeAccess = removeAccess
        let configuration=URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies=false
        configuration.urlCredentialStorage=nil
        configuration.urlCache=nil
        session=URLSession(configuration:configuration,delegate:NoRemoteRedirects(),delegateQueue:nil)
    }
    deinit { session.invalidateAndCancel() }
    private func request<T: Decodable>(_ body: [String:String], expected: RemoteMediaAccess? = nil) async throws -> T {
        let access=try loadAccess(id)
        guard expected == nil || access == expected else { throw CancellationError() }
        guard let base=URL(string:access.endpoint), ["https","http"].contains(base.scheme),
              let url=URL(string:"/api/v1/native/remote-media/extension",relativeTo:base)?.absoluteURL,
              url.host==base.host, url.scheme==base.scheme, url.port==base.port else { throw URLError(.badURL) }
        var request=URLRequest(url:url); request.httpMethod="POST"; request.timeoutInterval=8
        request.setValue(access.grant,forHTTPHeaderField:"X-Arrify-Control-Grant")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.httpBody=try JSONSerialization.data(withJSONObject:body)
        let result: HTTPResult
        do {
            if let transport { result = try await transport.send(request) }
            else {
                let (data, response) = try await session.data(for:request)
                guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                result = HTTPResult(status: response.statusCode, data: data)
            }
        }
        catch { RemoteControlDiagnostics.record(.requestFailed); throw error }
        guard result.status==200 else {
            let status = result.status
            RemoteControlDiagnostics.record(status == 401 || status == 403 ? .authorizationFailed : .requestRejected)
            throw RemoteMediaHTTPError(status: status)
        }
        // Read from the vault again: sign-out/replacement while a request was in flight invalidates its result.
        guard try loadAccess(id)==access else { throw CancellationError() }
        return try JSONDecoder().decode(T.self,from:result.data)
    }
    private func localProof(service: String, nonce: String) async throws -> String {
        do { return try await LocalPeerVerification.exchange(service: service, nonce: nonce) }
        catch { RemoteControlDiagnostics.record(.verificationFailed); throw error }
    }
    func read(command: String? = nil, token: String? = nil, expected: RemoteMediaState? = nil, value: Double? = nil) async throws -> RemoteMediaState {
        let started = ProcessInfo.processInfo.systemUptime
        var confirmed = false
        if command != nil { RemoteControlDiagnostics.record(.commandStarted) }
        defer {
            if command != nil { RemoteControlDiagnostics.record(confirmed ? .commandConfirmed : .commandFailed,
                latencySeconds: ProcessInfo.processInfo.systemUptime - started) }
        }
        struct Challenge: Decodable { let nonce: String; let service: String }
        let challenge: Challenge=try await request(["action":"challenge","purpose":command ?? "status"])
        let proof=try await localProof(service:challenge.service,nonce:challenge.nonce)
        var body=["action":command == nil ? "read":"control","nonce":challenge.nonce,"proof":proof]
        if let command {
            body["command"]=command
            if let expected, command == "seek" || expected.isAudiobook {
                body.merge(expected.identity) { _,new in new }
                if let value {
                    guard value.isFinite else { throw URLError(.badURL) }
                    body["position"]=String(value)
                }
            }
        }
        if let token { body["action"]="register"; body["token"]=token }
        if let expected, expected.isAudiobook, command != nil {
            struct Accepted: Decodable { let status: String; let commandID: String }
            struct Receipt: Decodable { let status: String; let state: RemoteMediaState }
            // Send once. A timeout means unknown outcome, never automatic resend.
            let accepted: Accepted=try await request(body)
            let deadline=ProcessInfo.processInfo.systemUptime+8
            for _ in 0..<8 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                try await Task.sleep(for:.milliseconds(500))
                let challenge: Challenge=try await request(["action":"challenge","purpose":"receipt"])
                let proof=try await localProof(service:challenge.service,nonce:challenge.nonce)
                let receipt: Receipt=try await request(["action":"receipt","commandID":accepted.commandID,"nonce":challenge.nonce,"proof":proof])
                if receipt.status == "succeeded" {
                    let state = receipt.state
                    guard state.id == id, state.owner == expected.owner, state.epoch == expected.epoch,
                          state.kind == expected.kind, state.sessionID == expected.sessionID,
                          state.trackID == expected.trackID, state.position.isFinite,
                          state.duration.isFinite, state.timestamp.isFinite,
                          state.position >= 0, state.duration >= 0 else { throw URLError(.badServerResponse) }
                    confirmed = true; return state
                }
                if receipt.status != "pending" { throw URLError(.cannotParseResponse) }
            }
            throw URLError(.timedOut)
        }
        let state: RemoteMediaState=try await request(body)
        guard state.id==id, state.position.isFinite, state.duration.isFinite, state.timestamp.isFinite, state.position >= 0, state.duration >= 0 else { throw URLError(.badServerResponse) }
        confirmed = true
        return state
    }
    func end(matching expected: RemoteMediaAccess? = nil) async {
        guard let access = expected ?? (try? loadAccess(id)) else { return }
        struct Result: Decodable { let ok: Bool }
        let _: Result?=try? await request(["action":"end"], expected: access)
        removeAccess(access)
        RemoteControlDiagnostics.record(.sessionEnded)
    }
}
private final class NoRemoteRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Only explicit transport/server failures preserve an existing session. Unknown
/// errors (including malformed data, authorization and proof rejection) fail closed.
struct RemoteMediaHTTPError: Error { let status: Int }
enum RemoteMediaFailure {
    static func isTransient(_ error: Error) -> Bool {
        if let error = error as? RemoteMediaHTTPError {
            return error.status == 429 || (500...599).contains(error.status)
        }
        if case APIError.rejected(let status, _, _) = error {
            return status == 429 || (500...599).contains(status)
        }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }
}

/// The last server-confirmed lease is never extended by a transport failure.
/// Both clocks are checked so suspension or wall-clock changes cannot grant
/// extra command authorization. Commands also obtain fresh server/LAN proof.
struct RemoteVerificationLease {
    private var wallDeadline = Date.distantPast.timeIntervalSince1970
    private var monotonicDeadline = 0.0
    func valid(wall: Double, uptime: Double) -> Bool {
        wall < wallDeadline && uptime < monotonicDeadline
    }
    mutating func confirm(timestamp: Double, verifiedUntil: Double?, started: Double,
                          wall: Double, uptime: Double) -> Double {
        let expiry = verifiedUntil ?? timestamp + 90
        guard [timestamp, expiry, started, wall, uptime].allSatisfy({ $0.isFinite }), uptime >= started else {
            revoke(); return 0
        }
        let remaining = max(0, min(90, expiry - timestamp) - (uptime - started))
        wallDeadline = wall + remaining; monotonicDeadline = uptime + remaining
        return remaining
    }
    mutating func failed(_ error: Error) {
        if !RemoteMediaFailure.isTransient(error) { revoke() }
    }
    mutating func revoke() { wallDeadline = Date.distantPast.timeIntervalSince1970; monotonicDeadline = 0 }
}
