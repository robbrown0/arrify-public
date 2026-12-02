@preconcurrency import ActivityKit
import ArrifyCore
import UIKit

/// Older-system audiobook control fallback. No new shared credentials or audio.
@MainActor final class RemoteBookActivity {
    private let api: APIClient
    private var activity: Activity<PlaybackActivityAttributes>?
    private var id: String?
    private var sessionID: String?
    private var tokenTask: Task<Void,Never>?
    private var generation=UUID()
    private var lastUpdate=Date.distantPast
    var active: Bool { activity != nil }
    init(api: APIClient) { self.api=api }
    static func content(_ state: RemoteMediaState) -> ActivityContent<PlaybackActivityAttributes.ContentState> {
        ActivityContent(state:.init(title:state.title,artist:state.artist,destination:state.destination,
            playing:state.playing,updatedAt:state.timestamp,artwork:state.artwork,kind:"audiobook",
            remoteSessionID:state.id,bookID:state.trackID),
            staleDate:Date(timeIntervalSince1970:min(state.verifiedUntil ?? state.timestamp+90,state.timestamp+90)))
    }
    func update(_ discovery: APIClient.RemoteMediaDiscovery) async throws {
        if sessionID != discovery.sessionId { await stop() }
        if let activity, activity.activityState != .active && activity.activityState != .stale { await stop() }
        guard Date().timeIntervalSince(lastUpdate)>=5 else { return }
        lastUpdate=Date()
        let generation=self.generation
        if let activity, let id {
            let token=activity.pushToken?.map { String(format:"%02x",$0) }.joined()
            let next=try await RemoteMediaClient(id:id).read(token:token)
            guard generation==self.generation else { return }
            await activity.update(Self.content(next)); return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, UIApplication.shared.applicationState == .active else { return }
        let id=UUID().uuidString
        let (nonce,proof)=try await LocalPeerVerification.proof(api:api,owner:discovery.owner,epoch:discovery.epoch,purpose:"status")
        let (grant,endpoint)=try await api.createRemoteMedia(id:id,owner:discovery.owner,epoch:discovery.epoch,nonce:nonce,proof:proof,
            kind:"audiobook",sessionID:discovery.sessionId,transport:"liveactivity")
        let scope=try await api.sessionScope()
        try RemoteMediaVault.save(.init(id:id,endpoint:endpoint,grant:grant.grant,expires:grant.expires,scope:scope))
        do {
            let token=activity.pushToken?.map { String(format:"%02x",$0) }.joined()
            let next=try await RemoteMediaClient(id:id).read(token:token)
            guard generation==self.generation, UIApplication.shared.applicationState == .active else { throw CancellationError() }
            let activity=try Activity.request(attributes:PlaybackActivityAttributes(owner:discovery.owner,ownerEpoch:discovery.epoch,sessionScope:scope),
                content:Self.content(next),pushType:.token)
            self.activity=activity; self.id=id; sessionID=discovery.sessionId
            tokenTask=Task { [weak self] in
                for await bytes in activity.pushTokenUpdates {
                    guard let self, self.generation==generation, !Task.isCancelled else { return }
                    do { let _=try await RemoteMediaClient(id:id).read(token:bytes.map { String(format:"%02x",$0) }.joined()) }
                    catch { await activity.update(ActivityContent(state:activity.content.state,staleDate:Date())) }
                }
            }
        } catch { await RemoteMediaClient(id:id).end(); throw error }
    }
    func stop() async {
        generation=UUID(); lastUpdate = .distantPast; tokenTask?.cancel(); tokenTask=nil
        let old=activity, id=self.id; activity=nil; self.id=nil; sessionID=nil
        if let old { await old.end(nil,dismissalPolicy:.immediate) }
        if let id { await RemoteMediaClient(id:id).end() }
    }
}
