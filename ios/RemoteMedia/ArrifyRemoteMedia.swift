import ExtensionFoundation
import Foundation
import NowPlaying
import Observation
import ArrifyCore

@main
struct ArrifyRemoteMedia: RemoteMediaSessionExtension {
    var configuration: RemoteMediaSessionExtensionConfiguration<Self> {
        RemoteMediaSessionExtensionConfiguration(extension:self)
    }
    func session(_ attributes: RemoteMediaState) async throws -> ArrifyRemoteSession {
        RemoteControlDiagnostics.record(.verificationStarted, process: .remoteExtension, stage: .extensionStartup)
        let model=ArrifyRemoteSession(attributes)
        do { try await model.refresh() }
        catch {
            RemoteControlDiagnostics.failed(error, stage: .extensionStartup, process: .remoteExtension)
            throw RemoteControlBoundaryError.sanitized(error)
        }
        model.observeToken()
        return model
    }
}

@Observable @MainActor final class ArrifyRemoteSession: RemoteMediaSessionRepresentable {
    typealias Attributes = RemoteMediaState
    let id: String
    private var state: RemoteMediaState
    @ObservationIgnored private let client: RemoteMediaClient
    private var lease = RemoteVerificationLease()
    private var verified: Bool { lease.valid(wall: Date().timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime) }
    @ObservationIgnored private var tokenTask: Task<Void,Never>?
    @ObservationIgnored private var refreshTask: Task<Void,Never>?
    @ObservationIgnored private var expiryTask: Task<Void,Never>?
    @ObservationIgnored private var refreshing=false
    @ObservationIgnored private var refreshPending=false
    @ObservationIgnored private var latestHint=0.0
    init(_ state: RemoteMediaState) { self.id=state.id; self.state=state; self.client=RemoteMediaClient(id:state.id, process: .remoteExtension) }
    deinit { tokenTask?.cancel(); refreshTask?.cancel(); expiryTask?.cancel() }
    var content: (any MediaContentRepresentable)? {
        guard verified else { return nil }
        let data=state.artwork.flatMap { Data(base64Encoded:$0) }
        let artwork: Artwork?=data.map { bytes in
            Artwork(id:state.trackID) { _ in
                do { return try ArtworkRepresentation(data:bytes) }
                catch { throw RemoteControlBoundaryError.sanitized(error) }
            }
        }
        let duration: MediaDuration? = state.duration > 0 ? .finite(state.duration) : nil
        if state.isAudiobook {
            return BookContent(id:state.trackID,title:state.title,authorName:state.artist,duration:duration,artwork:artwork)
        }
        return MusicContent(id:state.trackID,songTitle:state.title,artistName:state.artist,albumName:state.album,
                            type:.audio,duration:duration,artwork:artwork)
    }
    var playbackSnapshot: MediaPlaybackSnapshot? {
        guard verified else { return nil }
        return MediaPlaybackSnapshot(state:state.playing ? .playing(rate:state.playbackRate):.paused,
                                     defaultPlaybackRate:state.playbackRate, elapsedTime:state.position,
                                     timestamp:Date(timeIntervalSince1970:state.timestamp))
    }
    var devices: [MediaDevice] {
        guard verified else { return [] }
        return [MediaDevice(id:state.owner,name:state.destination,type:.speaker,capabilities:[])]
    }
    var commands: [MediaCommand] {
        let expected=state // Capture displayed identity, not a later item at delivery time.
        var result: [MediaCommand] = [
            .play { try await self.performCommand(command:"resume", expected:expected) }.enabled(verified),
            .pause { try await self.performCommand(command:"pause", expected:expected) }.enabled(verified)
        ]
        if state.isAudiobook {
            result += [
                .skipBackward(preferredIntervals:[state.backInterval ?? 30]) { _ in try await self.performCommand(command:"back",expected:expected) }.enabled(verified),
                .skipForward(preferredIntervals:[state.forwardInterval ?? 30]) { _ in try await self.performCommand(command:"forward",expected:expected) }.enabled(verified),
                .changePlaybackRate(supported:[0.5,0.75,1,1.25,1.5,1.75,2,2.5,3]) { rate in
                    try await self.performCommand(command:"rate",expected:expected,value:Double(rate))
                }.enabled(verified)
            ]
        } else {
            result += [
                .previous { try await self.performCommand(command:"previous") }.enabled(verified),
                .next { try await self.performCommand(command:"next") }.enabled(verified)
            ]
        }
        result.append(.seekToPosition { position in
            guard let position=RemoteControlPolicy.seek(position,duration:expected.duration) else { throw RemoteControlBoundaryError.sanitized(URLError(.badURL)) }
            try await self.performCommand(command:"seek",expected:expected,value:position)
        }.enabled(verified && state.duration > 0))
        return result
    }
    private func performCommand(command: String, expected: RemoteMediaState? = nil, value: Double? = nil) async throws {
        do { try await refresh(command: command, expected: expected, value: value) }
        catch { throw RemoteControlBoundaryError.sanitized(error) }
    }
    func update(_ attributes: RemoteMediaState) {
        // Coalesce hints. Never cancel a sent command because a push arrived.
        guard attributes.id==id, attributes.owner==state.owner, attributes.epoch==state.epoch,
              attributes.timestamp.isFinite, attributes.timestamp > latestHint else { return }
        latestHint=attributes.timestamp
        scheduleRefresh()
    }
    private func scheduleRefresh() {
        refreshPending=true
        guard !refreshing, refreshTask == nil else { return }
        refreshTask=Task { [weak self] in
            guard let self else { return }
            self.refreshPending=false
            try? await self.refresh()
            self.refreshTask=nil
            if self.refreshPending { self.scheduleRefresh() }
        }
    }
    func refresh(command: String? = nil, expected: RemoteMediaState? = nil, value: Double? = nil) async throws {
        guard !refreshing else {
            if command == nil { refreshPending=true; return }
            throw URLError(.resourceUnavailable)
        }
        if command != nil {
            guard verified else { throw URLError(.userAuthenticationRequired) }
        }
        refreshing=true
        defer { refreshing=false; if refreshPending { scheduleRefresh() } }
        let started=ProcessInfo.processInfo.systemUptime
        do {
            let registration=command == nil ? pushToken?.map { String(format:"%02x",$0) }.joined() : nil
            let next=try await client.read(command:command,token:registration,expected:expected,value:value)
            guard !Task.isCancelled else { throw CancellationError() }
            guard next.owner==state.owner, next.epoch==state.epoch else {
                RemoteControlDiagnostics.record(.requestRejected, process: .remoteExtension,
                    stage: .stateValidation, failure: .invalidData)
                throw CancellationError()
            }
            // Network latency never extends the server's verification window. Getters
            // also check the deadline after suspension, before the expiry task resumes.
            let remaining = lease.confirm(timestamp: next.timestamp, verifiedUntil: next.verifiedUntil,
                started: started, wall: Date().timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime)
            state=next
            expiryTask?.cancel()
            expiryTask=Task { [weak self] in
                do { try await Task.sleep(for:.seconds(remaining)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.lease.revoke()
                RemoteControlDiagnostics.record(.sessionExpired)
            }
        } catch {
            // Keep the existing lease on a transient read failure, never renew it.
            // Commands still require fresh proof; mutations are never replayed.
            lease.failed(error)
            throw error
        }
    }
    func observeToken() {
        guard tokenTask == nil else { return }
        // A token may already exist before the asynchronous sequence is observed.
        if pushToken != nil { scheduleRefresh() }
        tokenTask=Task { [weak self] in
            guard let updates=self?.pushTokenUpdates else { return }
            for await _ in updates {
                guard let self, !Task.isCancelled else { return }
                RemoteControlDiagnostics.record(.tokenChanged)
                self.scheduleRefresh()
            }
        }
    }
}
