// ActivityKit activity handles have incomplete Swift 6 isolation annotations.
// All handle ownership and mutations stay in this main-actor coordinator.
@preconcurrency import ActivityKit
import SwiftUI
import ArrifyCore

/// A remote control card; never activates audio on the controlling device.
@MainActor @Observable final class RemotePlaybackActivity {
    let api: APIClient
    private(set) var wifiAvailable = false
    func networkChanged(wifi: Bool) async {
        wifiAvailable = wifi
        if !wifi {
            waitingReason = "Connect to Wi-Fi to use remote Lock Screen controls."
            error = nil
            await stop()
        } else { lastAttempt = .distantPast }
    }
    var active = false
    var automatic = UserDefaults.standard.object(forKey: "remoteLockScreenAutomatic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "remoteLockScreenAutomatic")
            if !automatic { Task { await stop() } }
            dismissedOwner = nil
            error = nil
            lastAttempt = .distantPast
        }
    }
    var status: String {
        if !automatic { return "Off" }
        if starting { return "Connecting Lock Screen controls…" }
        if error != nil { return "Arrify’s remote connection needs attention. System controls may still be available." }
        if active { return "Lock Screen controls are active." }
        if dismissedOwner != nil { return "Dismissed for this playback session. Switch this option off and on to show controls again." }
        return waitingReason
    }
    private var waitingReason = "Waiting for playback from another device while Arrify is open."
    private var dismissedOwner: String?
    private var lastAttempt = Date.distantPast
    private var starting = false
    private var thumbnailID: Int?
    private var thumbnail: String?
    private var thumbnailTask: Task<Void, Never>?
    var error: String?
    private var nativeControls: AnyObject?
    private var bookActivity: RemoteBookActivity?
    private var discovery: APIClient.RemoteMediaDiscovery?
    private var lastDiscovery=Date.distantPast
    private var lastLegacyVerification=Date.distantPast
    private var reconciling=false
    private var restoring=false
    var connecting: Bool { starting || reconciling }
    func retry(state: PlaybackState?, track: Track?, destination: String, ownsOutput: Bool) async {
        guard !reconciling, !restoring else { return }
        lastAttempt = .distantPast; lastDiscovery = .distantPast; error = nil
        await update(state:state,track:track,destination:destination,ownsOutput:ownsOutput)
    }
    private var activity: Activity<PlaybackActivityAttributes>?
    private var tokenTask: Task<Void, Never>?
    private var generation = UUID()
    init(api: APIClient) { self.api = api }
    func start(state: PlaybackState?, track: Track?, destination: String) async {
        guard wifiAvailable, automatic, UIApplication.shared.applicationState == .active, !starting, let state, let owner = state.ownerDeviceId, let track, track.id == state.currentTrackId else { return }
        guard dismissedOwner != "\(owner):\(state.ownerEpoch)" else { return }
        if #available(iOS 27.2.1, *) { return }
        starting = true
        defer { starting = false }
        var requestedGeneration = generation
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { error = "Enable Live Activities for Arrify in Settings."; return }
        do {
            let verificationStarted = Date()
            let (nonce, proof) = try await LocalPeerVerification.proof(api: api, owner: owner, epoch: state.ownerEpoch, purpose: "status")
            guard wifiAvailable, requestedGeneration == generation, !Task.isCancelled else { return }
            guard try await api.verifyLocalPresence(owner: owner, epoch: state.ownerEpoch, nonce: nonce, proof: proof) else {
                error = "Lock Screen controls need both devices on the same local network and server push notifications."; return
            }
            guard wifiAvailable, requestedGeneration == generation, !Task.isCancelled else { return }
            let stoppedGeneration = await stop()
            guard stoppedGeneration == generation, !Task.isCancelled else { return }
            requestedGeneration = stoppedGeneration
            lastLegacyVerification = verificationStarted
            let content = content(state: state, track: track, destination: destination)
            let scope = try await api.sessionScope()
            guard wifiAvailable, automatic, UIApplication.shared.applicationState == .active, stoppedGeneration == generation else { return }
            let new = try Activity.request(attributes: PlaybackActivityAttributes(owner: owner, ownerEpoch: state.ownerEpoch, sessionScope: scope), content: content, pushType: .token)
            activity = new; active = true; error = nil
            observePushToken(new)
            requestThumbnail(track.id)
        } catch {
            guard wifiAvailable, requestedGeneration == generation, !Task.isCancelled else { return }
            let detail = error as NSError
            if let apiError = error as? APIError {
                self.error = apiError.localizedDescription
            } else {
                self.error = "Lock Screen unavailable (\(detail.domain), \(detail.code)). Open Arrify in the foreground to retry."
            }
        }
    }
    private func observePushToken(_ observedActivity: Activity<PlaybackActivityAttributes>) {
        tokenTask?.cancel()
        let token = generation
        tokenTask = Task { [weak self, api] in
            for await bytes in observedActivity.pushTokenUpdates {
                guard let self, self.wifiAvailable, self.generation == token, !Task.isCancelled else { return }
                do {
                    let verificationStarted = Date()
                    let (nonce,proof)=try await LocalPeerVerification.proof(api:api,owner:observedActivity.attributes.owner,epoch:observedActivity.attributes.ownerEpoch,purpose:"status")
                    guard try await api.verifyLocalPresence(owner:observedActivity.attributes.owner,epoch:observedActivity.attributes.ownerEpoch,nonce:nonce,proof:proof), self.generation==token else { throw CancellationError() }
                    self.lastLegacyVerification=verificationStarted
                    try await api.registerLiveActivity(id: observedActivity.id, token: bytes.map { String(format: "%02x", $0) }.joined(), owner: observedActivity.attributes.owner)
                } catch {
                    guard self.generation == token else { return }
                    self.error = "Lock Screen updates couldn’t connect. Open Arrify to retry."
                    await self.stop(); return
                }
            }
        }
    }
    func update(state: PlaybackState?, track: Track?, destination: String, ownsOutput: Bool) async {
        guard !reconciling, !restoring else { return }
        reconciling=true; defer { reconciling=false }
        guard wifiAvailable else { waitingReason = "Connect to Wi-Fi to use remote Lock Screen controls."; error = nil; if active { await stop() }; return }
        guard automatic else { if active { await stop() }; return }
        guard !ownsOutput else {
            error=nil
            waitingReason = "This device owns playback. Automatic controls follow playback owned by another device."
            if active { await stop() }; return
        }
        guard let state, state.ownerDeviceId != nil else {
            error=nil
            waitingReason = "Waiting for another device to start playback."
            if active { await stop() }; return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        let requestedGeneration=generation
        if discovery == nil || discovery?.owner != state.ownerDeviceId || discovery?.epoch != state.ownerEpoch || Date().timeIntervalSince(lastDiscovery)>5 {
            do {
                let next=try await api.remoteMediaDiscovery()
                guard generation==requestedGeneration else { return }
                discovery=next; lastDiscovery=Date()
            } catch {
                guard generation==requestedGeneration else { return }
                self.error="Remote controls need the playing device and this device on the same network. Reopen Arrify to reconnect."
                if active { await stop() }
                return
            }
        }
        guard let discovery, discovery.owner==state.ownerDeviceId, discovery.epoch==state.ownerEpoch else { return }
        waitingReason = UIApplication.shared.applicationState == .active
            ? "Preparing remote Lock Screen controls…"
            : "Open Arrify to start remote Lock Screen controls."

        if #available(iOS 27.2.1, *) {
            if !active {
                guard Date().timeIntervalSince(lastAttempt) >= 15 else { return }
                lastAttempt = Date()
            }
            let native: NativeRemoteControls
            if let existing = nativeControls as? NativeRemoteControls { native=existing }
            else { native=NativeRemoteControls(api:api); nativeControls=native }
            do {
                try await native.update(state:state,discovery:discovery)
                guard requestedGeneration==generation, !Task.isCancelled else { return }
                active=native.active; error=nil
            } catch {
                guard requestedGeneration==generation, !Task.isCancelled else { return }
                PlaybackDiagnostics.event("remote-controls-connect-failed reason=\(ReadRecovery.reason(error))")
                active=native.active
                self.error="Arrify couldn’t verify its remote connection. Keep both devices on the same network and tap Retry connection."
            }
            return
        }
        if discovery.kind == "audiobook" {
            if activity != nil {
                let stopped = await stop()
                guard stopped == generation, wifiAvailable, automatic, !Task.isCancelled else { return }
            }
            let book=bookActivity ?? RemoteBookActivity(api:api); bookActivity=book
            let token = generation
            do {
                try await book.update(discovery)
                guard token == generation, !Task.isCancelled else { return }
                active=book.active; error=nil
            } catch {
                guard token == generation, !Task.isCancelled else { return }
                await book.stop()
                guard token == generation else { return }
                active=false; self.error="Audiobook controls couldn’t reconnect. Open Arrify on both devices."
            }
            return
        }
        if bookActivity?.active == true {
            let stopped = await stop()
            guard stopped == generation, wifiAvailable, automatic, !Task.isCancelled else { return }
        }
        guard let track, track.id == state.currentTrackId else {
            waitingReason="Waiting for the current song’s details."; return
        }
        guard let activity else {
            if UIApplication.shared.applicationState == .active, Date().timeIntervalSince(lastAttempt) >= 15 {
                lastAttempt = Date()
                await start(state: state, track: track, destination: destination)
            }
            return
        }
        guard state.ownerDeviceId == activity.attributes.owner, state.ownerEpoch == activity.attributes.ownerEpoch else { await stop(); return }
        if activity.activityState == .dismissed { dismissedOwner = "\(activity.attributes.owner):\(activity.attributes.ownerEpoch)"; await stop(); return }
        if activity.activityState == .ended { await stop(); return }
        guard track.id == state.currentTrackId else { return }
        if Date().timeIntervalSince(lastLegacyVerification)>=30 {
            let token=generation
            do {
                let verificationStarted = Date()
                let (nonce,proof)=try await LocalPeerVerification.proof(api:api,owner:activity.attributes.owner,epoch:activity.attributes.ownerEpoch,purpose:"status")
                guard try await api.verifyLocalPresence(owner:activity.attributes.owner,epoch:activity.attributes.ownerEpoch,nonce:nonce,proof:proof), token==generation else { throw CancellationError() }
                lastLegacyVerification=verificationStarted
            } catch {
                guard token == generation, !Task.isCancelled else { return }
                await activity.update(ActivityContent(state:activity.content.state,staleDate:Date()))
                guard token == generation else { return }
                self.error="Remote controls need a fresh local connection. Open Arrify on both devices."; return
            }
        }
        requestThumbnail(track.id)
        let next = content(state: state, track: track, destination: destination)
        let old = activity.content.state
        if old.trackID != next.state.trackID || old.artwork != next.state.artwork || old.title != next.state.title || old.artist != next.state.artist || old.destination != next.state.destination || old.playing != next.state.playing || Date().timeIntervalSince1970 - old.updatedAt >= 60 {
            await activity.update(next)
        }
    }
    private func requestThumbnail(_ id: Int) {
        guard thumbnailID != id else { return }
        thumbnailID = id; thumbnail = nil; thumbnailTask?.cancel()
        let token = generation
        thumbnailTask = Task { [weak self, api] in
            let value = await ActivityThumbnail.load(api: api, trackID: id)
            guard let self, !Task.isCancelled, self.generation == token, self.thumbnailID == id else { return }
            self.thumbnail = value
            guard let value, let activity = self.activity, activity.content.state.trackID == id else { return }
            var state = activity.content.state; state.artwork = value
            await activity.update(ActivityContent(state: state, staleDate: activity.content.staleDate))
        }
    }
    private func content(state: PlaybackState, track: Track, destination: String) -> ActivityContent<PlaybackActivityAttributes.ContentState> {
        ActivityContent(state: .init(title: String(track.title.prefix(100)), artist: String(track.artist.prefix(100)), destination: String(destination.prefix(80)), playing: state.playing, updatedAt: Date().timeIntervalSince1970, artwork: (thumbnailID == track.id ? thumbnail : nil) ?? (activity?.content.state.trackID == track.id ? activity?.content.state.artwork : nil), trackID: track.id), staleDate: lastLegacyVerification.addingTimeInterval(90))
    }
    @discardableResult func stop() async -> UUID {
        let nextGeneration = UUID(); generation = nextGeneration; tokenTask?.cancel(); tokenTask = nil
        thumbnailTask?.cancel(); thumbnailTask = nil; thumbnailID = nil; thumbnail = nil
        discovery=nil; lastDiscovery = .distantPast; lastLegacyVerification = .distantPast
        let previous = activity; activity = nil; active = false
        let previousBook = bookActivity
        if #available(iOS 27.0, *), let native=nativeControls as? NativeRemoteControls { await native.stop() }
        await previousBook?.stop()
        if let previous {
            await previous.end(nil, dismissalPolicy: .immediate)
            try? await api.stopLiveActivity(id: previous.id)
        }
        return nextGeneration
    }
    func restoreForSession() async {
        guard !restoring else { return }
        restoring=true; defer { restoring=false }
        let token = await stop()
        guard token == generation else { return }
        error=nil
        if #available(iOS 27.2.1, *) {
            for old in Activity<PlaybackActivityAttributes>.activities {
                await old.end(nil,dismissalPolicy:.immediate)
                try? await api.stopLiveActivity(id:old.id)
                guard token == generation else { return }
            }
            let native=NativeRemoteControls(api:api); nativeControls=native
            await native.discardRestoredSessions()
            return
        }
        if #available(iOS 27.0, *) {
            await NativeRemoteControls(api:api).discardRestoredSessions()
        }
        let scope = try? await api.sessionScope()
        guard token == generation else { return }
        for old in Activity<PlaybackActivityAttributes>.activities {
            guard token == generation else { return }
            if wifiAvailable, automatic, old.activityState != .ended, old.activityState != .dismissed, old.attributes.sessionScope == scope, old.content.state.remoteSessionID == nil, activity == nil {
                activity = old; active = true; observePushToken(old)
            } else {
                await old.end(nil, dismissalPolicy: .immediate)
                try? await api.stopLiveActivity(id: old.id)
            }
        }
    }
}
