import ArrifyCore
import NowPlaying
import UIKit
import AVFoundation

@available(iOS 27.0, *)
@MainActor final class NativeRemoteControls {
    private let api: APIClient
    private var session: RemoteMediaSession<RemoteMediaState>?
    private var id: String?
    private var owner: String?
    private var epoch: Int?
    private var contentKey=""
    private var generation=UUID()
    private var updating=false
    private var lastUpdate=Date.distantPast
    private var lastSignature=""
    var active: Bool { session != nil }
    init(api: APIClient) { self.api=api }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        guard !updating, let owner=state.ownerDeviceId else { return }
        let key="\(discovery.kind):\(discovery.sessionId)"
        if self.owner != owner || epoch != state.ownerEpoch || contentKey != key { await stop() }
        guard UIApplication.shared.applicationState == .active else { return }
        let signature="\(key):\(state.currentTrackId ?? 0):\(state.playing):\(state.playId):\(state.seekIntent)"
        guard session == nil || signature != lastSignature || Date().timeIntervalSince(lastUpdate)>30 else { return }
        updating=true; defer { updating=false }
        let token=generation
        if let id, let session {
            do {
                guard try await RemoteMediaSession<RemoteMediaState>.sessions().contains(where: { $0.id == session.id }) else {
                    await stop(); return
                }
                let next=try await RemoteMediaClient(id:id).read()
                guard generation==token, !Task.isCancelled else { return }
                try await session.update(next)
            } catch { await stop(); throw error }
        } else {
            let id=UUID().uuidString
            let (nonce,proof)=try await LocalPeerVerification.proof(api:api,owner:owner,epoch:state.ownerEpoch,purpose:"status")
            let (grant,endpoint)=try await api.createRemoteMedia(id:id,owner:owner,epoch:state.ownerEpoch,nonce:nonce,proof:proof,kind:discovery.kind,sessionID:discovery.sessionId)
            let scope=try await api.sessionScope()
            let access=RemoteMediaAccess(id:id,endpoint:endpoint,grant:grant.grant,expires:grant.expires,scope:scope)
            try RemoteMediaVault.save(access)
            let client=RemoteMediaClient(id:id)
            do {
                guard generation==token, !Task.isCancelled else { throw CancellationError() }
                let attributes=try await client.read()
                let created=try await RemoteMediaSession<RemoteMediaState>.start(attributes:attributes)
                guard generation==token, !Task.isCancelled else { try? await created.end(); throw CancellationError() }
                session=created; self.id=id; self.owner=owner; epoch=state.ownerEpoch; contentKey=key
                // Metadata-only remote session. Never activate AVAudioSession or move the audio route.
                // Don't compete with audio currently playing in a different app.
                if !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    try? await created.requestToBecomeSystemPrimary()
                }
            } catch {
                if self.id==id { let old=session; session=nil; self.id=nil; try? await old?.end() }
                await client.end(); throw error
            }
        }
        lastSignature=signature; lastUpdate=Date()
    }
    func stop() async {
        generation=UUID(); let old=session; let previous=id
        session=nil; id=nil; owner=nil; epoch=nil; lastUpdate = .distantPast
        if let old { try? await old.end() }
        if let previous { await RemoteMediaClient(id:previous).end() }
    }
    func discardRestoredSessions() async {
        for old in (try? await RemoteMediaSession<RemoteMediaState>.sessions()) ?? [] {
            try? await old.end()
        }
        for id in RemoteMediaVault.identifiers() { await RemoteMediaClient(id:id).end() }
        RemoteMediaVault.removeAll()
    }
}
