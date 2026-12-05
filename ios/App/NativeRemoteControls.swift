import ArrifyCore
import NowPlaying
import UIKit
import AVFoundation

@available(iOS 27.0, *)
@MainActor final class NativeRemoteControls: RemotePlaybackNativeSession {
    private let api: APIClient
    private var session: RemoteMediaSession<RemoteMediaState>?
    private var id: String?
    private var owner: String?
    private var epoch: Int?
    private var contentKey=""
    private var generation=UUID()
    private var updating=false
    private let operations = RemoteSessionOperationGate()
    private var lastUpdate=Date.distantPast
    private var lastSignature=""
    var active: Bool { session != nil }
    init(api: APIClient) { self.api=api }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        let token = generation
        try await operations.run { [self] in
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            try await updateSerialized(state: state, discovery: discovery)
        }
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
        guard session == nil || signature != lastSignature || Date().timeIntervalSince(lastUpdate)>30 else { return }
        if let id, let session {
            do {
                let sessions = try await systemPresentation { try await RemoteMediaSession<RemoteMediaState>.sessions() }
                guard sessions.contains(where: { $0.id == session.id }) else {
                    await stopCurrent(); return
                }
                let next=try await RemoteMediaClient(id:id).read()
                guard generation==token, !Task.isCancelled else { return }
                try await systemPresentation { try await session.update(next) }
            } catch { await stopCurrent(); throw error }
        } else {
            let id=UUID().uuidString
            let (nonce,proof)=try await LocalPeerVerification.proof(api:api,owner:owner,epoch:state.ownerEpoch,purpose:"status")
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            let (grant,endpoint)=try await api.createRemoteMedia(id:id,owner:owner,epoch:state.ownerEpoch,nonce:nonce,proof:proof,kind:discovery.kind,sessionID:discovery.sessionId)
            let scope=try await api.sessionScope()
            let access=RemoteMediaAccess(id:id,endpoint:endpoint,grant:grant.grant,expires:grant.expires,scope:scope)
            try RemoteMediaVault.save(access)
            let client=RemoteMediaClient(id:id)
            do {
                guard generation==token, !Task.isCancelled else { throw CancellationError() }
                let attributes=try await client.read()
                guard generation==token, !Task.isCancelled,
                      UIApplication.shared.applicationState == .active else { throw CancellationError() }
                let created = try await systemPresentation { try await RemoteMediaSession<RemoteMediaState>.start(attributes: attributes) }
                guard generation==token, !Task.isCancelled else { try? await created.end(); throw CancellationError() }
                session=created; self.id=id; self.owner=owner; epoch=state.ownerEpoch; contentKey=key
                // Metadata-only remote session. Never activate AVAudioSession or move the audio route.
                // Don't compete with audio currently playing in a different app.
                if UIApplication.shared.applicationState == .active, !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    try? await created.requestToBecomeSystemPrimary()
                }
            } catch {
                if self.id==id { let old=session; session=nil; self.id=nil; try? await old?.end() }
                await client.end(); throw error
            }
        }
        guard token==generation, !Task.isCancelled else { return }
        lastSignature=signature; lastUpdate=Date()
    }
    /// Keep framework failures separate from grant, LAN verification and media
    /// reads. Invalid attributes are a data defect, not a compatibility fallback.
    private func systemPresentation<T: Sendable>(_ operation: @MainActor () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch {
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
                    for old in try await RemoteMediaSession<RemoteMediaState>.sessions() {
                        try await old.end()
                    }
                    removed = try await RemoteMediaSession<RemoteMediaState>.sessions().isEmpty
                }
            } catch { return false }
            return removed
        }
        return await cleanup.value
    }
    func invalidate() { generation = UUID() }
    func stop() async {
        invalidate()
        // Teardown must drain even when the caller was a cancelled connection task.
        let cleanup = Task { @MainActor [self] in
            try? await operations.run { [self] in await stopCurrent() }
        }
        await cleanup.value
    }
    private func stopCurrent() async {
        let old=session; let previous=id
        session=nil; id=nil; owner=nil; epoch=nil; contentKey=""; lastSignature=""; lastUpdate = .distantPast
        if let old { try? await old.end() }
        if let previous { await RemoteMediaClient(id:previous).end() }
    }
    func discardRestoredSessions() async {
        generation=UUID()
        try? await operations.run { [self] in await discardRestoredSessionsSerialized() }
    }
    private func discardRestoredSessionsSerialized() async {
        for old in (try? await RemoteMediaSession<RemoteMediaState>.sessions()) ?? [] {
            try? await old.end()
        }
        for id in RemoteMediaVault.identifiers() { await RemoteMediaClient(id:id).end() }
        RemoteMediaVault.removeAll()
    }
}
