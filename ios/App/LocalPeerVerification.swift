@preconcurrency import Network
import CryptoKit
import Foundation
import ArrifyCore

/// No account, track, speaker name, or credential is advertised on Bonjour.
/// A proof is useful only for the server-issued nonce and expires after 12 seconds.
@MainActor final class LocalPeerVerification {
    static let serviceType = "_arrify-local._tcp"
    static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = false
        p.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        return p
    }
    static func proof(api: APIClient, owner: String, epoch: Int, purpose: String) async throws -> (String, String) {
        let challenge = try await api.localChallenge(owner: owner, epoch: epoch, purpose: purpose)
        let response = try await exchange(service: challenge.service, nonce: challenge.nonce)
        return (challenge.nonce, response)
    }
    static func exchange(service: String, nonce: String) async throws -> String {
        try await LocalProofExchange().run(service: service, nonce: nonce)
    }
    private var listener: NWListener?
    private var ownerKey: String?
    private var secret = SymmetricKey(size: .bits256)
    private var service = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var lastPublish = Date.distantPast
    private var publishing = false
    private let diagnosticNow: () -> TimeInterval
    private let diagnosticRecord: (RemoteDiagnosticRing.Entry) -> Void
    private var lastPublishFailure: (detail: RemoteDiagnosticRing.ErrorDetail, failure: RemoteDiagnosticRing.Failure, at: TimeInterval)?
    private var responders: [UUID: NWConnection] = [:]
    private let monitor = NWPathMonitor()
    private var localPath = false
    private var pathIdentity: LocalVerificationPath?
    private(set) var listenerGeneration = UUID()
    init(monitoring: Bool = true,
         diagnosticNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         diagnosticRecord: @escaping (RemoteDiagnosticRing.Entry) -> Void = { RemoteControlDiagnostics.record($0) }) {
        self.diagnosticNow = diagnosticNow; self.diagnosticRecord = diagnosticRecord
        guard monitoring, ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] != "1" else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let next = LocalVerificationPath(
                    usable: path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)),
                    interfaces: path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map { "\($0.index):\($0.name)" }.sorted(),
                    gateways: path.gateways.map { String(describing: $0) }.sorted())
                // Addresses remain in memory only, never diagnostics. Equivalent
                // callbacks must not rotate the secret of an in-flight proof.
                self.applyPath(next)
            }
        }
        monitor.start(queue: .main)
    }
    func applyPath(_ next: LocalVerificationPath) {
        if pathIdentity != next { stop(); pathIdentity = next }
        localPath = next.usable
    }
    func listenerFailed(generation: UUID) {
        guard listenerGeneration == generation else { return }
        stop()
    }
    func update(api: APIClient, state: PlaybackState?, ownsOutput: Bool) async {
        guard ownsOutput, localPath, let state, let owner = state.ownerDeviceId else { stop(); return }
        let key = "\(owner):\(state.ownerEpoch)"
        if ownerKey != key {
            stop(); ownerKey = key
            secret = SymmetricKey(size: .bits256)
            service = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            do {
                let server = try NWListener(using: Self.parameters())
                server.service = .init(name: service, type: Self.serviceType)
                let generation = listenerGeneration
                server.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor [weak self] in
                        guard let self, self.listenerGeneration == generation else { connection.cancel(); return }
                        self.answer(connection)
                    }
                }
                server.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in
                        guard let self, self.listenerGeneration == generation else { return }
                        switch state {
                        case .ready: self.noteOwner(.listenerReady, stage: .ownerListener)
                        case .waiting(let error):
                            self.noteOwner(.listenerWaiting, stage: .ownerListener, error: error)
                        case .failed(let error):
                            self.noteOwner(.listenerFailed, stage: .ownerListener, error: error)
                            self.listenerFailed(generation: generation)
                        default: break
                        }
                    }
                }
                listener = server; server.start(queue: .main)
            } catch { noteOwner(.listenerFailed, stage: .ownerListener, error: error); stop(); return }
        }
        await publishCurrentPresence(api: api, owner: owner, epoch: state.ownerEpoch)
    }
    func publishCurrentPresence(api: APIClient, owner: String, epoch: Int) async {
        guard !publishing, Date().timeIntervalSince(lastPublish) >= 10 else { return }
        publishing = true
        let generation = listenerGeneration
        // A cancelled/obsolete POST may already be in flight. Keep publication
        // serialized across listener generations until it drains, or the older
        // secret could reach the server after the replacement secret.
        defer { publishing = false }
        let advertised = service
        do {
            let hex = secret.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            try await api.publishLocalPresence(owner: owner, epoch: epoch, service: advertised, secret: hex)
            if service == advertised, generation == listenerGeneration {
                if lastPublish == .distantPast {
                    noteOwner(.presencePublished, stage: .ownerPublication)
                }
                lastPublishFailure = nil
                lastPublish = Date()
            }
        } catch {
            guard generation == listenerGeneration, !Task.isCancelled, !RequestCancellation.matches(error) else { return }
            let detail = RemoteDiagnosticRing.ErrorDetail(error), failure = RemoteDiagnosticRing.Failure.classify(error)
            let now = diagnosticNow()
            if let previous = lastPublishFailure, previous.detail == detail, previous.failure == failure, now - previous.at < 10 { return }
            lastPublishFailure = (detail, failure, now)
            noteOwner(.requestFailed, stage: .ownerPublication, error: error)
        }
    }
    private func noteOwner(_ event: RemoteDiagnosticRing.Event, stage: RemoteDiagnosticRing.Stage, error: (any Error)? = nil) {
        diagnosticRecord(.init(event: event, timestamp: Date().timeIntervalSince1970, process: .application,
                               stage: stage, failure: error.map { .classify($0) }, detail: error.map { .init($0) }))
    }
    func stop() {
        listenerGeneration = UUID()
        listener?.cancel(); listener = nil; ownerKey = nil; lastPublish = .distantPast
        lastPublishFailure = nil
        for connection in responders.values { connection.cancel() }; responders.removeAll()
    }
    private func answer(_ connection: NWConnection) {
        guard listener != nil, responders.count < 8 else { connection.cancel(); return }
        let id = UUID(); responders[id] = connection
        let key = secret
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 64, maximumLength: 64) { [weak self] bytes, _, _, error in
            Task { @MainActor [weak self] in
                guard let self, self.responders[id] != nil, error == nil, let bytes, bytes.count == 64,
                    let nonce = String(data: bytes, encoding: .ascii), nonce.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                    connection.cancel(); self?.responders.removeValue(forKey: id); return
                }
                let digest = HMAC<SHA256>.authenticationCode(for: bytes, using: key).map { String(format: "%02x", $0) }.joined()
                connection.send(content: Data(digest.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                    Task { @MainActor [weak self] in self?.responders.removeValue(forKey: id) }
                })
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.responders.removeValue(forKey: id)?.cancel()
        }
    }
}

/// One bounded browse/connect operation; never keeps the controller awake.
struct LocalVerificationPath: Equatable {
    let usable: Bool
    let interfaces: [String]
    let gateways: [String]
}

@MainActor final class LocalProofExchange {
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var completion: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private let startBrowser: @MainActor (NWBrowser) -> Void
    var isWaitingForProof: Bool { completion != nil }
    init(startBrowser: @escaping @MainActor (NWBrowser) -> Void = { $0.start(queue: .main) }) {
        self.startBrowser = startBrowser
    }
    func run(service: String, nonce: String) async throws -> String {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            guard !Task.isCancelled else { finish(.failure(CancellationError())); return }
            let browser = NWBrowser(for: .bonjour(type: LocalPeerVerification.serviceType, domain: "local."), using: LocalPeerVerification.parameters())
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.connection == nil, self.completion != nil else { return }
                    for result in results {
                        guard case let .service(name, _, _, _) = result.endpoint, name == service else { continue }
                        let connection = NWConnection(to: result.endpoint, using: LocalPeerVerification.parameters())
                        self.connection = connection
                        connection.stateUpdateHandler = { [weak self] state in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                if case .failed = state { self.finish(.failure(URLError(.cannotConnectToHost))) }
                                if case .ready = state {
                                    connection.send(content: Data(nonce.utf8), completion: .contentProcessed { error in
                                        if error != nil { Task { @MainActor [weak self] in self?.finish(.failure(URLError(.networkConnectionLost))) } }
                                    })
                                    connection.receive(minimumIncompleteLength: 64, maximumLength: 64) { bytes, _, _, error in
                                        Task { @MainActor [weak self] in
                                            guard error == nil, let bytes, bytes.count == 64, let value = String(data: bytes, encoding: .ascii), value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                                                self?.finish(.failure(URLError(.badServerResponse))); return
                                            }
                                            self?.finish(.success(value))
                                        }
                                    }
                                }
                            }
                        }
                        connection.start(queue: .main); break
                    }
                }
            }
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state { Task { @MainActor [weak self] in self?.finish(.failure(URLError(.cannotFindHost))) } }
            }
            startBrowser(browser)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                self?.finish(.failure(URLError(.timedOut)))
            }
          }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }
    private func finish(_ result: Result<String, Error>) {
        guard let continuation = completion else { return }; completion = nil
        timeout?.cancel(); timeout = nil; browser?.cancel(); connection?.cancel()
        browser = nil; connection = nil
        continuation.resume(with: result)
    }
}
