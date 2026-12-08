import ArrifyCore
import NowPlaying
import UIKit
import AVFoundation

@available(iOS 27.0, *)
@MainActor final class NativeRemoteControls: RemotePlaybackNativeSession {
    private let api: APIClient
    private var session: RemoteMediaSession<RemoteMediaState>?
    private var client: RemoteMediaClient?
    private let presentation = RemotePrimaryPresentation()
    private var id: String?
    private var owner: String?
    private var epoch: Int?
    private var contentKey=""
    private var generation=UUID()
    private var updating=false
    private var updateTask: Task<Void, Error>?
    private var updateID = UUID()
    private let operations = RemoteSessionOperationGate()
    private var lastUpdate=Date.distantPast
    private var lastSignature=""
    var active: Bool { session != nil }
    var presentationStatus: String {
        if session?.isSystemPrimary == true { return "Remote controls are selected by iOS. Lock Screen visibility is managed by iOS." }
        return presentation.status
    }
    var needsPresentationRetry: Bool { active && session?.isSystemPrimary != true }
    func requestPresentationRetry() { presentation.retry() }
    init(api: APIClient) { self.api=api }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        let token = generation
        let operation = UUID(); updateID = operation
        let task = Task { @MainActor [self] in
            try await operations.run { [self] in
                guard token == generation, !Task.isCancelled else { throw CancellationError() }
                try await updateSerialized(state: state, discovery: discovery)
            }
        }
        updateTask = task
        defer { if updateID == operation { updateTask = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }
    private func updateSerialized(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        guard !updating, let owner=state.ownerDeviceId else { return }
        updating=true; defer { updating=false }
        let token=generation
        let key="\(discovery.kind):\(discovery.sessionId)"
        if self.owner != owner || epoch != state.ownerEpoch || contentKey != key { await stopCurrent() }
        guard token==generation, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
        // A receiver name can arrive after route negotiation without a track or
        // transport change. Do not defer that update until the periodic refresh.
        let signature="\(key):\(state.currentTrackId ?? 0):\(state.playing):\(state.playId):\(state.seekIntent):\(state.output ?? "")"
        if session != nil, signature == lastSignature, Date().timeIntervalSince(lastUpdate)<=30 {
            await requestPrimaryIfEligible(token: token)
            return
        }
        if let client, let session {
            do {
                let sessions = try await systemPresentation(.systemList) { try await RemoteMediaSession<RemoteMediaState>.sessions() }
                guard sessions.contains(where: { $0.id == session.id }) else {
                    await stopCurrent(); return
                }
                let next=try await observed(.initialRead) { try await client.read() }
                guard generation==token, !Task.isCancelled else { return }
                try await systemPresentation(.systemUpdate) { try await session.update(next) }
            } catch {
                guard token == generation, !Task.isCancelled else { throw CancellationError() }
                if RemoteMediaFailure.isTransient(error) { RemoteControlDiagnostics.record(.sessionRetained) }
                else { await stopCurrent() }
                throw error
            }
        } else {
            let id=UUID().uuidString
            let (nonce,proof)=try await observed(.discoveryProof) {
                try await LocalPeerVerification.proof(api:api,owner:owner,epoch:state.ownerEpoch,purpose:"status")
            }
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            let (grant,endpoint)=try await observed(.grantCreation) {
                try await api.createRemoteMedia(id:id,owner:owner,epoch:state.ownerEpoch,nonce:nonce,proof:proof,kind:discovery.kind,sessionID:discovery.sessionId)
            }
            let scope=try await observed(.grantStorage) { try await api.sessionScope() }
            let access=RemoteMediaAccess(id:id,endpoint:endpoint,grant:grant.grant,expires:grant.expires,scope:scope)
            do { try RemoteMediaVault.save(access) }
            catch { failed(error, stage: .grantStorage); throw error }
            let client=RemoteMediaClient(id:id)
            do {
                guard generation==token, !Task.isCancelled else { throw CancellationError() }
                let attributes=try await observed(.initialRead) { try await client.read() }
                guard generation==token, !Task.isCancelled,
                      UIApplication.shared.applicationState == .active else { throw CancellationError() }
                let created = try await systemPresentation(.systemStart) { try await RemoteMediaSession<RemoteMediaState>.start(attributes: attributes) }
                guard generation==token, !Task.isCancelled else {
                    try? await systemPresentation(.systemEnd) { try await created.end() }
                    throw CancellationError()
                }
                session=created; self.client=client; self.id=id; self.owner=owner; epoch=state.ownerEpoch; contentKey=key
                RemoteControlDiagnostics.record(.sessionRegistered, process: .application, stage: .systemStart)
            } catch {
                if self.id==id {
                    let old=session; session=nil; self.client=nil; self.id=nil
                    if let old { try? await systemPresentation(.systemEnd) { try await old.end() } }
                }
                await client.end(); throw error
            }
        }
        guard token==generation, !Task.isCancelled else { return }
        lastSignature=signature; lastUpdate=Date()
        await requestPrimaryIfEligible(token: token)
    }
    private func requestPrimaryIfEligible(token: UUID) async {
        guard let session, token == generation, !Task.isCancelled else { return }
        await presentation.requestIfEligible(
            foreground: UIApplication.shared.applicationState == .active,
            otherAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying,
            isPrimary: { session.isSystemPrimary },
            isCurrent: { [weak self] in self?.generation == token && !Task.isCancelled },
            request: {
                do { try await session.requestToBecomeSystemPrimary() }
                catch {
                    self.failed(error, stage: .systemPrimary,
                        failure: Self.diagnosticFailure(error))
                    throw error
                }
            })
    }
    private func observed<T: Sendable>(_ stage: RemoteDiagnosticRing.Stage,
                                      _ operation: @MainActor () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch { failed(error, stage: stage); throw error }
    }
    private func failed(_ error: any Error, stage: RemoteDiagnosticRing.Stage,
                        failure: RemoteDiagnosticRing.Failure? = nil) {
        let reason = failure ?? .classify(error)
        RemoteControlDiagnostics.failed(error, stage: stage, process: .application, failure: reason)
        // Independent of the shared Keychain: a grant-storage failure must not
        // erase the only app-side evidence about where setup stopped.
        PlaybackDiagnostics.event("remote-controls-setup-failed remote-stage=\(stage.rawValue) failure-kind=\(reason.rawValue)")
    }
    static func diagnosticFailure(_ error: any Error) -> RemoteDiagnosticRing.Failure {
        guard let error = error as? RemoteMediaSessionError else { return .classify(error) }
        switch error {
        case .internalFailure: return .systemInternal
        case .invalidAttributes: return .invalidData
        @unknown default: return .other
        }
    }
    /// Keep framework failures separate from grant, LAN verification and media
    /// reads. Invalid attributes are a data defect, not a compatibility fallback.
    private func systemPresentation<T: Sendable>(_ stage: RemoteDiagnosticRing.Stage,
                                                 _ operation: @MainActor () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch {
            failed(error, stage: stage,
                failure: Self.diagnosticFailure(error))
            if error as? RemoteMediaSessionError == .internalFailure {
                throw RemotePlaybackPresentationError.unavailable
            }
            throw error
        }
    }
    func stopForFallback() async -> Bool {
        invalidate()
        // A failed end() may leave a system card despite our handle being nil.
        // Drain all app-owned remote sessions before creating a Live Activity,
        // including a session whose start() failed after system registration.
        let cleanup = Task { @MainActor [self] in
            var removed = false
            do {
                try await operations.run { [self] in
                    await stopCurrent()
                    for old in try await systemPresentation(.systemList, { try await RemoteMediaSession<RemoteMediaState>.sessions() }) {
                        try await systemPresentation(.systemEnd) { try await old.end() }
                    }
                    removed = try await systemPresentation(.systemList) { try await RemoteMediaSession<RemoteMediaState>.sessions().isEmpty }
                }
            } catch { return false }
            return removed
        }
        let removed = await cleanup.value
        if removed { RemoteControlDiagnostics.record(.sessionEnded, process: .application, stage: .fallbackCleanup) }
        return removed
    }
    func invalidate() { generation = UUID(); updateTask?.cancel() }
    func stop() async {
        invalidate()
        // Teardown must drain even when the caller was a cancelled connection task.
        let cleanup = Task { @MainActor [self] in
            try? await operations.run { [self] in await stopCurrent() }
        }
        await cleanup.value
    }
    private func stopCurrent() async {
        let old=session; let previous=client
        session=nil; client=nil; id=nil; owner=nil; epoch=nil; contentKey=""; lastSignature=""; lastUpdate = .distantPast
        presentation.reset()
        if let old { try? await systemPresentation(.systemEnd) { try await old.end() } }
        if let previous { await previous.end() }
    }
    func discardRestoredSessions(accesses: [RemoteMediaAccess]) async {
        generation=UUID()
        try? await operations.run { [self] in await discardRestoredSessionsSerialized(accesses: accesses) }
    }
    private func discardRestoredSessionsSerialized(accesses: [RemoteMediaAccess]) async {
        for old in (try? await systemPresentation(.systemList, { try await RemoteMediaSession<RemoteMediaState>.sessions() })) ?? [] {
            try? await systemPresentation(.systemEnd) { try await old.end() }
        }
        for access in accesses { await RemoteMediaClient(id:access.id).end(matching: access) }
    }
}

/// One eligible automatic request per session/foreground entry; a deliberate
/// Retry can request again. A successful request is not evidence of presentation.
/// The closures are the production Apple boundary and a deterministic test seam.
@MainActor final class RemotePrimaryPresentation {
    enum State { case registered, deferred, requested, failed, primary }
    private(set) var state: State = .registered
    private var attempted = false
    private var requesting = false
    var status: String {
        switch state {
        case .registered: "Remote session connected. iOS manages Lock Screen availability."
        case .deferred: "Remote session connected. Presentation is waiting for Arrify to be active without other audio."
        case .requested: "Lock Screen presentation requested. iOS decides when controls appear."
        case .failed: "Remote session connected, but iOS couldn’t select its controls. Tap Retry connection."
        case .primary: "Remote controls are selected by iOS. Lock Screen visibility is managed by iOS."
        }
    }
    func retry() { attempted = false }
    func reset() { attempted = false; state = .registered }
    func requestIfEligible(foreground: Bool, otherAudio: Bool,
                           isPrimary: @MainActor () -> Bool,
                           isCurrent: @MainActor () -> Bool,
                           request: @MainActor () async throws -> Void) async {
        guard isCurrent(), !requesting else { return }
        if isPrimary() { state = .primary; return }
        guard !attempted else {
            if state == .primary { state = .requested }
            return
        }
        guard foreground, !otherAudio else {
            if state != .deferred { RemoteControlDiagnostics.record(.primaryDeferred) }
            state = .deferred; return
        }
        attempted = true; requesting = true
        defer { requesting = false }
        RemoteControlDiagnostics.record(.primaryRequested)
        do {
            try await request()
            guard isCurrent() else { return }
            state = isPrimary() ? .primary : .requested
            if state == .primary { RemoteControlDiagnostics.record(.primaryConfirmed) }
        } catch {
            guard isCurrent(), !Task.isCancelled else { return }
            state = .failed
            RemoteControlDiagnostics.record(.primaryRequestFailed)
        }
    }
}
