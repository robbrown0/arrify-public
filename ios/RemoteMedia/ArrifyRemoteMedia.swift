import ExtensionFoundation
import Foundation
import NowPlaying
import Observation

@main
struct ArrifyRemoteMedia: RemoteMediaSessionExtension {
    var configuration: RemoteMediaSessionExtensionConfiguration<Self> {
        RemoteMediaSessionExtensionConfiguration(extension:self)
    }
    func session(_ attributes: RemoteMediaState) async throws -> ArrifyRemoteSession {
        let model=ArrifyRemoteSession(attributes)
        try await model.refresh()
        model.observeToken()
        return model
    }
}

@Observable @MainActor final class ArrifyRemoteSession: RemoteMediaSessionRepresentable {
    typealias Attributes = RemoteMediaState
    let id: String
    private var state: RemoteMediaState
    private var verified=false
    @ObservationIgnored private var tokenTask: Task<Void,Never>?
    @ObservationIgnored private var refreshTask: Task<Void,Never>?
    @ObservationIgnored private var expiryTask: Task<Void,Never>?
    @ObservationIgnored private var generation=UUID()
    init(_ state: RemoteMediaState) { self.id=state.id; self.state=state }
    var content: (any MediaContentRepresentable)? {
        guard verified else { return nil }
        let data=state.artwork.flatMap { Data(base64Encoded:$0) }
        let artwork: Artwork?=data.map { bytes in
            Artwork(id:state.trackID) { _ in try ArtworkRepresentation(data:bytes) }
        }
        return MusicContent(id:state.trackID,songTitle:state.title,artistName:state.artist,albumName:state.album,
                            type:.audio,duration:.finite(state.duration),artwork:artwork)
    }
    var playbackSnapshot: MediaPlaybackSnapshot? {
        guard verified else { return nil }
        return MediaPlaybackSnapshot(state:state.playing ? .playing():.paused,elapsedTime:state.position,
                                     timestamp:Date(timeIntervalSince1970:state.timestamp))
    }
    var devices: [MediaDevice] {
        [MediaDevice(id:state.owner,name:state.destination,type:.speaker,capabilities:[])]
    }
    var commands: [MediaCommand] { [
        .play { try await self.refresh(command:"resume") }.enabled(verified),
        .pause { try await self.refresh(command:"pause") }.enabled(verified),
        .previous { try await self.refresh(command:"previous") }.enabled(verified),
        .next { try await self.refresh(command:"next") }.enabled(verified)
    ] }
    func update(_ attributes: RemoteMediaState) {
        // A push is a wake-up hint, never proof that the devices are still on the same LAN.
        guard attributes.id==id else { return }
        refreshTask?.cancel()
        refreshTask=Task { [weak self] in try? await self?.refresh() }
    }
    func refresh(command: String? = nil, token: String? = nil) async throws {
        let epoch=UUID(); generation=epoch
        do {
            let registration=token ?? (command == nil ? pushToken?.map { String(format:"%02x",$0) }.joined() : nil)
            let next=try await RemoteMediaClient(id:id).read(command:command,token:registration)
            guard !Task.isCancelled, epoch==generation else { return }
            state=next; verified=true
            expiryTask?.cancel()
            expiryTask=Task { [weak self] in
                do { try await Task.sleep(for:.seconds(90)) } catch { return }
                self?.verified=false
            }
        } catch {
            if epoch==generation { verified=false }
            throw error
        }
    }
    func observeToken() {
        tokenTask=Task { [weak self] in
            guard let updates=self?.pushTokenUpdates else { return }
            for await token in updates {
                guard let self, !Task.isCancelled else { return }
                try? await self.refresh(token:token.map { String(format:"%02x",$0) }.joined())
            }
        }
    }
}
