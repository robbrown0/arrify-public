// ActivityKit activity handles have incomplete Swift 6 isolation annotations.
// All handle ownership and mutations stay in this main-actor coordinator.
@preconcurrency import ActivityKit
import SwiftUI
import ArrifyCore

/// Only an explicit system-presentation failure permits legacy fallback. Network,
/// authorization, expired-proof and cancellation errors retain their own meaning.
enum RemotePlaybackPresentationError: Error { case unavailable }

@MainActor protocol RemotePlaybackNativeSession: AnyObject {
    var active: Bool { get }
    var presentationStatus: String { get }
    var needsPresentationRetry: Bool { get }
    func requestPresentationRetry()
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws
    func invalidate()
    func stop() async
    func stopForFallback() async -> Bool
    func discardRestoredSessions(accesses: [RemoteMediaAccess]) async
}

extension RemotePlaybackNativeSession {
    var presentationStatus: String { "Remote session connected. iOS manages Lock Screen availability." }
    var needsPresentationRetry: Bool { false }
    func requestPresentationRetry() {}
    // Unknown implementations cannot promise that the OS removed their card.
    func stopForFallback() async -> Bool { await stop(); return false }
    func discardRestoredSessions(accesses: [RemoteMediaAccess]) async {}
}

/// A remote control card; never activates audio on the controlling device.
@MainActor @Observable final class RemotePlaybackActivity {
    let api: APIClient
    private(set) var wifiAvailable = false
    func networkChanged(wifi: Bool) async {
        applyNetworkAvailability(wifi: wifi)
    }
    /// Revoke local presentation work immediately; teardown may still need the
    /// network/system and must not hold up local routing, policy or playback.
    func applyNetworkAvailability(wifi: Bool) {
        wifiAvailable = wifi
        if !wifi {
            waitingReason = "Connect to Wi-Fi to use remote Lock Screen controls."
            error = nil
            _ = beginStopping()
        } else { lastAttempt = .distantPast }
    }
    var active = false
    var automatic = UserDefaults.standard.object(forKey: "remoteLockScreenAutomatic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "remoteLockScreenAutomatic")
            if !automatic { _ = beginStopping() }
            dismissedOwner = nil
            error = nil
            lastAttempt = .distantPast
        }
    }
    var status: String {
        if !automatic { return "Off" }
        if restoring { return "Preparing Lock Screen controls…" }
        if starting { return "Connecting Lock Screen controls…" }
        if error != nil { return "Arrify’s remote connection needs attention. System controls may still be available." }
        if active {
            if legacyFallback != nil {
                return "Arrify’s custom controls are active. Retry connection to try Apple’s controls again."
            }
            return nativePresentationStatus ?? "Lock Screen controls are active."
        }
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
    private struct PresentationIdentity: Equatable {
        let owner: String
        let epoch: Int
        let kind: String
        let session: String
        init(_ discovery: APIClient.RemoteMediaDiscovery) {
            owner = discovery.owner; epoch = discovery.epoch
            kind = discovery.kind; session = discovery.sessionId
        }
    }
    private var legacyFallback: PresentationIdentity?
    private var prefersNative: Bool {
        if nativeFactory != nil { return true }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return RemoteControlPolicy.usesNative(major: os.majorVersion, minor: os.minorVersion, patch: os.patchVersion)
    }
    private var nativeControls: (any RemotePlaybackNativeSession)?
    private let nativeFactory: (@MainActor () -> any RemotePlaybackNativeSession)?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupGeneration = UUID()
    private var bookActivity: RemoteBookActivity?
    private var discovery: APIClient.RemoteMediaDiscovery?
    private var lastDiscovery=Date.distantPast
    private var discoveryTask: Task<APIClient.RemoteMediaDiscovery, Error>?
    private var lastLegacyVerification=Date.distantPast
    private var reconciling=false
    private var restoring=false
    private var restorationTask: Task<Void, Never>?
    var connecting: Bool { starting || reconciling || restoring }
    private var nativePresentationStatus: String?
    private var nativeNeedsPresentationRetry = false
    var needsPresentationRetry: Bool { legacyFallback != nil || nativeNeedsPresentationRetry }
    private func refreshNativePresentation(_ native: any RemotePlaybackNativeSession) {
        nativePresentationStatus = native.presentationStatus
        nativeNeedsPresentationRetry = native.needsPresentationRetry
    }
    func foregroundEntered() {
        nativeControls?.requestPresentationRetry()
        lastAttempt = .distantPast
    }
    func retry(state: PlaybackState?, track: Track?, destination: String, ownsOutput: Bool) async {
        guard !reconciling, !restoring, !Task.isCancelled else { return }
        nativeControls?.requestPresentationRetry()
        lastAttempt = .distantPast; lastDiscovery = .distantPast; error = nil
        await update(state:state,track:track,destination:destination,ownsOutput:ownsOutput, retryNative: true)
    }
    private var activity: Activity<PlaybackActivityAttributes>?
    private var tokenTask: Task<Void, Never>?
    private var generation = UUID()
    init(api: APIClient, nativeFactory: (@MainActor () -> any RemotePlaybackNativeSession)? = nil) {
        self.api = api; self.nativeFactory = nativeFactory
    }
    func start(state: PlaybackState?, track: Track?, destination: String) async {
        guard !restoring, wifiAvailable, automatic, UIApplication.shared.applicationState == .active, !starting, let state, let owner = state.ownerDeviceId, let track, track.id == state.currentTrackId else { return }
        guard dismissedOwner != "\(owner):\(state.ownerEpoch)" else { return }
        if prefersNative {
            guard let legacyFallback, legacyFallback.owner == owner,
                  legacyFallback.epoch == state.ownerEpoch,
                  legacyFallback.kind == "music" else { return }
        }
        starting = true
        var requestedGeneration = generation
        defer { if requestedGeneration == generation { starting = false } }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { error = "Enable Live Activities for Arrify in Settings."; return }
        do {
            let verificationStarted = Date()
            let (nonce, proof) = try await LocalPeerVerification.proof(api: api, owner: owner, epoch: state.ownerEpoch, purpose: "status")
            guard wifiAvailable, requestedGeneration == generation, !Task.isCancelled else { return }
            guard try await api.verifyLocalPresence(owner: owner, epoch: state.ownerEpoch, nonce: nonce, proof: proof) else {
                error = "Lock Screen controls need both devices on the same local network and server push notifications."; return
            }
            guard wifiAvailable, requestedGeneration == generation, !Task.isCancelled else { return }
            let stoppedGeneration = await stop(preservingFallback: true)
            guard stoppedGeneration == generation, !Task.isCancelled else { return }
            requestedGeneration = stoppedGeneration
            starting = true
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
    func update(state: PlaybackState?, track: Track?, destination: String, ownsOutput: Bool,
                retryNative: Bool = false) async {
        // Ownership revocation is not a refresh: it must fence an in-flight
        // connection even while that connection is awaiting the system/server.
        if ownsOutput { localPlaybackDidTakeOwnership(); return }
        guard wifiAvailable else {
            waitingReason = "Connect to Wi-Fi to use remote Lock Screen controls."; error = nil
            _ = beginStopping(); return
        }
        guard automatic else { _ = beginStopping(); return }
        guard let state, state.ownerDeviceId != nil else {
            error = nil; waitingReason = "Waiting for another device to start playback."
            _ = beginStopping(); return
        }
        guard !reconciling, !restoring else { return }
        reconciling=true; defer { reconciling=false }
        var requestedGeneration=generation
        await cleanupTask?.value
        guard requestedGeneration == generation, !Task.isCancelled,
              UIApplication.shared.applicationState == .active else { return }
        if discovery == nil || discovery?.owner != state.ownerDeviceId || discovery?.epoch != state.ownerEpoch || Date().timeIntervalSince(lastDiscovery)>5 {
            do {
                let task = Task { [api] in try await api.remoteMediaDiscovery() }
                discoveryTask = task
                defer { if generation == requestedGeneration { discoveryTask = nil } }
                let next = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: { task.cancel() }
                guard generation==requestedGeneration else { return }
                discovery=next; lastDiscovery=Date()
            } catch {
                guard generation==requestedGeneration else { return }
                guard !Task.isCancelled, !RequestCancellation.matches(error) else { return }
                self.error="Remote controls need the playing device and this device on the same network. Reopen Arrify to reconnect."
                if active, !RemoteMediaFailure.isTransient(error) { await stop() }
                return
            }
        }
        guard requestedGeneration == generation, !Task.isCancelled, wifiAvailable, automatic,
              UIApplication.shared.applicationState == .active else { return }
        guard let discovery, discovery.owner==state.ownerDeviceId, discovery.epoch==state.ownerEpoch else { return }
        waitingReason = UIApplication.shared.applicationState == .active
            ? "Preparing remote Lock Screen controls…"
            : "Open Arrify to start remote Lock Screen controls."

        // Availability and restoration use the same policy. A system failure
        // latches legacy presentation for this owner/content session, preventing
        // every foreground poll from replacing a working fallback card.
        let identity = PresentationIdentity(discovery)
        if let legacyFallback, legacyFallback != identity { self.legacyFallback = nil }
        // Consume the deliberate retry only after discovery and current-state
        // guards succeed. Cancellation or a failed read must not arm a later
        // ordinary poll to replace the fallback. Native setup still gets fresh
        // authorization/LAN proof; another system failure relatches fallback.
        if retryNative, legacyFallback == identity { legacyFallback = nil }
        let makeNative: (@MainActor () -> any RemotePlaybackNativeSession)?
        if legacyFallback == identity { makeNative = nil }
        else if let nativeFactory { makeNative = nativeFactory }
        else if prefersNative, #available(iOS 27.0, *) { makeNative = { NativeRemoteControls(api: self.api) } }
        else { makeNative = nil }
        if let makeNative {
            if activity != nil || bookActivity != nil {
                let stopped = await stop()
                guard stopped == generation, wifiAvailable, automatic, !Task.isCancelled else { return }
                requestedGeneration = stopped
            }
            if !active {
                guard Date().timeIntervalSince(lastAttempt) >= 15 else { return }
                lastAttempt = Date()
            }
            let native = nativeControls ?? makeNative()
            nativeControls = native
            do {
                try await native.update(state:state,discovery:discovery)
                guard requestedGeneration==generation, !Task.isCancelled else { return }
                active=native.active; refreshNativePresentation(native); error=nil
                return
            } catch {
                guard requestedGeneration==generation, !Task.isCancelled else { return }
                PlaybackDiagnostics.event("remote-controls-connect-failed reason=\(ReadRecovery.reason(error)) \(DiagnosticError.fields(error))")
                active=native.active; refreshNativePresentation(native)
                self.error="Arrify couldn’t verify its remote connection. Keep both devices on the same network and tap Retry connection."
                guard error is RemotePlaybackPresentationError else { return }
                let removed = await native.stopForFallback()
                guard requestedGeneration == generation else { return }
                active = native.active
                guard wifiAvailable, automatic, !Task.isCancelled,
                      UIApplication.shared.applicationState == .active, removed else { return }
                // Existing legacy creation paths obtain fresh LAN proof; the
                // failed native grant is never reused by the fallback.
                nativeControls = nil; active = false; legacyFallback = identity
                PlaybackDiagnostics.event("remote-controls-fallback-selected")
                lastAttempt = .distantPast; self.error = nil
            }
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
    /// Synchronous ownership fence; network/system teardown drains separately
    /// and must never delay local playback or allow an old callback to publish.
    func localPlaybackDidTakeOwnership() {
        error = nil
        waitingReason = "This device owns playback. Automatic controls follow playback owned by another device."
        lastAttempt = .distantPast
        _ = beginStopping()
    }
    private func beginStopping(preservingFallback: Bool = false) -> UUID {
        if !preservingFallback { legacyFallback = nil }
        let nextGeneration = UUID(); generation = nextGeneration; tokenTask?.cancel(); tokenTask = nil
        discoveryTask?.cancel(); discoveryTask = nil
        starting = false
        thumbnailTask?.cancel(); thumbnailTask = nil; thumbnailID = nil; thumbnail = nil
        discovery=nil; lastDiscovery = .distantPast; lastLegacyVerification = .distantPast
        let previous = activity; activity = nil; active = false
        nativePresentationStatus = nil; nativeNeedsPresentationRetry = false
        let previousBook = bookActivity; bookActivity = nil
        let previousNative = nativeControls; nativeControls = nil
        previousNative?.invalidate()
        if previous != nil || previousBook != nil || previousNative != nil {
            let olderCleanup = cleanupTask
            let cleanup = UUID(); cleanupGeneration = cleanup
            cleanupTask = Task { @MainActor [self] in
                defer { if cleanupGeneration == cleanup { cleanupTask = nil } }
                await olderCleanup?.value
                await previousNative?.stop()
                await previousBook?.stop()
                if let previous {
                    await previous.end(nil, dismissalPolicy: .immediate)
                    try? await api.stopLiveActivity(id: previous.id)
                }
            }
        }
        return nextGeneration
    }
    @discardableResult func stop(preservingFallback: Bool = false) async -> UUID {
        let token = beginStopping(preservingFallback: preservingFallback)
        await cleanupTask?.value
        return token
    }
    /// Local startup may overlap restoration, but explicit sign-out must drain
    /// old remote work before another account can log in. Revoke main-app work
    /// synchronously and let server credential revocation proceed concurrently.
    func beginSignOutCleanup() -> Task<Void, Never> {
        _ = beginStopping()
        let cleanup = cleanupTask, restoration = restorationTask
        return Task { @MainActor in
            await cleanup?.value
            await restoration?.value
        }
    }
    func beginRestoringForSession() {
        guard restorationTask == nil else { return }
        restoring = true
        let token = beginStopping()
        let cleanup = cleanupTask
        let oldActivities = Activity<PlaybackActivityAttributes>.activities
        let oldAccesses = RemoteMediaVault.snapshot()
        restorationTask = Task { @MainActor [self] in
            defer { restoring = false; restorationTask = nil }
            await cleanup?.value
            if token == generation { error = nil }
            await restoreCapturedSessions(token: token, activities: oldActivities, accesses: oldAccesses)
        }
    }
    func restoreForSession() async {
        beginRestoringForSession()
        await restorationTask?.value
    }
    private func restoreCapturedSessions(token: UUID, activities oldActivities: [Activity<PlaybackActivityAttributes>], accesses: [RemoteMediaAccess]) async {
        if prefersNative, #available(iOS 27.0, *) {
            for old in oldActivities {
                await old.end(nil,dismissalPolicy:.immediate)
                if token == generation { try? await api.stopLiveActivity(id:old.id) }
            }
            let native: any RemotePlaybackNativeSession = nativeFactory?() ?? NativeRemoteControls(api:api)
            await native.discardRestoredSessions(accesses: accesses)
            return
        }
        if #available(iOS 27.0, *) {
            await NativeRemoteControls(api:api).discardRestoredSessions(accesses: accesses)
        }
        let scope = try? await api.sessionScope()
        for old in oldActivities {
            if token == generation, wifiAvailable, automatic, old.activityState != .ended, old.activityState != .dismissed, old.attributes.sessionScope == scope, old.content.state.remoteSessionID == nil, activity == nil {
                activity = old; active = true; observePushToken(old)
            } else {
                await old.end(nil, dismissalPolicy: .immediate)
                if token == generation { try? await api.stopLiveActivity(id: old.id) }
            }
        }
    }
}
