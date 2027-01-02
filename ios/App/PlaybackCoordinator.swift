import SwiftUI
import ArrifyCore
import Network
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer

/// Injectable UIKit assertions keep lifecycle ordering testable without device suspension.
@MainActor protocol PlaybackBackgroundTasks {
    func begin(_ name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ identifier: UIBackgroundTaskIdentifier)
}
@MainActor struct SystemPlaybackBackgroundTasks: PlaybackBackgroundTasks {
    func begin(_ name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
    }
    func end(_ identifier: UIBackgroundTaskIdentifier) { UIApplication.shared.endBackgroundTask(identifier) }
}

/// Advisory fields, not a network identity. Every NWPath callback receives a
/// new generation, including VPN/gateway changes with identical interface flags.
struct PlaybackNetworkSnapshot: Sendable {
    let satisfied: Bool
    let wifi: Bool
    let path: ResiliencePath
}

/// One app-lifetime owner of AVPlayer, system controls and server ownership.
@MainActor @Observable final class PlaybackCoordinator {
    private let backgroundTasks: any PlaybackBackgroundTasks
    let api: APIClient
    let remoteActivity: RemotePlaybackActivity
    private let localPeer = LocalPeerVerification()
    private let updateLocalPresence: (@MainActor (APIClient, PlaybackState, Bool) async -> Void)?
    private let audioSession: any PlaybackAudioSession
    private let monitorNetwork: Bool
    private let invalidateNetwork: @Sendable () async -> Void
    private(set) var player = AVQueuePlayer()
    let cache: AudioCache
    @ObservationIgnored weak var musicDownloads: MusicDownloads?
    private(set) var downloadedQueue: DownloadedMusicQueue?
    private var downloadedLoadGeneration = UUID()
    private var downloadedLoadTask: Task<Void, Never>?
    private var downloadedSyncTask: Task<Void, Never>?
    private var downloadedBase: PlaybackState?
    private var downloadedStartSnapshot: PlaybackState?
    private var downloadedRecoveryUsed = false
    private var downloadedStableSince: TimeInterval?
    private var downloadedVersion = 0
    private var downloadedBoundVersion = -1
    private var downloadedSyncAfter = 0.0
    private var downloadedPending: (request: DownloadedPlaybackRequest, version: Int)?
    private(set) var downloadedSyncConflict = false
    private var downloadedInstalled: [String: DownloadedSong] = [:]
    var controlsLocalOutput: Bool { downloadedQueue != nil || ownsOutput }
    var currentTrackID: Int? { downloadedQueue != nil ? downloadedQueue?.current?.id : state?.currentTrackId }
    var currentPlayingIntent: Bool { downloadedQueue?.playing ?? (state?.playing == true) }
    var shuffleEnabled: Bool { downloadedQueue?.shuffle ?? (state?.shuffle == true) }
    var repeatMode: String { downloadedQueue?.repeatMode ?? state?.repeatMode ?? "off" }
    var queueControlsAvailable: Bool { downloadedQueue != nil || state?.queueControlsAvailable == true }
    let resilience: NetworkResilience
    var onNetworkPolicy: ((PredictiveCachePlan) -> Void)?
    private var authorizedQueue: AuthorizedQueueWindow?
    private var restoredCacheEligibility = false
    private var lastCacheCheckpoint = -Double.infinity
    private var cacheAuthority: UUID?

    func restoreMusicCache(scope: String, isCurrent: @MainActor () -> Bool = { true }) async {
        guard isCurrent() else { return }
        let session = sessionGeneration
        let authority = await api.cachedPlaybackAuthority()
        guard isCurrent(), session == sessionGeneration, let authority else { return }
        cacheAuthority = authority
        // The default plan is512MB. Install the saved preference before any
        // protect/trim callback can mistakenly shrink a restored1GB cache.
        cache.configure(PredictiveCachePlan(byteLimit: resilience.options.cacheSize.bytes, allowDownloads: false),
                        cellular: resilience.options.cellularPrefetch)
        guard let saved = await cache.restorePersistence(scope: scope, isCurrent: isCurrent),
              isCurrent(), session == sessionGeneration, !Task.isCancelled, state == nil,
              saved.state.ownerDeviceId == deviceId, MusicCachePersistence.valid(saved),
              let id = saved.state.currentTrackId, let media = cache.completedMedia(id) else { return }
        state = saved.state.withLocalPlayback(playing: false)
        position = saved.position; duration = saved.duration
        track = media.track; mediaWindow[id] = media
        cachedTransitions = saved.transitions; cachedExpected = saved.expected
        cachedBefore = saved.before
        // A killed process may have sent a command after its last disk write.
        // Treat every retained ID as possibly submitted: never compact/rebind
        // its body on relaunch; the server's exact receipt handles retries.
        cachedSubmitted = Set(saved.transitions.compactMap { $0.cachedTransitionId ?? $0.transitionId })
        cachedReconcileRequired = saved.reconcileRequired
        // Restoring a checkpoint never activates audio or changes the server.
        // Only a subsequent explicit Play can consume the complete local file.
        restoredCacheEligibility = true
        permission.userPause()
    }
    private func persistMusicCheckpoint(force: Bool = false) {
        if let queue = downloadedQueue {
            let now = ProcessInfo.processInfo.systemUptime
            guard !permission.authorizationRevoked, force || now - lastCacheCheckpoint >= 5 else { return }
            lastCacheCheckpoint = now
            musicDownloads?.rememberPlayback(queue, position: max(0, position), version: downloadedVersion)
            return
        }
        guard !permission.reconciling, !cachedReconcileRequired else { invalidateMusicCheckpoint(); return }
        guard ownsOutput, !permission.authorizationRevoked, !externalOutput,
              !commandMutationInFlight, cachedMutationDependency == nil,
              let current = state, let id = current.currentTrackId,
              cache.completedMedia(id) != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastCacheCheckpoint >= 5 else { return }
        guard let snapshot = current.localResumeCheckpoint(position: max(0, position)) else { return }
        let value = MusicCacheSnapshot.Playback(state: snapshot, position: max(0, position),
            duration: max(0, duration), transitions: cachedTransitions, expected: cachedExpected,
            before: cachedBefore, submitted: cachedSubmitted, reconcileRequired: cachedReconcileRequired)
        guard MusicCachePersistence.valid(value) else { return }
        lastCacheCheckpoint = now
        cache.rememberPlayback(value)
    }
    func checkpointMusicForBackground() { persistMusicCheckpoint(force: true) }
    private let itemFactory: (URL) -> AVPlayerItem
    let sound: NativeSoundController
    // Observe the presented control without retaining it between presentations.
    @ObservationIgnored weak var expandedVolumeView: MPVolumeView?
    private var aheadTask: Task<Void, Never>?
    private var aheadGeneration = UUID()
    private var aheadCompletedRevision: Int?
    private var queuedTracks: [ObjectIdentifier: Int] = [:]
    private var queuedEpoch = -1
    private var transitionTask: UIBackgroundTaskIdentifier = .invalid
    // A bounded journal of already audible cached transitions. A response lost
    // after commit retries the same transition ID, never a new Next command.
    private var cachedTransitions: [PlaybackCommand] = []
    // Each entry keeps its own ordered acceptance snapshot. A later local Play
    // can replace the visible queue while an earlier Next acknowledgement drains.
    private var cachedExpected: [String: PlaybackState] = [:]
    private var cachedBefore: [String: PlaybackState] = [:]
    private var cachedSubmitted: Set<String> = []
    private struct CachedSourceWindow {
        let source: LibrarySource
        let identity: PlaybackIdentity
        let revision: Int
        let ids: [Int]
    }
    private var sourceWindows: [CachedSourceWindow] = []
    private struct CachedMutationDependency {
        let operation: UUID
        let before: PlaybackState
    }
    private var cachedMutationDependency: CachedMutationDependency?
    private var inFlightMutation: (operation: UUID, before: PlaybackState)?
    private var lastMutationResult: (operation: UUID, state: PlaybackState)?
    private var cachedSyncTask: Task<Void, Never>?
    private var cachedSyncGeneration = UUID()
    private var cachedReconcileRequired = false {
        didSet { if cachedReconcileRequired { invalidateMusicCheckpoint() } }
    }
    private struct CachedResumeCandidate {
        let projected: PlaybackState
        let controlRevision: Int
        let selection: UUID
        let transitionId: String?
    }
    private var cachedResumeCandidate: CachedResumeCandidate?
    private var cachedMetadata: [Int: Track] = [:]
    private var offlinePausePending = false
    private struct CachedControl {
        let token = UUID()
        let state: PlaybackState
        let playing: Bool
        func matches(_ update: PlaybackState) -> Bool {
            update.ownerDeviceId == state.ownerDeviceId && update.ownerEpoch == state.ownerEpoch &&
            update.currentTrackId == state.currentTrackId && update.playId == state.playId &&
            update.intent == state.intent && update.queueRevision == state.queueRevision &&
            update.seekIntent == state.seekIntent
        }
    }
    private var cachedControl: CachedControl?
    private var cachedControlTask: Task<Void, Never>?
    private var cachedControlRetryAfter = 0.0
    private var authorizationRevision = 0
    private var cachedSyncAfter = 0.0
    private var cachedSyncFailures = 0
    private var commandSequence = 0
    private var explicitPlaybackIntent = UUID()
    private var startAdmission = UUID()
    struct RouteLossPause {
        let session: UUID
        let controlRevision: Int
        let userIntent: UUID
        let state: PlaybackState
        func matches(_ current: PlaybackState?) -> Bool {
            guard let current else { return false }
            return current.ownerDeviceId == state.ownerDeviceId && current.ownerEpoch == state.ownerEpoch &&
                current.intent == state.intent && current.queueRevision == state.queueRevision &&
                current.currentTrackId == state.currentTrackId && current.playId == state.playId
        }
    }
    private var pendingUserPlaybackRequests = 0
    private struct PlaybackPriority {
        let token: UUID
        var target: String?
    }
    private var playbackPriority: PlaybackPriority?
    private func beginPlaybackPriority(retainingActiveDownload: Bool) -> UUID {
        let token = UUID(), previous = playbackPriority?.token
        api.beginPlaybackPriority(token)
        onPlaybackPriority?(token, true)
        playbackPriority = PlaybackPriority(token: token, target: nil)
        if let previous { api.endPlaybackPriority(previous); onPlaybackPriority?(previous, false) }
        aheadTask?.cancel(); aheadTask = nil; aheadGeneration = UUID(); aheadCompletedRevision = nil
        artworkPrefetchTask?.cancel(); artworkPrefetchTask = nil
        cache.prioritizePlaybackCommand(token, retainingActiveDownload: retainingActiveDownload)
        return token
    }
    private func endPlaybackPriority(_ token: UUID? = nil) {
        guard let priority = playbackPriority, token == nil || priority.token == token else { return }
        playbackPriority = nil
        api.endPlaybackPriority(priority.token)
        onPlaybackPriority?(priority.token, false)
        cache.finishPlaybackCommand(priority.token)
    }
    private func handPlaybackPriorityToMedia(_ token: UUID?) {
        guard let token, playbackPriority?.token == token else { return }
        if ownsOutput, state?.playing == true, !playbackFailed, !permission.authorizationRevoked, let desiredKey {
            playbackPriority?.target = desiredKey
        } else { endPlaybackPriority(token) }
    }
    private func endUncommittedPlaybackPriority(_ token: UUID?) {
        guard let token, playbackPriority?.token == token, playbackPriority?.target == nil else { return }
        endPlaybackPriority(token)
        startReadAhead()
    }
    private func withPlaybackPriority<T: Sendable>(_ token: UUID?, operation: @MainActor () async throws -> T) async rethrows -> T {
        try await withTaskCancellationHandler {
            try await operation()
        } onCancel: { [weak self] in
            guard let token else { return }
            // Some framework/test operations drain after cancellation. Their
            // late completion must not retain bandwidth priority meanwhile.
            Task { @MainActor [weak self] in self?.endUncommittedPlaybackPriority(token) }
        }
    }
    // Scoped explicit starts, including first activation before permission is
    // enabled. Route loss cancels these intents without pausing a remote owner.
    private var pendingLocalStarts: Set<UUID> = []
    private var routeCancelledStartIntent: UUID?
    private var cachedConfirmedRevision: Int?
    @ObservationIgnored lazy var systemSession = PlayerSystemSession(player:player)
    private var nowPlayingGate = NowPlayingUpdateGate()
    private var artworkRevision = 0
    private var receiverMetadataKey: String?
    var contextName: String { downloadedQueue?.item.name ?? state?.context?.name ?? "Queue" }
    let deviceId: String
    var state: PlaybackState? { didSet { requestCacheStatusRefresh(); validateSoundTransition() } }
    var track: Track?
    let artworkStore: ArtworkStore
    var artwork: UIImage?
    private var receiverArtwork: Data?
    private var systemArtwork: MPMediaItemArtwork?
    private var artworkPrefetchTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    var outputName = "iPhone"
    var displayOutputName: String { hasOtherOutput ? (state?.output.flatMap { $0.isEmpty ? nil : $0 } ?? "Other device") : outputName }
    var routeDescription: String {
        hasOtherOutput ? displayOutputName : "\(UIDevice.current.model) → \(displayOutputName)"
    }
    let routeDiagnostics = AudioRouteDiagnostics()
    private var outputRefreshTask: Task<Void, Never>?
    func refreshOutput(trigger: String = "reconcile", reason: UInt? = nil, previousOutputs: [RoutePortDetails]? = nil) {
        outputName = audioSession.outputName
        if routeDiagnostics.capturing {
            routeDiagnostics.record(trigger: trigger, player: player, volumeView: expandedVolumeView,
                localName: outputName, displayedName: displayOutputName, remoteOwner: hasOtherOutput,
                reason: reason, previousOutputs: previousOutputs)
        }
    }
    /// Read again after route negotiation; never reactivate or reroute audio to obtain a name.
    func outputSelectionChanged(trigger: String = "picker-dismissed", reason: UInt? = nil, previousOutputs: [RoutePortDetails]? = nil) {
        outputRefreshTask?.cancel()
        refreshOutput(trigger: trigger, reason: reason, previousOutputs: previousOutputs)
        outputRefreshTask = Task { @MainActor [weak self] in
            for delay in [600, 1400, 3000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self else { return }
                self.refreshOutput(trigger: trigger + "-settled")
            }
        }
    }
    var timeline: PlaybackTimeline {
        PlaybackTimeline(position: position, duration: duration,
                         completed: controlsLocalOutput && completedKey != nil && completedKey == loadedKey)
    }
    var progress: Double { timeline.progress }
    var position = 0.0
    var duration = 0.0
    var busy = false
    var message: String?
    private static let changedQueueMessage = "The queue changed. Tap Play to continue."
    private static let accountAccessMessage = "Playback access was denied. Check your account."
    private func clearPreparationMessage() {
        // Reconciliation can prepare the server's new current item while
        // waiting for explicit consent. Keep the reason for that pause visible.
        if permission.needsUserResume, message == Self.changedQueueMessage { return }
        message = nil
    }
    var serverConnection = ServerConnection()
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var networkMonitorGeneration = UUID()
    @ObservationIgnored private var networkPathGeneration = UUID()
    @ObservationIgnored private var networkPathTask: Task<Void, Never>?
    @ObservationIgnored private var pendingNetworkPath: (snapshot: PlaybackNetworkSnapshot, token: UUID, invalidate: Bool)?
    @ObservationIgnored private var networkPolicyPending = false
    @ObservationIgnored private var networkReconcileTask: Task<Void, Never>?
    @ObservationIgnored private var networkReconcileGeneration = UUID()
    var connectionInterrupted = false
    private var connectionFailures = 0
    var profile = "original"
    private(set) var cacheStatusItems: [BufferEntry] = []
    private(set) var sleepTimer = MusicSleepTimer()
    var canSetSleepTimer: Bool {
        controlsLocalOutput && !externalOutput && permission.enabled && !permission.authorizationRevoked && currentTrackID != nil
    }
    func setSleepTimer(_ choice: MusicSleepTimer.Choice, now: Date = Date()) {
        adoptSoundTransitionIfNeeded(); cancelSoundTransition()
        guard choice == .off || canSetSleepTimer else { return }
        if let queue = downloadedQueue { sleepTimer.setLocal(choice, session: queue.id, occurrence: queue.occurrence, now: now) }
        else { sleepTimer.set(choice, state: state, localDevice: deviceId, now: now) }
    }
    /// Pause synchronously, before the optional server acknowledgement. The
    /// existing automatic-pause fence rejects late work after a newer intent,
    /// ownership change, audiobook handoff, or sign-out.
    @discardableResult func checkSleepTimer(now: Date = Date(), songEnded: Bool = false) -> Bool {
        guard sleepTimer.isActive else { return false }
        guard canSetSleepTimer else { sleepTimer.cancel(); return false }
        if let queue = downloadedQueue {
            sleepTimer.validateLocal(session: queue.id, occurrence: queue.occurrence)
            guard sleepTimer.hasExpired(now: now, songEnded: songEnded) else { return false }
            sleepTimer.cancel(); pauseDownloadedMusic()
            if songEnded { completedKey = loadedKey }
            return true
        }
        sleepTimer.validate(state: state, localDevice: deviceId)
        guard sleepTimer.hasExpired(now: now, songEnded: songEnded), let state else { return false }
        sleepTimer.cancel()
        startAdmission = UUID()
        if !pendingLocalStarts.isEmpty { routeCancelledStartIntent = explicitPlaybackIntent }
        pendingLocalStarts.removeAll()
        cancelRecovery(); cancelPreparation(); prepareTask = nil
        pauseMusicOutput(); player.currentItem?.cancelPendingSeeks(); permission.userPause()
        busy = false; preparationSeeking = false
        finishNavigation(); endPlaybackPriority(); controlRevision += 1
        if songEnded { completedKey = loadedKey }
        publishNowPlaying(); persistMusicCheckpoint(force: true)
        let context = RouteLossPause(session: sessionGeneration, controlRevision: controlRevision,
                                     userIntent: explicitPlaybackIntent, state: state)
        Task { [weak self] in await self?.send("pause", automatic: true, routeLoss: context) }
        return true
    }
    @ObservationIgnored private var cacheStatusRefreshPending = false
    private func requestCacheStatusRefresh() {
        guard !cacheStatusRefreshPending else { return }
        cacheStatusRefreshPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cacheStatusRefreshPending = false
            self.refreshCacheStatus()
        }
    }
    private func refreshCacheStatus() {
        if downloadedQueue != nil { cacheStatusItems = []; return }
        // File validation runs on playback events/the existing watchdog, never
        // inside a SwiftUI render pass. Multiple cache mutations coalesce.
        let next = cache.statusItems(state: ownsOutput ? state : nil, profile: loadedProfile)
        guard next.count != cacheStatusItems.count || zip(next, cacheStatusItems).contains(where: { pair in
            pair.0.id != pair.1.id || pair.0.loadedBytes != pair.1.loadedBytes ||
                pair.0.totalBytes != pair.1.totalBytes || pair.0.state != pair.1.state
        }) else { return }
        cacheStatusItems = next
    }
    var isPlaying: Bool { player.timeControlStatus == .playing }
    var playbackProgressConfirmed: Bool { isPlaying && loadedKey != nil && progressVerifiedKey == loadedKey && !recovering && !playbackFailed }
    var showsConnectionRecoveryNotice: Bool {
        let cachedAudioIsProgressing = playbackProgressConfirmed &&
            (player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true
        return connectionInterrupted && !cachedAudioIsProgressing
    }
    private(set) var rowOutputIsPlaying = false
    var ownsOutput: Bool { state?.ownerDeviceId == deviceId }
    var hasOtherOutput: Bool { downloadedQueue == nil && state?.ownerDeviceId != nil && !ownsOutput }
    var offersTakeover: Bool { hasOtherOutput && state?.currentTrackId != nil }
    var needsTakeover: Bool { hasOtherOutput && (state?.ownerActive ?? (state?.playing == true)) }
    var showsPauseControl: Bool {
        if let queue = downloadedQueue {
            return queue.playing && !playbackFailed && permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true)
        }
        if hasOtherOutput { return needsTakeover && state?.playing == true && state?.observed != "failed" }
        if playbackFailed || (loadedKey != nil && completedKey == loadedKey) { return false }
        return permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true)
    }
    private var pollTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private(set) var reconciling = false
    private var controlRevision = 0 { didSet { cancelFastForward(); cancelSoundTransition() } }
    private var liveUpdatePending = false
    private var reportPending = false
    private var liveConnected = false
    private var prepareTask: Task<Void, Never>?
    private var preparationGeneration = UUID()
    private var endedTransitionID: String?
    private var loadedProfile = "original" { didSet { requestCacheStatusRefresh() } }
    private var retryPreparation = false
    private var loadedKey: String?
    private struct FastForwardHold {
        let origin: UUID
        let player: AVQueuePlayer
        let item: AVPlayerItem
        let key: String
        let session: UUID
        let authorization: Int
        let control: Int
        let intent: UUID
        let wasPlaying: Bool
        let serverPlaying: Bool
        let serverSeek: Int?
    }
    private var fastForwardHold: FastForwardHold?
    @ObservationIgnored private var fastForwardTask: Task<Void, Never>?
    private let systemFastForwardOrigin = UUID()
    private var lastSystemSeekTimestamp = -Double.infinity
    private var systemSeekNotBefore = ProcessInfo.processInfo.systemUptime
    private var systemSeekPublicationKey: String?
    @ObservationIgnored weak var favorites: FavoritesStore?
    private var favoriteSystemBinding: String?
    func refreshSystemFavorite() {
        let command = systemSession.commands.likeCommand
        guard !externalOutput, controlsLocalOutput, permission.enabled, let id = currentTrackID, let favorites else {
            command.isEnabled = false; command.isActive = false; return
        }
        let liked = favorites.ids.contains(id)
        command.isActive = liked; command.isEnabled = !favorites.pending.contains(id)
        command.localizedTitle = liked ? "Remove from Liked songs" : "Add to Liked songs"
        command.localizedShortTitle = liked ? "Liked" : "Add"
        let session = sessionGeneration, authorization = authorizationRevision
        let binding = "\(session):\(authorization):\(id)"
        guard binding != favoriteSystemBinding else { return }
        favoriteSystemBinding = binding; command.removeTarget(nil)
        command.addTarget { @Sendable [weak self] event in
            guard let feedback = event as? MPFeedbackCommandEvent else { return .commandFailed }
            let liked = !feedback.isNegative
            Task { @MainActor in
                guard let self, self.sessionGeneration == session, self.authorizationRevision == authorization,
                      self.currentTrackID == id, self.controlsLocalOutput, !self.externalOutput, self.permission.enabled else { return }
                await self.favorites?.set(id, liked: liked)
                self.refreshSystemFavorite()
            }
            return .success
        }
    }
    var fastForwarding: Bool { fastForwardHold != nil }
    var canFastForward: Bool {
        controlsLocalOutput && !externalOutput && permission.enabled && !permission.authorizationRevoked && !permission.interrupted && !permission.reconciling &&
        !busy && !recovering && !preparationSeeking && !playbackFailed && !skipPending &&
        (seekCheckpoint == nil || seekCheckpoint?.completed == true) && activationTask == nil &&
        loadedKey != nil && loadedKey == desiredKey && loadedKey != completedKey &&
        player.currentItem?.status == .readyToPlay && timeline.duration != nil
    }
    private func fastForwardMatches(_ hold: FastForwardHold) -> Bool {
        sessionGeneration == hold.session && authorizationRevision == hold.authorization &&
        controlRevision == hold.control && explicitPlaybackIntent == hold.intent &&
        currentPlayingIntent == hold.serverPlaying &&
        (hold.serverSeek == nil || state?.seekIntent == hold.serverSeek) &&
        player === hold.player && player.currentItem === hold.item && loadedKey == hold.key && canFastForward
    }
    private var retainsPausedFastForward: Bool {
        guard let hold = fastForwardHold, !hold.wasPlaying else { return false }
        return fastForwardMatches(hold)
    }
    @discardableResult func beginFastForward(origin: UUID) -> Bool {
        cancelFastForward()
        adoptSoundTransitionIfNeeded(); cancelSoundTransition()
        guard canFastForward, let item = player.currentItem, let key = loadedKey else { return false }
        onUserPlaybackIntent?()
        guard canFastForward else { return false }
        let hold = FastForwardHold(origin: origin, player: player, item: item, key: key,
            session: sessionGeneration, authorization: authorizationRevision, control: controlRevision,
            intent: explicitPlaybackIntent, wasPlaying: player.rate > 0 && currentPlayingIntent,
            serverPlaying: currentPlayingIntent, serverSeek: downloadedQueue == nil ? state?.seekIntent : nil)
        fastForwardHold = hold
        if hold.wasPlaying { player.rate = 2 }
        publishNowPlaying()
        fastForwardTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.fastForwardHold?.origin == origin else { return }
                guard self.fastForwardMatches(hold) else { self.cancelFastForward(); return }
                if !hold.wasPlaying {
                    let sample = hold.item.currentTime().seconds
                    guard sample.isFinite, let duration = self.timeline.duration else { self.cancelFastForward(); return }
                    let target = min(max(0, duration - 0.05), max(0, sample) + 0.8)
                    _ = await self.seekPlayer(hold.player, target)
                    guard !Task.isCancelled, self.fastForwardHold?.origin == origin, self.fastForwardMatches(hold) else { return }
                    self.updatePlaybackTimeline()
                }
            }
        }
        return true
    }
    /// Only the owner of this press may end it. A retired view/system event
    /// cannot restore the rate or seek a replacement song/session.
    @discardableResult func endFastForward(origin: UUID) -> Task<Void, Never>? {
        guard let hold = fastForwardHold, hold.origin == origin else { return nil }
        let matches = fastForwardMatches(hold)
        cancelFastForward()
        guard matches else { return nil }
        let sample = hold.item.currentTime().seconds
        guard sample.isFinite, sample >= 0 else { return nil }
        updatePlaybackTimeline(); publishNowPlaying()
        return Task { [weak self] in
            guard let self, self.fastForwardMatches(hold), !Task.isCancelled else { return }
            await self.send("seek", seek: sample)
        }
    }
    private func cancelFastForward() {
        guard let hold = fastForwardHold else { return }
        fastForwardHold = nil; fastForwardTask?.cancel(); fastForwardTask = nil
        hold.item.cancelPendingSeeks()
        guard hold.player === player, hold.item === player.currentItem else { return }
        // A call, Pause, or ownership loss may already have stopped the engine.
        // Returning from a held press must never grant playback permission.
        if hold.wasPlaying, player.rate > 0,
           permission.allowsPlayback(ownsOutput: controlsLocalOutput, serverPlaying: currentPlayingIntent, mediaReady: loadedKey != nil) {
            player.rate = 1
        } else { player.pause() }
    }
    func systemFastForward(begin: Bool, timestamp: TimeInterval) {
        guard timestamp.isFinite, timestamp >= systemSeekNotBefore, timestamp >= lastSystemSeekTimestamp else { return }
        lastSystemSeekTimestamp = timestamp
        if begin { _ = beginFastForward(origin: systemFastForwardOrigin) }
        else { endFastForward(origin: systemFastForwardOrigin) }
    }
    private var completedKey: String?
    private var routeRecoveryTask: Task<Void, Never>?
    private var recoveryGeneration = UUID()
    private var recoveryDeadlineTask: Task<Void, Never>?
    private var recoveryBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var preparationBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var watchdogTask: Task<Void, Never>?
    private var lastProgressTime = ProcessInfo.processInfo.systemUptime
    private var lastProgressPosition = 0.0
    private var progressAnchorItem: ObjectIdentifier?
    private var progressAnchorPosition = 0.0
    private var progressAnchorTime = 0.0
    private var latestSeekStartedAt = -Double.infinity
    private var progressVerifiedKey: String?
    private var mediaWindow: [Int: MediaItem] = [:]
    private struct PlaybackIdentity: Equatable {
        let track: Int?, play: Int, owner: String?, epoch: Int
        init(_ state: PlaybackState) { track = state.currentTrackId; play = state.playId; owner = state.ownerDeviceId; epoch = state.ownerEpoch }
    }
    private struct OwnershipTransfer {
        let operation: Int; let session: UUID; let before: PlaybackIdentity; let after: PlaybackIdentity
    }
    private var inFlightOwnershipTransfer: Int?
    private var completedOwnershipTransfer: OwnershipTransfer?
    private struct SeekCheckpoint {
        let key: String; let identity: PlaybackIdentity; let target: Double; let item: AVPlayerItem
        let session: UUID; let token: UUID; let priority: UUID?
        var started: TimeInterval; var completed: Bool? = nil; var baseline: Double? = nil
    }
    private var seekCheckpoint: SeekCheckpoint?
    private var seekTask: Task<Void, Never>?
    private var pendingSeekRecovery = false
    typealias PreparedSeek = @MainActor (AVPlayer, Double, @escaping @MainActor (Bool) -> Void) -> Void
    private let preparedSeek: PreparedSeek
    private var seekGeneration = UUID()
    private let seekPlayer: @MainActor (AVPlayer, Double) async -> Bool
    private var resumeCheckpoint: Double?
    private var endedRetryAfter: TimeInterval?
    private var recoveryRetryAfter: TimeInterval?
    private var recoveryUsed = false
    private var recoveryStableSince: TimeInterval?
    private var pendingPause = false
    private var commandMutationInFlight = false
    private var preparationSeeking = false
    private(set) var recovering = false
    private(set) var playbackFailed = false
    private(set) var historyRevision = 0
    private var reportedHistoryKey: String?
    @ObservationIgnored var onHistoryRecorded: (@MainActor () -> Void)?
    private var desiredKey: String?
    private var seekIntent = -1
    private var heartbeatSequence: HeartbeatSequence
    private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var audioLifecycleObservation: AudioSessionLifecycleObservation?
    private var timeObserver: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentObservation: NSKeyValueObservation?
    private var diagnosticState: String?
    private var historyRequestKey: String?
    private var permission = PlaybackPermission() {
        didSet {
            if permission.reconciling { invalidateMusicCheckpoint() }
            if !permission.allowsPlayback(ownsOutput: controlsLocalOutput, serverPlaying: currentPlayingIntent, mediaReady: loadedKey != nil) {
                if !permission.enabled || permission.interrupted || permission.reconciling || fastForwardHold?.wasPlaying == true { cancelFastForward() }
                cancelSoundTransition()
            }
        }
    }
    private var commandInFlight = false
    private(set) var navigationPending = false
    private var navigationTarget: String?
    private var navigationStarted = 0.0
    private var activationTask: Task<Void, Never>?
    private var activationGeneration = UUID()
    private var deactivationTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var metadataRequestedId: Int?
    private var routeSettlingUntil = 0.0
    private var routeSettleStarted = 0.0
    var skipPending: Bool { navigationPending || endedInFlight }
    var transitionMessage: String? { skipPending ? "Skipping…" : (busy ? "Preparing playback…" : (ownsOutput && showsPauseControl && loadedKey != nil && progressVerifiedKey != loadedKey ? "Starting playback…" : nil)) }
    private func finishNavigation() {
        if navigationPending { PlaybackDiagnostics.event("navigation-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - navigationStarted) * 1000))") }
        navigationPending = false; navigationTarget = nil
    }

    private var endedInFlight = false
    // AVFoundation can report an early EOF while leaving status readyToPlay.
    // Bind that terminal signal to the exact item, never its track or successor.
    @ObservationIgnored private weak var prematureEndItem: AVPlayerItem?
    private var endedTask: Task<Void, Never>?
    private var endedGeneration = UUID()
    private var sessionGeneration = UUID()

    /// Replace visible/system artwork without touching the player or queue.
    func refreshArtwork() {
        guard let id = currentTrackID else { return }
        let path = track.flatMap { $0.id == id ? $0.artwork : nil } ?? "/api/v1/artwork/\(id)"
        let generation = sessionGeneration
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let self else { return }
            let decoded = await self.artworkStore.image(path, pixels: 2048)
            guard !Task.isCancelled, self.sessionGeneration == generation, self.currentTrackID == id else { return }
            self.artwork = decoded; self.artworkRevision += 1
            self.systemArtwork = decoded.map { NowPlayingArtwork.make(image: $0) }
            self.receiverArtwork = decoded?.jpegData(compressionQuality: 0.9)
            self.updateReceiverMetadata()
            self.publishNowPlaying()
        }
    }

    @ObservationIgnored private let waitForPreparationDeadline: @MainActor () async throws -> Void
    init(api: APIClient, audioSession: any PlaybackAudioSession = SystemPlaybackAudioSession(), cache: AudioCache? = nil, backgroundTasks: any PlaybackBackgroundTasks = SystemPlaybackBackgroundTasks(), audioLifecycle: AudioSessionLifecycleObservation.Mode = .automatic, makePlayerItem: @escaping (URL) -> AVPlayerItem = { AVPlayerItem(url: $0) }, remoteActivity: RemotePlaybackActivity? = nil, updateLocalPresence: (@MainActor (APIClient, PlaybackState, Bool) async -> Void)? = nil, monitorNetwork: Bool = true, invalidateNetwork: (@Sendable () async -> Void)? = nil, waitForPreparationDeadline: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(30)) },
         seekPlayer: @escaping @MainActor (AVPlayer, Double) async -> Bool = { player, target in
             await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
         }, preparedSeek: PreparedSeek? = nil) {
        self.waitForPreparationDeadline = waitForPreparationDeadline
        self.seekPlayer = seekPlayer
        self.preparedSeek = preparedSeek ?? { player, target, complete in
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { result in
                Task { @MainActor in complete(result) }
            }
        }
        self.itemFactory = makePlayerItem
        self.updateLocalPresence = updateLocalPresence
        self.backgroundTasks = backgroundTasks
        self.api = api
        self.sound = NativeSoundController(api: api)
        self.artworkStore = ArtworkStore(api: api)
        let resilience = NetworkResilience()
        self.resilience = resilience
        self.cache = cache ?? AudioCache(onTransfer: { [weak resilience] bytes, seconds, ticket in
            Task { @MainActor in resilience?.measuredTransfer(bytes: bytes, seconds: seconds, ticket: ticket) }
        })
        self.remoteActivity = remoteActivity ?? RemotePlaybackActivity(api: api)
        self.audioSession = audioSession
        self.monitorNetwork = monitorNetwork
        self.invalidateNetwork = invalidateNetwork ?? { await api.networkChanged() }
        self.outputName = audioSession.outputName
        let key = "arrify.native.device-id"
        deviceId = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString.lowercased()
        UserDefaults.standard.set(deviceId, forKey: key)
        heartbeatSequence = HeartbeatSequence(previous: UserDefaults.standard.integer(forKey: "arrify.native.heartbeat-sequence"))
        // Route music through AVAudioSession; external item playback can open
        // a video-style receiver surface even when the source contains only audio.
        player.allowsExternalPlayback = false
        // End events choose either verified local continuity or a server-confirmed
        // transition; automatic AVQueuePlayer advancement would bypass that fence.
        player.actionAtItemEnd = .pause
        configureSystemControls()
        installTimeObserver()
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                self.checkPlaybackProgress()
            }
        }
        sound.onChange = { [weak self] in
            self?.adoptSoundTransitionIfNeeded(); self?.cancelSoundTransition()
            self?.refreshSoundProcessing(); self?.refreshSoundTransition()
        }
        sound.onAccessFailure = { [weak self] error in
            guard let self else { return }
            if !self.handlePlaybackAccessFailure(error), case APIError.signInRequired = error { self.revokePlaybackAuthorization() }
        }
        observe(AVPlayerItem.failedToPlayToEndTimeNotification) { owner, note in
            if note.itemId == owner.player.currentItem.map(ObjectIdentifier.init) {
                PlaybackDiagnostics.event("item-failed \(note.errorFields)")
                owner.recoverServerRoute()
            }
        }
        observe(AVPlayerItem.playbackStalledNotification) { owner, note in
            if note.itemId == owner.player.currentItem.map(ObjectIdentifier.init) {
                PlaybackDiagnostics.event("item-stalled")
                // AVPlayer may recover on its own; the progress watchdog bounds waiting.
            }
        }
        observe(AVPlayerItem.didPlayToEndTimeNotification) { owner, note in
            // An EOF queued before a newer seek must not finish that seek's song.
            guard note.receivedAt >= owner.latestSeekStartedAt else { return }
            owner.adoptSoundTransitionIfNeeded()
            if owner.handlePreparedGaplessEnd(note.itemId) { return }
            if owner.downloadedQueue != nil {
                guard note.itemId == owner.player.currentItem.map(ObjectIdentifier.init), owner.completedKey != owner.loadedKey else { return }
                owner.finishDownloadedSong(); return
            }
            guard let identity = note.itemId, let ended = owner.queuedTracks[identity],
                  identity == owner.player.currentItem.map(ObjectIdentifier.init),
                  owner.loadedKey != nil, owner.loadedKey != owner.completedKey,
                  ended == owner.state?.currentTrackId, !owner.endedInFlight,
                  owner.permission.allowsPlayback(ownsOutput: owner.ownsOutput, serverPlaying: owner.state?.playing == true, mediaReady: true) else { return }
            // Record the accepted end before cancellation, so logs distinguish an
            // end causing recovery cancellation from cancellation causing an end.
            if let item = owner.player.currentItem {
                let position = owner.confirmedPlaybackPosition(item,
                    sample: note.position ?? item.currentTime().seconds, maximumAge: 2)
                let duration = note.duration ?? item.duration.seconds
                // A truncated stream can emit EOF while a replacement is still
                // recovering. It must not consume the queue or an end-of-song
                // timer. Keep recovery on this occurrence and its saved cursor.
                if MusicEndValidation.isPremature(position: position, duration: duration) {
                    PlaybackDiagnostics.event("item-ended-premature position=\(position) duration=\(duration) recovering=\(owner.recovering)")
                    _ = owner.playbackFailure(.prematureEnd, item: item)
                    owner.prematureEndItem = item
                    if !owner.recovering { owner.recoverServerRoute() }
                    return
                }
                PlaybackDiagnostics.event("item-ended position=\(position) duration=\(duration) recovering=\(owner.recovering)")
            }
            if owner.checkSleepTimer(songEnded: true) { return }
            owner.cancelRecovery()
            owner.controlRevision += 1
            owner.completedKey = owner.loadedKey
            owner.endedTransitionID = UUID().uuidString.lowercased()
            owner.endedInFlight = true
            if owner.advanceCachedSuccessor() {
                owner.endedInFlight = false
                owner.synchronizeCachedTransitions()
                return
            }
            PlaybackDiagnostics.event("track-ended awaiting-server-confirmation")
            owner.transitionTask = owner.backgroundTasks.begin("Finish song transition") { [weak owner] in
                owner?.finishBackgroundTransition()
            }
            let session = owner.sessionGeneration
            let completion = UUID(); owner.endedGeneration = completion
            owner.endedTask = Task {
                defer {
                    if owner.endedGeneration == completion {
                        owner.endedTask = nil; owner.endedInFlight = false
                        owner.finishBackgroundTransition()
                    }
                }
                // Never drop an end event just because a user command is finishing.
                for attempt in 0..<3 {
                    while owner.commandInFlight {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        guard owner.sessionGeneration == session, owner.endedGeneration == completion else { return }
                    }
                    guard !Task.isCancelled, owner.sessionGeneration == session, owner.endedGeneration == completion else { return }
                    guard owner.permission.allowsPlayback(ownsOutput: owner.ownsOutput, serverPlaying: owner.state?.playing == true, mediaReady: true),
                          owner.state?.currentTrackId == ended, owner.player.currentItem.map(ObjectIdentifier.init) == identity,
                          owner.loadedKey != nil, owner.loadedKey == owner.completedKey else { break }
                    await owner.send("next", automatic: true)
                    guard !Task.isCancelled, owner.sessionGeneration == session, owner.endedGeneration == completion else { return }
                    if owner.player.currentItem.map(ObjectIdentifier.init) != identity || owner.loadedKey != owner.completedKey { break }
                    do { try await Task.sleep(for: .seconds(attempt + 1)) } catch { return }
                }
                if owner.player.currentItem.map(ObjectIdentifier.init) == identity,
                   owner.loadedKey != nil, owner.loadedKey == owner.completedKey, owner.state?.playing == true {
                    // Keep the ended item fenced: reloading the unchanged server
                    // track would replay it from an old heartbeat cursor.
                    owner.pauseMusicOutput()
                    owner.message = "Could not confirm the next song. Tap Next to retry."
                    owner.endedRetryAfter = ProcessInfo.processInfo.systemUptime + 15
                }
                owner.endedInFlight = false; owner.finishBackgroundTransition(); owner.startReadAhead()
                if owner.liveUpdatePending { await owner.reconcile(report: false) }
            }
        }
        self.cache.onStatusChange = { [weak self] in self?.requestCacheStatusRefresh() }
        requestCacheStatusRefresh()
        audioLifecycleObservation = AudioSessionLifecycleObservation(mode: audioLifecycle) { [weak self] event in
            self?.handleAudioSessionLifecycle(event)
        }
        observe(UIApplication.didBecomeActiveNotification) { owner, _ in
            owner.outputSelectionChanged(trigger: "foreground")
            Task {
                guard owner.pollTask != nil else { return }
                await owner.foregrounded()
            }
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { owner, _ in
            owner.audioSession.invalidate()
            owner.cancelRecovery(); owner.permission.userPause(); owner.pauseMusicOutput()
            owner.playbackFailed = true; owner.message = "Audio service interrupted. Tap Play to resume."
            PlaybackDiagnostics.event("media-services-lost")
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { owner, _ in
            owner.audioSession.invalidate()
            owner.cancelRecovery(); owner.controlRevision += 1; owner.permission.userPause()
            owner.cancelPreparation(); owner.aheadTask?.cancel(); owner.aheadTask = nil
            owner.resetPlayerEngine()
            owner.loadedKey = nil; owner.desiredKey = nil; owner.queuedTracks = [:]
            owner.busy = false; owner.preparationSeeking = false; owner.playbackFailed = true
            owner.message = "Audio service restarted. Tap Play to resume."
            PlaybackDiagnostics.event("media-services-reset")
        }
        observe(AVAudioSession.routeChangeNotification) { owner, note in
            owner.outputSelectionChanged(trigger: "route-change", reason: note.routeReason, previousOutputs: note.previousOutputs)
            owner.updateReceiverMetadata()
            owner.publishNowPlaying()
            owner.handleRouteChange(reason: note.routeReason, previousWasAirPlay: note.previousOutputs?.contains { $0.portType == AVAudioSession.Port.airPlay.rawValue } == true)
        }
    }
    func handleAudioSessionLifecycle(_ event: AudioSessionLifecycleEvent) {
        adoptSoundTransitionIfNeeded()
        // A remote controller, dormant music coordinator or restored session must
        // not claim audio focus in response to another player's lifecycle events.
        guard controlsLocalOutput, !externalOutput, permission.enabled else { return }
        if checkSleepTimer() { return }
        switch event {
        case .active:
            PlaybackDiagnostics.event("audio-session-active kind=music")
            refreshOutput(trigger: "session-active")
            return // Activity is not user intent or permission to resume.
        case .inactive(let source):
            audioSession.invalidate()
            PlaybackDiagnostics.event("audio-session-inactive kind=music source=\(source.rawValue)")
            if source == .app { return }
            if source == .unknown {
                // An unrecognized context cannot grant automatic resumption.
                permission.userPause()
            }
            // Even a repeated inactive signal revokes activation work that a
            // newer explicit request may have started during the interruption.
            controlRevision += 1
            guard !permission.interrupted else { return }
            cancelRecovery()
            permission.interruptionBegan(wasPlaying: currentPlayingIntent, ownsOutput: controlsLocalOutput)
            pauseMusicOutput(); finishBackgroundTransition()
            PlaybackDiagnostics.event("audio-interruption began")
        case .resumption(let shouldResume):
            // A duplicate/late recommendation cannot change a newer explicit
            // play, pause or owner. Only this interrupted local intent is eligible.
            guard permission.interrupted else { return }
            controlRevision += 1
            permission.interruptionEnded(shouldResume: shouldResume)
            resetProgressClock()
            PlaybackDiagnostics.event("audio-session-resumption kind=music resume=\(shouldResume)")
            PlaybackDiagnostics.event("audio-interruption ended resume=\(shouldResume)")
            if permission.allowsPlayback(ownsOutput: controlsLocalOutput, serverPlaying: currentPlayingIntent, mediaReady: true) {
                // Ready local audio must not wait for an unavailable server.
                if resumeCheckpoint != nil { recoveryUsed = false; recoverServerRoute() }
                else { playIfAllowed() }
            }
        }
        let session = sessionGeneration
        Task { [weak self] in
            guard let self, self.sessionGeneration == session,
                  !self.externalOutput, self.controlsLocalOutput else { return }
            // Read the current state; do not replay any captured playback intent.
            await self.reconcile()
        }
    }
    func foregrounded() async {
        PlaybackDiagnostics.event("foreground-reconcile")
        checkSleepTimer()
        // Router freshness/identity checks remain intact; unlock isn't a network change.
        await reconcile()
    }
    @discardableResult func handleRouteChange(reason: UInt?, previousWasAirPlay: Bool) -> Task<Void, Never>? {
        adoptSoundTransitionIfNeeded()
        let remainsAirPlay = audioSession.usesAirPlay
        PlaybackDiagnostics.event("route-change reason=\(reason ?? 0) previous-airplay=\(previousWasAirPlay) current-airplay=\(remainsAirPlay)")
        let canPauseOwner = controlsLocalOutput && permission.enabled
        guard !externalOutput, canPauseOwner || !pendingLocalStarts.isEmpty else { return nil }
        if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
           !(previousWasAirPlay && remainsAirPlay) {
            // Never resume onto the phone speaker after headphones/the last receiver disappear.
            audioSession.invalidate(); routeSettlingUntil = 0
            endPlaybackPriority()
            if !pendingLocalStarts.isEmpty { routeCancelledStartIntent = explicitPlaybackIntent }
            pendingLocalStarts.removeAll()
            cancelRecovery(); pauseMusicOutput(); permission.userPause(); finishNavigation()
            controlRevision += 1
            if downloadedQueue != nil { pauseDownloadedMusic(); return nil }
            guard canPauseOwner, let state else { return nil }
            let context = RouteLossPause(session: sessionGeneration, controlRevision: controlRevision,
                                         userIntent: explicitPlaybackIntent, state: state)
            return Task { [weak self] in
                guard let self else { return }
                await self.send("pause", automatic: true, routeLoss: context)
            }
        } else if remainsAirPlay {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= routeSettlingUntil { routeSettleStarted = now }
            routeSettlingUntil = min(now + 3, routeSettleStarted + 8)
        }
        return nil
    }
    private func resetPlayerEngine() {
        pauseMusicOutput()
        prematureEndItem = nil
        if let observer = timeObserver { player.removeTimeObserver(observer); timeObserver = nil }
        statusObservation = nil; currentObservation = nil; itemObservation = nil
        player = AVQueuePlayer(); player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause; installTimeObserver()
        if systemSession.replacePlayer(player) {
            nowPlayingGate = NowPlayingUpdateGate()
            configureSystemControls()
        }
    }
    private func installTimeObserver() {
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.playerStateChanged() }
        }
        currentObservation = player.observe(\.currentItem, options: [.new]) { [weak self] engine, _ in
            // The arm contains exactly two verified items and read-ahead cannot
            // append while it exists. Let AVQueuePlayer finish its transition;
            // changing actionAtItemEnd inside its KVO callback can stop it.
            Task { @MainActor [weak self] in
                guard let self, self.player === engine else { return }
                self.adoptSoundTransitionIfNeeded()
                self.itemObservation = self.player.currentItem?.observe(\.status, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in self?.playerStateChanged() }
                }
                self.protectInstalledCache()
                self.playerStateChanged()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { @Sendable [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.checkSleepTimer() { return }
                guard self.updatePlaybackTimeline() else { return }
                PlaybackDiagnostics.record("playback-tick position=\(self.position) duration=\(self.duration)")
                self.persistMusicCheckpoint()
                self.publishNowPlaying()
                if self.player.currentItem?.status == .failed { self.recoverServerRoute() }
            }
        }
    }
    @discardableResult
    func updatePlaybackTimeline() -> Bool {
        guard controlsLocalOutput, let item = player.currentItem,
              queuedTracks[ObjectIdentifier(item)] == currentTrackID else { return false }
        // A queued timer callback can carry the preceding item's time. Read
        // both values from the current, identity-checked item at execution time.
        let sample = item.currentTime().seconds
        if sample.isFinite, !recovering, resumeCheckpoint == nil {
            position = max(0, sample); rememberProgress(item, sample: sample)
        }
        let length = item.duration.seconds
        duration = length.isFinite ? max(0, length) : 0
        return true
    }
    private func playerStateChanged() {
        adoptSoundTransitionIfNeeded(); refreshSoundTransition()
        rowOutputIsPlaying = isPlaying
        let item = player.currentItem
        let waiting: String
        switch player.reasonForWaitingToPlay {
        case .toMinimizeStalls: waiting = "buffer"
        case .evaluatingBufferingRate: waiting = "evaluating"
        case .noItemToPlay: waiting = "no-item"
        case nil: waiting = "none"
        default: waiting = "other"
        }
        let snapshot = "player-state engine=\(player.status.rawValue) status=\(item?.status.rawValue ?? -1) time=\(player.timeControlStatus.rawValue) waiting=\(waiting) empty=\(item?.isPlaybackBufferEmpty ?? true)"
        if snapshot != diagnosticState { diagnosticState = snapshot; PlaybackDiagnostics.record(snapshot) }
        publishNowPlaying()
        if item?.status == .failed, !busy, !recovering, !playbackFailed { recoverServerRoute() }
        // Record actual starts promptly; short songs must not depend on the polling interval.
        if isPlaying, loadedKey != nil, historyRequestKey != loadedKey, !recovering {
            historyRequestKey = loadedKey
            Task { [weak self] in await self?.reconcile() }
        }
    }
    private func resetProgressClock() {
        lastProgressTime = ProcessInfo.processInfo.systemUptime
        lastProgressPosition = player.currentTime().seconds.isFinite ? player.currentTime().seconds : position
        progressAnchorItem = player.currentItem.map(ObjectIdentifier.init)
        progressAnchorPosition = lastProgressPosition.isFinite ? max(0, lastProgressPosition) : 0
        progressAnchorTime = lastProgressTime
    }
    private func rememberProgress(_ item: AVPlayerItem, sample: Double) {
        guard sample.isFinite, sample >= 0 else { return }
        let identity = ObjectIdentifier(item)
        if progressAnchorItem != identity || sample >= progressAnchorPosition {
            progressAnchorItem = identity; progressAnchorPosition = sample
            progressAnchorTime = ProcessInfo.processInfo.systemUptime
        }
    }
    private func confirmedPlaybackPosition(_ item: AVPlayerItem, sample: Double,
                                           maximumAge: TimeInterval = .infinity) -> Double {
        // AirPlay can report an older clock at EOF. Keep the same item's last
        // confirmed position; explicit seeks and replacements reset this anchor.
        let anchored = progressAnchorItem == ObjectIdentifier(item) &&
            ProcessInfo.processInfo.systemUptime - progressAnchorTime <= maximumAge
        let fallback = sample.isFinite && sample >= 0 ? sample : position
        return [fallback, anchored ? progressAnchorPosition : .nan]
            .filter { $0.isFinite && $0 >= 0 }.max() ?? 0
    }
    /// Wall-clock observation still runs when AVPlayer's media-time observer stops.
    func checkPlaybackProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        adoptSoundTransitionIfNeeded(); refreshSoundTransition()
        if checkSleepTimer() { return }
        if downloadedQueue != nil {
            _ = updatePlaybackTimeline()
            if player.currentItem?.status == .failed { failDownloadedItem() }
            else if !busy, loadedKey != completedKey,
                    permission.allowsPlayback(ownsOutput: true, serverPlaying: currentPlayingIntent, mediaReady: loadedKey != nil) {
                let sample = player.currentTime().seconds
                if sample.isFinite, sample > lastProgressPosition + 0.02 {
                    lastProgressPosition = sample; lastProgressTime = now
                    if downloadedStableSince == nil { downloadedStableSince = now }
                    if now - (downloadedStableSince ?? now) >= 5 { downloadedRecoveryUsed = false }
                    progressVerifiedKey = loadedKey; endPlaybackPriority()
                } else if now - lastProgressTime > 20, now >= routeSettlingUntil {
                    downloadedStableSince = nil; lastProgressTime = now
                    if downloadedRecoveryUsed { failDownloadedItem() }
                    else {
                        downloadedRecoveryUsed = true
                        let session = sessionGeneration, revision = controlRevision, queueID = downloadedQueue?.id
                        let occurrence = downloadedQueue?.occurrence, target = position
                        Task {
                            guard sessionGeneration == session, controlRevision == revision, downloadedQueue?.id == queueID,
                                  downloadedQueue?.occurrence == occurrence, !Task.isCancelled else { return }
                            await loadDownloadedCurrent(position: target, explicit: false, forceReplacement: true)
                        }
                    }
                }
            }
            publishNowPlaying(); return
        }
        refreshCacheStatus()
        synchronizeCachedControl()
        if now >= cachedSyncAfter, !cachedTransitions.isEmpty || cachedReconcileRequired {
            synchronizeCachedTransitions()
        }
        if pendingSeekRecovery, let checkpoint = seekCheckpoint,
           checkpoint.session == sessionGeneration, checkpoint.key == loadedKey,
           checkpoint.item === player.currentItem, state.map(PlaybackIdentity.init) == checkpoint.identity,
           now >= routeSettlingUntil, !busy, !recovering,
           permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true) {
            // A failed seek can arrive during a continuing AirPlay route change.
            // It is pending until admission, rather than a terminal failed state
            // that the normal watchdog would never revisit.
            recoverServerRoute()
        }
        guard ownsOutput, loadedKey != nil, loadedKey != completedKey, !busy, !recovering, !playbackFailed,
              permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true),
              let item = player.currentItem else { resetProgressClock(); return }
        if item.status == .failed { recoverServerRoute(); return }
        let sample = player.currentTime().seconds
        if resumeCheckpoint == nil { rememberProgress(item, sample: sample) }
        if let checkpoint = seekCheckpoint, checkpoint.key == loadedKey, checkpoint.item !== item {
            // An independent replacement owns playback now. Retire only the old
            // seek and its matching barrier; never pause/recover the new item.
            seekGeneration = UUID(); seekTask?.cancel(); seekTask = nil
            seekCheckpoint = nil; resumeCheckpoint = nil
            if let priority = checkpoint.priority { endPlaybackPriority(priority) }
        }
        if let checkpoint = seekCheckpoint, checkpoint.key == loadedKey {
            let advanced = checkpoint.completed == true && checkpoint.item === item && sample.isFinite &&
                checkpoint.baseline.map { sample > $0 + 0.1 } == true
            if advanced {
                seekCheckpoint = nil; resumeCheckpoint = nil
                PlaybackDiagnostics.event("seek-progress-confirmed")
            } else {
                if now - checkpoint.started >= 8 {
                    _ = playbackFailure(.progressTimeout, item: item)
                    recoverServerRoute()
                }
                return
            }
        }
        if navigationPending, navigationTarget == loadedKey, sample.isFinite, sample > lastProgressPosition + 0.1 { finishNavigation() }
        if sample.isFinite, sample < lastProgressPosition - 0.5 {
            // A confirmed seek/repeat may move backward; establish a new baseline.
            lastProgressPosition = sample; lastProgressTime = now
        } else if sample.isFinite, sample > lastProgressPosition + 0.1 {
            position = sample; lastProgressPosition = sample; lastProgressTime = now
            if let target = playbackPriority?.target, target == loadedKey { endPlaybackPriority() }
            if cache.startupPending { cache.playbackStarted(); startReadAhead() }
            if progressVerifiedKey != loadedKey {
                progressVerifiedKey = loadedKey
                PlaybackDiagnostics.event("playback-progress-confirmed")
                Task { [weak self] in await self?.reconcile() }
            }
            if recoveryUsed {
                if recoveryStableSince == nil { recoveryStableSince = now }
                if now - (recoveryStableSince ?? now) >= 15 { recoveryUsed = false }
            }
        } else if now - lastProgressTime >= 8, now >= routeSettlingUntil {
            recoveryStableSince = nil
            _ = playbackFailure(.progressTimeout, item: item)
            recoverServerRoute()
        }
    }
    private func observe(_ name: Notification.Name, action: @escaping @MainActor (PlaybackCoordinator, AudioNotice) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { @Sendable [weak self] note in
            let event = AudioNotice(note)
            MainActor.assumeIsolated { if let self { action(self, event) } }
        })
    }
    private func finishBackgroundTransition() {
        if transitionTask != .invalid { backgroundTasks.end(transitionTask); transitionTask = .invalid }
    }
    var onNetworkAvailable: (() -> Void)?
    var onPlaybackPriority: ((UUID, Bool) -> Void)?
    var onUserPlaybackIntent: (() -> Void)?
    var onExplicitMusic: (() -> Void)?
    var onPlaybackState: ((PlaybackState) -> Void)?
    var externalControl: ((String, Double?) -> Bool)?
    private var externalOutput = false
    func suspendForAudiobook() {
        if downloadedQueue != nil { pauseDownloadedMusic(synchronize: false) }
        sleepTimer.cancel()
        retireCachedControl()
        // Cancellation before negotiation sends no music mutation; a request
        // already submitted keeps its immutable receipt for later reconciliation.
        cachedSyncGeneration = UUID(); cachedSyncTask?.cancel(); cachedSyncTask = nil
        systemSession.clear()
        nowPlayingGate = NowPlayingUpdateGate()
        pendingLocalStarts.removeAll()
        routeCancelledStartIntent = nil
        controlRevision += 1
        endPlaybackPriority()
        externalOutput = true; permission.userPause(); pauseMusicOutput()
        refreshSystemFavorite(); systemSession.commands.seekForwardCommand.isEnabled = false
        cancelPreparation(); cancelRecovery(); activationTask?.cancel(); activationTask = nil
        if busy || preparationSeeking { desiredKey = nil; loadedKey = nil; busy = false; preparationSeeking = false }
        audioSession.invalidate()
        aheadTask?.cancel(); aheadTask = nil; aheadGeneration = UUID(); aheadCompletedRevision = nil
        artworkPrefetchTask?.cancel(); artworkPrefetchTask = nil
        cache.pausePrefetch()
        // Retain downloaded successors and the music queue for the next music tap.
        Task { await remoteActivity.stop() }
    }
    @ObservationIgnored private var receivedNetworkPath = false
    func start() {
        guard pollTask == nil else { return }
        Task { [weak self] in await self?.sound.configure() }
        resilience.readyCachedPrefix = { [weak self] in
            guard let self, self.ownsOutput else { return 0 }
            return self.cache.readyPrefixCount(state: self.state)
        }
        resilience.onPlan = { [weak self] plan in
            guard let self else { return }
            self.protectInstalledCache()
            self.cache.configure(plan, cellular: self.resilience.options.cellularPrefetch)
            self.onNetworkPolicy?(plan)
            self.aheadTask?.cancel(); self.aheadTask = nil; self.aheadCompletedRevision = nil
            if plan.deferNonessential { self.artworkPrefetchTask?.cancel(); self.artworkPrefetchTask = nil }
            // Finish an eligible in-flight download; the cache applies new limits
            // before starting the next. Do not reconstruct AVPlayer on a forecast.
            if !plan.allowDownloads { self.aheadTask?.cancel(); self.aheadTask = nil }
            self.startReadAhead()
        }
        resilience.start()
        protectInstalledCache()
        cache.configure(resilience.plan, cellular: resilience.options.cellularPrefetch)
        receivedNetworkPath = false
        networkMonitorGeneration = UUID()
        let monitorGeneration = networkMonitorGeneration
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            let interface = path.status != .satisfied ? "unavailable" : wifi ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
            let snapshot = PlaybackNetworkSnapshot(satisfied: path.status == .satisfied, wifi: wifi,
                path: ResiliencePath(ResiliencePath.Interface(rawValue: interface) ?? .other,
                    expensive: path.isExpensive, constrained: path.isConstrained))
            Task { @MainActor [weak self] in
                guard let self, self.networkMonitorGeneration == monitorGeneration else { return }
                self.receiveNetworkPath(snapshot)
            }
        }
        if monitorNetwork { networkMonitor = monitor; monitor.start(queue: DispatchQueue(label: "arrify.server-network")) }
        eventsTask = Task { [weak self, api] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await api.listeningEvents { [weak self] in await self?.liveUpdate() }
                    failures = 0
                } catch { failures = min(failures + 1, 5) }
                self?.liveConnected = false
                do { try await Task.sleep(for: .seconds(Double(min(30, 1 << failures)) * Double.random(in: 0.75...1.25))) } catch { return }
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.reconcile()
                let normalDelay = self.liveConnected ? 10.0 : (UIApplication.shared.applicationState == .active ? 5.0 : 15.0)
                let delay = self.connectionFailures == 0 ? normalDelay : min(60.0, normalDelay * pow(2.0, Double(min(self.connectionFailures, 4)))) * Double.random(in: 0.75...1.25)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }
    func receiveNetworkPath(_ snapshot: PlaybackNetworkSnapshot) {
        guard pollTask != nil else { return }
        networkPathGeneration = UUID()
        let invalidate = receivedNetworkPath
        receivedNetworkPath = true
        networkPolicyPending = true
        // These fences cannot wait for an unrelated remote session's teardown.
        remoteActivity.applyNetworkAvailability(wifi: snapshot.wifi)
        PlaybackDiagnostics.event("network-path interface=\(snapshot.path.interface.rawValue) expensive=\(snapshot.path.expensive) constrained=\(snapshot.path.constrained)")
        resilience.networkChanged(snapshot.path)
        if cache.networkChanged(snapshot.path, measurementTicket: resilience.measurementTicket) {
            // Retry admission should not wait for an obsolete reader's10s
            // sleep. Its useful active transfer still owns the cache worker.
            aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil
        }
        pendingNetworkPath = (snapshot, networkPathGeneration, invalidate)
        startNetworkPathWorker()
    }
    private func startNetworkPathWorker() {
        guard networkPathTask == nil, pollTask != nil, pendingNetworkPath != nil else { return }
        let session = sessionGeneration
        networkPathTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.networkPathTask = nil
                self.startNetworkPathWorker()
            }
            // Drain one actor invalidation before admitting another, even when
            // cancellation is not observed by the operation already in flight.
            while self.pollTask != nil, self.sessionGeneration == session, !Task.isCancelled,
                  let next = self.pendingNetworkPath {
                self.pendingNetworkPath = nil
                if next.invalidate { await self.invalidateNetwork() }
                guard self.sessionGeneration == session, !Task.isCancelled else { return }
                guard self.networkPathGeneration == next.token else { continue }
                self.networkPolicyPending = false
                self.startReadAhead()
                if next.snapshot.satisfied { self.cachedSyncAfter = 0; self.onNetworkAvailable?() }
                self.requestPathReconciliation(session: session)
            }
        }
    }
    private func requestPathReconciliation(session: UUID) {
        guard networkReconcileTask == nil else { liveUpdatePending = true; return }
        let token = UUID(); networkReconcileGeneration = token
        networkReconcileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.networkReconcileGeneration == token { self.networkReconcileTask = nil } }
            guard self.sessionGeneration == session, !Task.isCancelled else { return }
            // The existing reconciliation gate coalesces reads/reports. Route
            // invalidation must never wait behind its server response.
            await self.reconcile()
        }
    }
    func stop() {
        cancelSoundTransition(); nextSoundAttemptAfter = 0
        sound.stop()
        leaveDownloadedPlayback()
        sleepTimer.cancel()
        startAdmission = UUID()
        cacheAuthority = nil
        restoredCacheEligibility = false; lastCacheCheckpoint = -Double.infinity
        resilience.stop(); authorizedQueue = nil
        pendingLocalStarts.removeAll()
        routeCancelledStartIntent = nil
        externalOutput = false
        endedGeneration = UUID(); endedTask?.cancel(); endedTask = nil; endedInFlight = false
        cancelRecovery(); resumeCheckpoint = nil; seekCheckpoint = nil; completedOwnershipTransfer = nil; inFlightOwnershipTransfer = nil; preparationSeeking = false; playbackFailed = false; recoveryUsed = false; mediaWindow = [:]; pendingPause = false; reportedHistoryKey = nil; historyRequestKey = nil
        networkMonitor?.cancel(); networkMonitor = nil; serverConnection = ServerConnection()
        networkMonitorGeneration = UUID(); networkPathGeneration = UUID()
        pendingNetworkPath = nil; networkPolicyPending = false
        // A replacement lifecycle queues behind any invalidation already in
        // flight, so an obsolete actor call cannot invalidate a newer route.
        networkPathTask?.cancel()
        networkReconcileGeneration = UUID()
        networkReconcileTask?.cancel(); networkReconcileTask = nil
        localPeer.stop()
        outputRefreshTask?.cancel(); outputRefreshTask = nil; routeDiagnostics.clear()
        selectionToken = UUID(); selectingTrackID = nil
        sourceActionToken = UUID(); pendingSourceAction = nil
        cachedSyncGeneration = UUID(); cachedSyncTask?.cancel(); cachedSyncTask = nil; cachedSyncAfter = 0; cachedSyncFailures = 0
        cachedTransitions = []; cachedExpected = [:]; cachedBefore = [:]; cachedSubmitted = []; sourceWindows = []; cachedReconcileRequired = false; cachedResumeCandidate = nil; cachedConfirmedRevision = nil; cachedMetadata = [:]; offlinePausePending = false
        commandMutationInFlight = false; inFlightMutation = nil; lastMutationResult = nil; cachedMutationDependency = nil
        retireCachedControl()
        authorizationRevision = 0
        endPlaybackPriority()
        sessionGeneration = UUID(); permission = PlaybackPermission(); connectionInterrupted = false; connectionFailures = 0; message = nil
        aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil; finishBackgroundTransition()
        eventsTask?.cancel(); eventsTask = nil; liveUpdatePending = false; reportPending = false; liveConnected = false
        pollTask?.cancel(); pollTask = nil; cancelPreparation(); prepareTask = nil
        pauseMusicOutput(); player.removeAllItems(); queuedTracks = [:]; cache.reset()
        artworkPrefetchTask?.cancel(); artworkPrefetchTask = nil
        artworkTask?.cancel(); artworkTask = nil; artwork = nil; receiverArtwork = nil; systemArtwork = nil
        endedRetryAfter = nil
        loadedKey = nil; completedKey = nil; desiredKey = nil; state = nil; track = nil; position = 0; duration = 0; busy = false
        refreshSystemFavorite(); systemSession.commands.seekForwardCommand.isEnabled = false
        systemSession.clear()
        nowPlayingGate = NowPlayingUpdateGate()
        activationTask?.cancel(); activationTask = nil; metadataTask?.cancel(); metadataTask = nil; metadataRequestedId = nil
        finishNavigation(); routeSettlingUntil = 0; progressVerifiedKey = nil
        let audioSession = audioSession
        let generation = sessionGeneration
        let previousDeactivation = deactivationTask
        deactivationTask = Task { [weak self] in
            await previousDeactivation?.value
            try? await audioSession.deactivate()
            if self?.sessionGeneration == generation { self?.deactivationTask = nil }
        }
    }
    private func liveUpdate() async {
        liveConnected = true; liveUpdatePending = true
        await reconcile(report: false)
    }
    func reconcile(report: Bool = true) async {
        if downloadedQueue != nil { await reconcileDownloadedMusic(report: report); return }
        if !cachedTransitions.isEmpty || cachedSyncTask != nil || cachedReconcileRequired {
            synchronizeCachedTransitions(); return
        }
        if cachedControl != nil {
            synchronizeCachedControl(); return
        }
        guard !endedInFlight, !commandInFlight else { return }
        if reconciling {
            // A read-only refresh can observe a new owner after an older poll
            // started. Keep that demand even when no heartbeat is requested.
            liveUpdatePending = true
            reportPending = reportPending || report
            return
        }
        reconciling = true; liveUpdatePending = false; reportPending = false
        defer {
            reconciling = false
            if liveUpdatePending || reportPending {
                let reportAgain = reportPending
                Task { [weak self] in await self?.reconcile(report: reportAgain) }
            }
        }
        let generation = sessionGeneration
        let revision = controlRevision
        do {
            let update = try await api.state()
            guard generation == sessionGeneration, revision == controlRevision,
                  !endedInFlight, !commandInFlight, !Task.isCancelled else { return }
            await apply(update)
            guard generation == sessionGeneration, revision == controlRevision,
                  !endedInFlight, !commandInFlight, !Task.isCancelled else { return }
            if report, ownsOutput, permission.enabled, loadedKey != nil, loadedKey == desiredKey,
               let current = player.currentItem, queuedTracks[ObjectIdentifier(current)] == state?.currentTrackId {
                updatePlaybackTimeline()
                var heartbeat = PlaybackCommand(action: "heartbeat", deviceId: deviceId)
                heartbeat.ownerEpoch = state?.ownerEpoch; heartbeat.intent = state?.intent
                heartbeat.expectedCurrent = state?.currentTrackId; heartbeat.position = position
                heartbeat.duration = timeline.duration ?? 0
                let buffered = player.currentItem?.loadedTimeRanges.compactMap { $0.timeRangeValue }.map { max(0, $0.end.seconds - position) }.max() ?? 0
                heartbeat.buffer = BufferReport(items: cache.bufferItems(state: state, profile: loadedProfile), playerSeconds: Int(min(86400, max(0, buffered.isFinite ? buffered : 0))),
                                                limitBytes: cache.plan.byteLimit, residentBytes: cache.downloadedBytes)
                let sequence = heartbeatSequence.next()
                UserDefaults.standard.set(sequence, forKey: "arrify.native.heartbeat-sequence")
                heartbeat.reportSeq = sequence
                // A temporary audio-session pause is not a new user Pause intent.
                heartbeat.observed = permission.interrupted ? "interrupted" : (playbackFailed ? "failed" : (recovering ? "recovering" : (isPlaying && progressVerifiedKey == loadedKey ? "playing" : (showsPauseControl ? "buffering" : "paused"))))
                heartbeat.profile = loadedProfile; heartbeat.output = audioSession.outputName
                heartbeat.quality = loadedProfile == "original" ? "Original" : loadedProfile.uppercased()
                let ack = try await api.command(heartbeat)
                guard generation == sessionGeneration, revision == controlRevision, !endedInFlight, !commandInFlight else { return }
                mergeState(ack)
                if heartbeat.observed == "playing", reportedHistoryKey != loadedKey {
                    reportedHistoryKey = loadedKey; historyRevision += 1; onHistoryRecorded?()
                }
            }
            if ownsOutput { refreshOutput() }
            connectionFailures = 0; connectionInterrupted = false
            serverConnection = await api.connection()
            resumeRecoveryAfterConnection()
            resumeEndedAfterConnection()
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch {
            let connection = await api.connection()
            guard generation == sessionGeneration, revision == controlRevision, !Task.isCancelled else { return }
            if handlePlaybackAccessFailure(error) {
                connectionFailures = 0; connectionInterrupted = false
            } else {
                connectionFailures += 1; connectionInterrupted = connectionFailures >= 2
            }
            serverConnection = connection
        }
    }
    private(set) var selectingTrackID: Int?
    private var selectionToken = UUID()
    func play(_ track: Track, in tracks: [Track]) async {
        let token = UUID(); selectionToken = token; selectingTrackID = track.id
        defer { if selectionToken == token { selectingTrackID = nil } }
        let ids = Array(tracks.drop(while: { $0.id != track.id }).prefix(1000).map(\.id))
        await send("play", ids: ids.isEmpty ? [track.id] : ids, selection: token)
    }
    func play(source: LibrarySource, trackId: Int? = nil, shuffle: Bool = false) async {
        if !hasOtherOutput, let saved = musicDownloads?.collection(for: source), musicDownloads?.complete(saved) == true {
            let key = trackId.flatMap { id in saved.songs.first(where: { $0.id == id })?.key }
            if trackId == nil || key != nil { await playDownloaded(saved, startingKey: key, shuffled: shuffle); return }
        }
        let token = UUID(); selectionToken = token; selectingTrackID = trackId
        let started = ProcessInfo.processInfo.systemUptime
        PlaybackDiagnostics.event("selection-start")
        defer {
            if selectionToken == token { selectingTrackID = nil }
            PlaybackDiagnostics.event("selection-command-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000))")
        }
        await send("play", source: source, trackId: trackId, shuffle: shuffle, selection: token)
    }
    func isCurrentSource(_ source: LibrarySource) -> Bool {
        if let queue = downloadedQueue { return queue.source == source }
        return state?.currentTrackId != nil && state?.context?.matches(source) == true
    }
    private var pendingSourceAction: LibrarySource?
    private var sourceActionToken = UUID()
    func isSourceActionPending(_ source: LibrarySource) -> Bool { pendingSourceAction == source }
    func sourceShowsPause(_ source: LibrarySource) -> Bool { isCurrentSource(source) && showsPauseControl }
    func sourceShowsShuffle(_ source: LibrarySource) -> Bool { isCurrentSource(source) && shuffleEnabled }
    func toggleSource(_ source: LibrarySource) async {
        guard !isSourceActionPending(source) else { return }
        let token = UUID(); sourceActionToken = token; pendingSourceAction = source
        defer { if sourceActionToken == token { pendingSourceAction = nil } }
        if isCurrentSource(source) {
            if showsPauseControl { await send("pause") }
            else {
                selectionToken = token; selectingTrackID = nil
                await send("resume", selection: token, expectedSource: source)
            }
        }
        else { await play(source: source) }
    }
    func shuffleSource(_ source: LibrarySource) async {
        guard !isSourceActionPending(source) else { return }
        let token = UUID(); sourceActionToken = token; pendingSourceAction = source
        defer { if sourceActionToken == token { pendingSourceAction = nil } }
        if sourceShowsShuffle(source) {
            // Resume a paused shuffled collection without losing its place.
            // While playing, a second tap restores the remaining queue order.
            selectionToken = token; selectingTrackID = nil
            await send(showsPauseControl ? "shuffle" : "resume", selection: token, expectedSource: source)
        } else {
            // A collection-level Shuffle starts the complete source, including
            // when that collection was already selected but paused or unshuffled.
            await play(source: source, shuffle: true)
        }
    }
    func beginAudiobookPreparationPriority() -> UUID { beginPlaybackPriority(retainingActiveDownload: false) }
    func endAudiobookPreparationPriority(_ token: UUID) { endUncommittedPlaybackPriority(token) }
    func prioritizeHomeScreenResume(_ resume: @MainActor () async -> Bool) async -> Bool {
        let priority = beginPlaybackPriority(retainingActiveDownload: false)
        defer { endUncommittedPlaybackPriority(priority) }
        return await resume()
    }
    /// Home Screen Resume selects the existing music queue, never the last
    /// audiobook. Readable owned music starts locally; other sessions require
    /// fresh ownership before stopping a local book.
    func resumeMusicFromQuickAction() async -> Bool {
        if downloadedQueue != nil { await downloadedControl("resume"); return isPlaying || busy }
        let session = sessionGeneration
        let cached = cachedCurrentFile(forExplicitMusic: true) != nil
        let priority = beginPlaybackPriority(retainingActiveDownload: cached)
        defer { endUncommittedPlaybackPriority(priority) }
        do {
            if cached {
                await send("resume")
            } else {
                let fresh = try await withPlaybackPriority(priority) { try await self.api.state() }
                guard session == sessionGeneration, !Task.isCancelled else { return false }
                guard fresh.currentTrackId != nil else {
                    message = "Choose some music to start your listening queue."
                    return false
                }
                await send(fresh.ownerDeviceId != nil && fresh.ownerDeviceId != deviceId ? "takeover" : "resume")
            }
            guard session == sessionGeneration, !Task.isCancelled, ownsOutput, let target = desiredKey else { return false }
            while session == sessionGeneration, desiredKey == target, ownsOutput, !Task.isCancelled {
                if playbackProgressConfirmed { return true }
                if playbackFailed || state?.playing != true { return false }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch { message = error.localizedDescription }
        return false
    }
    func cycleRepeat() async {
        let next = repeatMode == "off" ? "all" : repeatMode == "all" ? "one" : "off"
        await send("repeat", mode: next)
    }
    func send(_ action: String, ids: [Int]? = nil, seek: Double? = nil, automatic: Bool = false,
              source: LibrarySource? = nil, trackId: Int? = nil, shuffle: Bool? = nil, mode: String? = nil, index: Int? = nil, from: Int? = nil, to: Int? = nil, revision: Int? = nil, selection: UUID? = nil, expectedSource: LibrarySource? = nil, routeLoss: RouteLossPause? = nil) async {
        cancelFastForward()
        adoptSoundTransitionIfNeeded(); cancelSoundTransition()
        if downloadedQueue != nil {
            if action == "play" { leaveDownloadedPlayback(retainInstalled: true) }
            else { await downloadedControl(action, seek: seek, automatic: automatic, shuffle: shuffle, mode: mode, index: index, from: from, to: to); return }
        }
        defer { persistMusicCheckpoint(force: true) }
        let requestAuthorization = authorizationRevision
        let seekIdentity = action == "seek" ? state.map(PlaybackIdentity.init) : nil
        let seekSession = sessionGeneration
        let awaitedOwnershipTransfer = action == "seek" ? inFlightOwnershipTransfer : nil
        var seekUserIntent: UUID?
        func seekStillMatches(_ state: PlaybackState?) -> Bool {
            guard action == "seek" else { return true }
            guard seekUserIntent == nil || seekUserIntent == explicitPlaybackIntent,
                  let seekIdentity, let state, seekSession == sessionGeneration else { return false }
            let current = PlaybackIdentity(state)
            if current == seekIdentity { return true }
            guard let expected = awaitedOwnershipTransfer, let receipt = completedOwnershipTransfer else { return false }
            return receipt.operation == expected && receipt.session == seekSession && receipt.before == seekIdentity &&
                receipt.after == current && current.track == seekIdentity.track && current.play == seekIdentity.play
        }
        commandSequence += 1
        let operation = commandSequence
        var routeRevision = routeLoss?.controlRevision
        var localStart: UUID?
        var startTicket: UUID?
        var priorityToken: UUID?
        defer { endUncommittedPlaybackPriority(priorityToken) }
        func trace(_ value: String) { PlaybackDiagnostics.event("\(value) op=\(operation)") }
        func requestIsCurrent() -> Bool {
            (selection == nil || selection == selectionToken) && seekStillMatches(state) &&
                (startTicket == nil || startTicket == startAdmission) &&
                (localStart.map { pendingLocalStarts.contains($0) } ?? true)
        }
        func routePauseIsCurrent(_ fresh: PlaybackState? = nil) -> Bool {
            guard let routeLoss else { return true }
            return action == "pause" && automatic && sessionGeneration == routeLoss.session &&
                controlRevision == routeRevision && explicitPlaybackIntent == routeLoss.userIntent &&
                ownsOutput && permission.enabled && !externalOutput &&
                routeLoss.matches(state) && (fresh.map { routeLoss.matches($0) } ?? true)
        }
        guard requestIsCurrent(), routePauseIsCurrent(), !Task.isCancelled else { return }
        let explicitPlayback = !automatic && ["play", "resume", "takeover", "next", "previous", "queue_jump"].contains(action)
        let userPlaybackRequest = explicitPlayback || (!automatic && ["seek", "pause"].contains(action))
        if userPlaybackRequest {
            onUserPlaybackIntent?()
            explicitPlaybackIntent = UUID(); routeCancelledStartIntent = nil
            if action == "seek" { seekUserIntent = explicitPlaybackIntent }
            pendingUserPlaybackRequests += 1
        }
        defer { if userPlaybackRequest { pendingUserPlaybackRequests -= 1 } }
        let navigation = !automatic && ["next", "previous"].contains(action)
        if navigation && (navigationPending || endedInFlight) {
            trace("navigation-coalesced")
            return
        }
        // Repeated Play here taps must not form an unordered50ms polling
        // backlog. A newer accepted start retires older UNSENT starts. A POST
        // already on the wire still drains its immutable receipt below.
        if explicitPlayback {
            let ticket = UUID(); startAdmission = ticket; startTicket = ticket
        } else if action == "pause" { startAdmission = UUID() }
        // Begin the replacement before the music/book handoff releases an older
        // token, so no supporting request can slip through that boundary.
        if explicitPlayback || (!automatic && action == "seek") {
            priorityToken = beginPlaybackPriority(retainingActiveDownload:
                (navigation && action == "next" && cachedSuccessor(automatic: false) != nil) ||
                (action == "resume" && cachedCurrentFile(forExplicitMusic: true) != nil) ||
                (action == "play" && hasCachedSelection(ids: ids, source: source, trackId: trackId)))
        }
        if explicitPlayback || (!automatic && action == "seek") {
            onExplicitMusic?(); externalOutput = false
            let commands = systemSession.commands
            commands.nextTrackCommand.isEnabled = true; commands.previousTrackCommand.isEnabled = true
            commands.skipBackwardCommand.isEnabled = false; commands.skipForwardCommand.isEnabled = false
            commands.changePlaybackRateCommand.isEnabled = false
        }
        if explicitPlayback {
            // Ownership can change while any start waits behind a command or
            // state read. Use the same classification as activation, never the
            // cached owner, to fence every possible local start before waiting.
            let token = UUID(); localStart = token; pendingLocalStarts.insert(token)
        }
        defer { if let localStart { pendingLocalStarts.remove(localStart) } }
        let tapTrack = state?.currentTrackId
        let tapPlay = state?.playId
        let navigationRevision = controlRevision
        if navigation {
            navigationPending = true; navigationStarted = ProcessInfo.processInfo.systemUptime
            trace(action == "next" ? "navigation-next-start" : "navigation-previous-start")
        }
        let commandStarted = ProcessInfo.processInfo.systemUptime
        defer { trace("command-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - commandStarted) * 1000))") }
        if action == "resume", !automatic {
            let reason = permission.authorizationRevoked ? "authentication" :
                (!ownsOutput ? "authorization" : (permission.reconciling || cachedReconcileRequired ? "conflict" : "none"))
            trace("cached-resume stage=local-check cached=\(cachedCurrentFile() != nil) granted=\(ownsOutput) pending=\(cachedTransitions.count) reason=\(reason)")
        }
        let requestGeneration = sessionGeneration
        if action == "play", !automatic,
           await startCachedSelection(ids: ids, source: source, trackId: trackId, shuffle: shuffle ?? false,
                                      selection: selection, localStart: localStart, priority: priorityToken,
                                      session: requestGeneration) { return }
        // Already downloaded audio belongs to this signed-in local session.
        // Explicit Pause/Resume must not need a route probe, token refresh or GET.
        // Explicit music intent has already released audiobook output above.
        // Reuse its retained music files and queue; ownership, confirmed account
        // denials, conflicts and unknown files still use the existing fences.
        if !automatic, ["pause", "resume"].contains(action),
           (!commandMutationInFlight || cachedMutationDependency != nil), !pendingPause, !permission.reconciling, !cachedReconcileRequired,
           expectedSource.map({ state?.context?.matches($0) == true }) ?? true,
           let file = cachedCurrentFile(), let before = state, let cachedID = before.currentTrackId {
            selectionToken = selection ?? UUID(); selectingTrackID = nil
            pendingLocalStarts = localStart.map { Set([$0]) } ?? []
            let intent = explicitPlaybackIntent
            let original = player.currentItem
            controlRevision += 1
            let revision = controlRevision
            if action == "resume" {
                guard await withPlaybackPriority(priorityToken, operation: {
                    await self.activateExplicitSession(generation: requestGeneration, revision: revision)
                }) else { return }
                guard requestGeneration == sessionGeneration, revision == controlRevision,
                      intent == explicitPlaybackIntent, requestIsCurrent(), !pendingPause,
                      cachedCurrentFile() == file, player.currentItem === original,
                      state.map(PlaybackIdentity.init) == PlaybackIdentity(before),
                      state?.queueRevision == before.queueRevision, state?.intent == before.intent,
                      state?.seekIntent == before.seekIntent,
                      !Task.isCancelled else { return }
            } else {
                cancelRecovery(); cancelPreparation(); prepareTask = nil
                pauseMusicOutput(); player.currentItem?.cancelPendingSeeks()
                busy = false; preparationSeeking = false
                permission.userPause(); finishNavigation()
                endPlaybackPriority()
            }
            retireCachedControl()
            let control = CachedControl(state: before, playing: action == "resume")
            cachedControl = control; offlinePausePending = false
            state = before.withLocalPlayback(playing: control.playing)
            message = nil
            if control.playing {
                let key = "\(cachedID):\(before.ownerEpoch):\(before.playId)"
                updatePlaybackTimeline()
                let target = max(0, resumeCheckpoint ?? seekCheckpoint?.target ?? position)
                // A new explicit tap owns recovery too. An old seek or route
                // deadline must never replace/fail its ready cached item later.
                cancelRecovery(); cancelPreparation(); prepareTask = nil
                let installed = loadedKey == key && original?.status == .readyToPlay && player.status == .readyToPlay &&
                    (original?.asset as? AVURLAsset)?.url == file && !preparationSeeking && !playbackFailed
                if !installed {
                    let preparation = preparationGeneration
                    preparationBackgroundTask = backgroundTasks.begin("Resume cached song") { [weak self] in
                        guard let self, self.preparationGeneration == preparation else { return }
                        self.failPreparation()
                    }
                    defer { if preparationGeneration == preparation { finishPreparationBackgroundTask() } }
                    if player.status == .failed { resetPlayerEngine() }
                    let item = makePlayerItem(file)
                    pauseMusicOutput(); player.removeAllItems(); queuedTracks = [ObjectIdentifier(item): cachedID]
                    player.insert(item, after: nil); queuedEpoch = before.ownerEpoch
                    desiredKey = key; loadedKey = key
                    loadedProfile = (mediaWindow[cachedID] ?? cache.completedMedia(cachedID))?.profile ?? loadedProfile
                    seekIntent = before.seekIntent; busy = true; preparationSeeking = true
                    protectInstalledCache(); updateReceiverMetadata()
                    do { try await readyAndSeek(item, position: target) }
                    catch {
                        guard sessionGeneration == requestGeneration, revision == controlRevision,
                              preparationGeneration == preparation, player.currentItem === item,
                              !RequestCancellation.matches(error), !Task.isCancelled else { return }
                        retireCachedControl(); busy = false; preparationSeeking = false; playbackFailed = true
                        message = "This song could not be prepared. Tap Retry or choose another song."
                        return
                    }
                    guard requestGeneration == sessionGeneration, revision == controlRevision,
                          intent == explicitPlaybackIntent, requestIsCurrent(), !pendingPause,
                          preparationGeneration == preparation, player.currentItem === item, !Task.isCancelled else { return }
                    busy = false; preparationSeeking = false; playbackFailed = false
                    resumeCheckpoint = nil; seekCheckpoint = nil
                }
                resetProgressClock(); progressVerifiedKey = nil
                player.play(); handPlaybackPriorityToMedia(priorityToken)
            }
            publishNowPlaying()
            trace("cached-resume local playing=\(control.playing) cached=true")
            synchronizeCachedControl()
            return
        }
        if action == "resume", !permission.authorizationRevoked, !commandInFlight, ownsOutput, state?.playing == true,
           cachedTransitions.isEmpty, cachedSyncTask == nil, !cachedReconcileRequired,
           loadedKey != nil, loadedKey != completedKey, playbackFailed || player.currentItem?.status == .failed {
            retry(); return
        }
        if action == "pause" {
            endPlaybackPriority()
            selectionToken = UUID(); selectingTrackID = nil
            cancelRecovery(); pauseMusicOutput(); permission.userPause(); finishNavigation(); controlRevision += 1
            routeRevision = controlRevision
            publishNowPlaying()
            if commandInFlight, routeLoss == nil { pendingPause = true; return }
        } else if explicitPlayback || (!automatic && action == "seek") {
            cancelRecovery()
        }
        var activatedForNavigation = false
        if navigation, action == "next", !commandInFlight || cachedMutationDependency != nil {
            // An interruption-ended notification can be lost while suspended.
            // Reactivate on this explicit intent before checking cached playback;
            // otherwise a verified local successor unnecessarily waits for POST.
            if ownsOutput, state?.playing == true, !offlinePausePending, !permission.reconciling,
               !permission.allowsPlayback(ownsOutput:true,serverPlaying:true,mediaReady:true) {
                guard await withPlaybackPriority(priorityToken, operation: { await self.activateExplicitSession(generation:requestGeneration,revision:navigationRevision) }) else { finishNavigation(); return }
                activatedForNavigation = true
            }
            guard requestGeneration == sessionGeneration, requestIsCurrent(), controlRevision == navigationRevision,
                  !pendingPause, !Task.isCancelled else { finishNavigation(); return }
            if state?.currentTrackId != tapTrack || state?.playId != tapPlay { finishNavigation(); return }
            if !commandInFlight || cachedMutationDependency != nil, advanceCachedSuccessor(automatic:false) {
                controlRevision += 1; navigationTarget = desiredKey
                handPlaybackPriorityToMedia(priorityToken)
                synchronizeCachedTransitions()
                return
            }
        }
        if navigation, action == "next" {
            cache.traceLookup(state?.upcomingTrackIds?.first.flatMap { cachedPlaybackMedia($0) }, purpose: "next-miss")
        }
        if let priorityToken, navigation, action == "next" {
            cache.prioritizePlaybackCommand(priorityToken, retainingActiveDownload: false)
        }
        if !cachedTransitions.isEmpty || cachedSyncTask != nil || cachedReconcileRequired {
            // A new explicit request can expedite canonical verification after
            // a cancelled handoff read. This never retries an ambiguous mutation
            // early or removes the ownership/account reconciliation barrier.
            if explicitPlayback, cachedReconcileRequired { cachedSyncAfter = 0 }
            synchronizeCachedTransitions()
            let syncStarted = ProcessInfo.processInfo.systemUptime
            trace("navigation-sync-start pending=\(cachedTransitions.count)")
            var replenishedConfirmedRevision: Int?
            var requestedSuccessorTask: Task<Void, Never>?
            var requestedSuccessorFinished = true
            defer {
                requestedSuccessorTask?.cancel()
                if let priorityToken { cache.cancelRequestedPlayback(priorityToken) }
            }
            while cachedSyncTask != nil {
                guard requestGeneration == sessionGeneration, requestIsCurrent(), routePauseIsCurrent(), !Task.isCancelled else { return }
                if navigation, controlRevision != navigationRevision { finishNavigation(); return }
                if navigation, action == "next", let priorityToken, requestedSuccessorFinished,
                   let confirmed = cachedConfirmedRevision, replenishedConfirmedRevision != confirmed {
                    replenishedConfirmedRevision = confirmed; requestedSuccessorFinished = false
                    requestedSuccessorTask = Task { [weak self] in
                        defer { requestedSuccessorFinished = true }
                        await self?.replenishRequestedSuccessor(priority: priorityToken, session: requestGeneration, revision: navigationRevision)
                    }
                }
                // One acknowledged transition can authorize a refreshed cache window.
                // A manual skip need not wait for every later acknowledgement if its
                // exact successor is now verified locally and the journal has room.
                if navigation, action == "next", !commandInFlight || cachedMutationDependency != nil, advanceCachedSuccessor(automatic: false) {
                    controlRevision += 1; navigationTarget = desiredKey
                    handPlaybackPriorityToMedia(priorityToken)
                    trace("navigation-sync-finish ms=\(Int((ProcessInfo.processInfo.systemUptime-syncStarted)*1000)) cached=true")
                    return
                }
                do { try await Task.sleep(for: .milliseconds(25)) } catch { finishNavigation(); return }
                guard requestGeneration == sessionGeneration else { return }
                if navigation, controlRevision != navigationRevision { finishNavigation(); return }
            }
            trace("navigation-sync-finish ms=\(Int((ProcessInfo.processInfo.systemUptime-syncStarted)*1000)) cached=false")
            guard requestGeneration == sessionGeneration, requestIsCurrent(), routePauseIsCurrent() else { return }
            if !cachedTransitions.isEmpty || cachedReconcileRequired {
                if action == "pause", routeLoss == nil { offlinePausePending = true }
                message = action == "pause" ? nil : permission.reconciling
                    ? "Playback paused while checking the queue. This control needs a connection."
                    : "Playing downloaded music. This control needs a connection."
                finishNavigation(); return
            }
        }
        if navigation, controlRevision != navigationRevision { finishNavigation(); return }
        while commandInFlight {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard requestGeneration == sessionGeneration, requestIsCurrent(), routePauseIsCurrent() else { return }
            if navigation, controlRevision != navigationRevision { finishNavigation(); return }
        }
        guard requestGeneration == sessionGeneration, requestIsCurrent(), routePauseIsCurrent(), !Task.isCancelled else { return }
        if automatic, action == "next", state?.currentTrackId != tapTrack || state?.playId != tapPlay { return }
        trace("command-queue-ready ms=\(Int((ProcessInfo.processInfo.systemUptime - commandStarted) * 1000))")
        let action = action == "resume" && loadedKey != nil && completedKey == loadedKey ? "next" : action
        if action == "pause" { pauseMusicOutput(); permission.userPause() }
        let endedTrack = state?.currentTrackId
        let endedPlay = state?.playId
        controlRevision += 1
        routeRevision = controlRevision
        let commandRevision = controlRevision
        commandInFlight = true
        if action == "takeover" { inFlightOwnershipTransfer = operation }
        defer {
            if requestGeneration == sessionGeneration { commandMutationInFlight = false; inFlightMutation = nil }
            if inFlightOwnershipTransfer == operation { inFlightOwnershipTransfer = nil }
            commandInFlight = false
            if pendingPause {
                pendingPause = false
                Task { [weak self] in
                    guard let self, self.sessionGeneration == requestGeneration else { return }
                    await self.send("pause")
                }
            }
            if liveUpdatePending { Task { [weak self] in await self?.reconcile(report: false) } }
        }
        let generation = sessionGeneration
        do {
            let fresh: PlaybackState
            if navigation || action == "takeover", let known = state {
                // Next/Previous and explicit takeover carry revision fences.
                // The server validates these atomically; a preliminary GET can
                // block a safe command behind a stalled foreground state read.
                // Rejected Next can rebase once only after a full state read
                // proves playback and its entire known prefix unchanged.
                // Play here must not wait for a redundant preliminary state GET.
                fresh = known
                trace("command-state-local")
            } else {
                trace("command-state-start")
                fresh = try await withPlaybackPriority(priorityToken) { try await self.api.state() }
                trace("command-state-ready")
            }
            guard generation == sessionGeneration, commandRevision == controlRevision, requestIsCurrent(), seekStillMatches(fresh), routePauseIsCurrent(fresh), !Task.isCancelled else { return }
            mergeState(fresh)
            if let expectedSource, state?.context?.matches(expectedSource) != true {
                // A previously sent selection may already have committed. Do
                // not apply this collection's Resume/Shuffle to that new queue,
                // or silently restart/rebuild the requested old collection.
                await apply(fresh)
                guard generation == sessionGeneration, requestIsCurrent(), !Task.isCancelled else { return }
                message = "Playback changed. Choose Play on this collection again."
                finishNavigation(); return
            }
            if navigation && (state?.currentTrackId != tapTrack || state?.playId != tapPlay) {
                finishNavigation(); await apply(fresh); return
            }
            if automatic && (state?.currentTrackId != endedTrack || state?.playId != endedPlay || !ownsOutput) { await apply(fresh); return }
            if explicitPlayback && (!needsTakeover || action == "takeover") {
                if !activatedForNavigation || permission.needsUserResume || permission.interrupted || permission.reconciling {
                    guard await withPlaybackPriority(priorityToken, operation: { await self.activateExplicitSession(generation:requestGeneration,revision:commandRevision) }) else { finishNavigation(); return }
                }
                guard requestGeneration == sessionGeneration, controlRevision == commandRevision,
                      requestIsCurrent(), !pendingPause, !Task.isCancelled else { finishNavigation(); return }
                if navigation && (state?.currentTrackId != tapTrack || state?.playId != tapPlay) { finishNavigation(); return }
                // Cache readiness can change while an older control/activation
                // completes. Recheck the exact authorized successor before POST.
                if navigation, action == "next", advanceCachedSuccessor(automatic:false) {
                    navigationTarget = desiredKey; handPlaybackPriorityToMedia(priorityToken)
                    synchronizeCachedTransitions(); return
                }
                // AVPlayer cannot recover a failed item by calling play() on it again.
                if !busy && desiredKey != nil && loadedKey == nil {
                    cancelPreparation(); prepareTask = nil
                    desiredKey = nil; loadedKey = nil; retryPreparation = true
                }
            }
            var command = PlaybackCommand(action: action, deviceId: deviceId)
            guard expectedSource.map({ state?.context?.matches($0) == true }) ?? true else {
                message = "Playback changed. Choose Play on this collection again."
                finishNavigation(); return
            }
            command.takeoverIfInactive = !automatic && ["play", "resume"].contains(action)
            command.deviceName = UIDevice.current.model
            command.expectedRevision = revision ?? state?.queueRevision; command.ownerEpoch = state?.ownerEpoch
            if routeLoss != nil { command.automatic = true }
            command.mode = mode; command.index = index; command.from = from; command.to = to
            command.source = source; command.trackId = trackId; command.shuffle = shuffle
            command.ids = ids; command.position = seek; command.expectedCurrent = state?.currentTrackId
            if action == "next" {
                command.transitionId = automatic ? (endedTransitionID ?? UUID().uuidString.lowercased()) : UUID().uuidString.lowercased()
                command.expectedNext = state?.upcomingTrackIds?.first; command.automatic = automatic
                if automatic && !ownsOutput { return }
            }
            trace("command-send")
            guard commandRevision == controlRevision, requestIsCurrent(), routePauseIsCurrent(), !Task.isCancelled else { return }
            commandMutationInFlight = true
            let mutation = UUID()
            inFlightMutation = (mutation, fresh); lastMutationResult = nil
            let update: PlaybackState
            do {
                update = try await withPlaybackPriority(priorityToken) { try await self.api.command(command) }
            } catch APIError.rejected(let status, let code, _) where status == 409 && code == "playback_changed" && action == "next" {
                trace("command-conflict-refresh revision=\(fresh.queueRevision)")
                // A 409 confirms rejection. Never replay a timeout or lost ACK.
                // Keep the mutation barrier while refreshing; local playback
                // continues and a newer tap/Pause cancels this recovery.
                let refreshed = try await withPlaybackPriority(priorityToken) { try await self.api.state() }
                guard generation == sessionGeneration, requestAuthorization == authorizationRevision,
                      commandRevision == controlRevision, requestIsCurrent(), routePauseIsCurrent(),
                      !pendingPause, !permission.authorizationRevoked, !externalOutput,
                      cachedTransitions.isEmpty, cachedMutationDependency == nil,
                      !Task.isCancelled else { return }
                guard let rebased = command.rebasingRejectedNext(from: fresh, to: refreshed) else {
                    await apply(refreshed)
                    guard generation == sessionGeneration, commandRevision == controlRevision,
                          requestIsCurrent(), !Task.isCancelled else { return }
                    message = "Playback changed. Tap Next again if you still want to skip."
                    finishNavigation(); return
                }
                trace("command-conflict-retry revision=\(refreshed.queueRevision)")
                // Retain the original transition ID and permit just one POST.
                // A second rejection returns through the normal recovery path.
                inFlightMutation = (mutation, refreshed)
                update = try await withPlaybackPriority(priorityToken) { try await self.api.command(rebased) }
            }
            trace("command-ack")
            if generation == sessionGeneration, requestAuthorization == authorizationRevision {
                lastMutationResult = (mutation, update)
                if cachedMutationDependency?.operation == mutation { rebindUnsentCachedSelection(after: update) }
            }
            if generation == sessionGeneration, requestAuthorization == authorizationRevision {
                permission.confirmAuthorization()
                cache.confirmPersistedPlayback()
            }
            if action == "takeover", generation == sessionGeneration, update.ownerDeviceId == deviceId,
               update.currentTrackId == fresh.currentTrackId, update.playId == fresh.playId, update.ownerEpoch > fresh.ownerEpoch {
                completedOwnershipTransfer = OwnershipTransfer(operation: operation, session: generation,
                    before: PlaybackIdentity(fresh), after: PlaybackIdentity(update))
            }
            if generation == sessionGeneration, localStart != nil, !requestIsCurrent(),
               routeCancelledStartIntent == explicitPlaybackIntent,
               !externalOutput, permission.needsUserResume, !update.partial,
               update.ownerDeviceId == deviceId, update.intent > fresh.intent,
               state?.ownerDeviceId == fresh.ownerDeviceId, state?.ownerEpoch == fresh.ownerEpoch,
               state?.intent == fresh.intent, state?.queueRevision == fresh.queueRevision {
                // The mutation committed before route loss. Consume its known
                // server intent, without applying playback or clearing Pause.
                // A later poll of the same receipt is not a new Resume intent.
                // New explicit requests, ownership changes and Stop invalidate
                // this metadata-only acknowledgement just like the audio path.
                mergeState(update)
                routeCancelledStartIntent = nil
            }
            guard generation == sessionGeneration, commandRevision == controlRevision,
                  requestIsCurrent(), routePauseIsCurrent(), !Task.isCancelled else { return }
            message = permission.authorizationRevoked ? Self.accountAccessMessage : nil
            connectionFailures = 0; connectionInterrupted = false
            await apply(update)
            handPlaybackPriorityToMedia(priorityToken)
            if navigation {
                if ownsOutput, state?.playing == true, !pendingPause { navigationTarget = desiredKey }
                else { finishNavigation() }
            }
            if action == "resume", playbackFailed, loadedKey != nil { recoverServerRoute() }
            if action == "seek", let seek, playbackFailed, loadedKey != nil {
                resumeCheckpoint = max(0, seek); recoveryUsed = false; recoverServerRoute()
            }
        } catch {
            guard generation == sessionGeneration else { return }
            if handlePlaybackAccessFailure(error) { return }
            guard commandRevision == controlRevision, requestIsCurrent(), routePauseIsCurrent() else { return }
            finishNavigation()
            guard !Task.isCancelled, !RequestCancellation.matches(error) else { return }
            if case APIError.rejected(let status, let code, _) = error, status == 409, code == "playback_changed" {
                message = "Playback changed. Tap the control again to try."
            } else { message = error.localizedDescription }
            trace("command-failed \(DiagnosticError.fields(error))")
            liveUpdatePending = true
        }
    }
    private func activateExplicitSession(generation: UUID, revision: Int) async -> Bool {
        // A quick stop/restart must await the prior session's deactivation.
        await deactivationTask?.value
        guard generation == sessionGeneration, revision == controlRevision, !pendingPause, !Task.isCancelled else { return false }
        do {
            try await audioSession.activate()
            guard generation == sessionGeneration, revision == controlRevision, !pendingPause, !Task.isCancelled else { return false }
            outputSelectionChanged(trigger:"session-activated")
            permission.userPlayAfterSessionActivation(); recoveryUsed = false; resetProgressClock()
            return true
        } catch {
            guard generation == sessionGeneration, revision == controlRevision, !RequestCancellation.matches(error), !Task.isCancelled else { return false }
            pauseMusicOutput(); permission.userPause()
            message = "Audio output is unavailable. Tap Play to try again."
            return false
        }
    }
    func retry() {
        if downloadedQueue != nil {
            let session = sessionGeneration, revision = controlRevision, queueID = downloadedQueue?.id
            Task {
                guard sessionGeneration == session, controlRevision == revision, downloadedQueue?.id == queueID, !Task.isCancelled else { return }
                await downloadedControl("resume")
            }
            return
        }
        guard !recovering else { return }
        onUserPlaybackIntent?()
        explicitPlaybackIntent = UUID(); routeCancelledStartIntent = nil
        let generation = sessionGeneration, revision = controlRevision, token = UUID()
        pendingLocalStarts.insert(token)
        let priority = beginPlaybackPriority(retainingActiveDownload: false)
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingLocalStarts.remove(token)
                self.endUncommittedPlaybackPriority(priority)
            }
            @MainActor func isCurrent() -> Bool {
                self.sessionGeneration == generation && self.controlRevision == revision &&
                    self.pendingLocalStarts.contains(token) && !Task.isCancelled
            }
            // The tap precedes task scheduling. An intervening route loss must
            // cancel even a fallback Resume that has not entered send yet.
            guard isCurrent() else { return }
            if self.permission.authorizationRevoked { await self.send("resume"); return }
            if !self.cachedTransitions.isEmpty || self.cachedSyncTask != nil || self.cachedReconcileRequired {
                await self.send("resume"); return
            }
            if self.ownsOutput, self.state?.playing == true, self.loadedKey != nil, self.loadedKey != self.completedKey {
                do {
                    try await self.withPlaybackPriority(priority) { try await self.audioSession.activate() }
                    guard isCurrent() else { return }
                    if !self.cachedTransitions.isEmpty || self.cachedSyncTask != nil || self.cachedReconcileRequired {
                        await self.send("resume"); return
                    }
                    self.permission.userPlayAfterSessionActivation()
                    self.recoveryUsed = false; self.playbackFailed = false; self.recoverServerRoute()
                    if self.recovering { self.handPlaybackPriorityToMedia(priority) }
                } catch {
                    guard isCurrent(), !RequestCancellation.matches(error) else { return }
                    self.message = "Audio output is unavailable. Tap Play to try again."
                }
            } else { self.retryPreparation = true; await self.send("resume") }
        }
    }
    /// Every server state merge must preserve the same witnessed queue window,
    /// or revoke it when the owner, revision or ordered successors no longer match.
    /// If a heartbeat returns full state, it may carry only the normal three
    /// successors; current servers generally return compact heartbeat replies.
    private func mergeState(_ update: PlaybackState) {
        adoptSoundTransitionIfNeeded()
        let previousEpoch = state?.ownerEpoch
        let previousIdentity = state.map(PlaybackIdentity.init)
        state = PlaybackState.merging(update, into: state)
        sleepTimer.validate(state: state, localDevice: deviceId)
        if !ownsOutput { restoredCacheEligibility = false }
        if !ownsOutput || state?.currentTrackId == nil ||
            (previousIdentity != nil && state.map(PlaybackIdentity.init) != previousIdentity) {
            invalidateMusicCheckpoint()
        }
        if !ownsOutput || (previousEpoch != nil && previousEpoch != state?.ownerEpoch) {
            // The cache worker intentionally survives parent-task cancellation
            // for useful same-owner skips; changed authorization must revoke it
            // explicitly, including music polling while a book owns the output.
            cache.revokePrefetchAuthorization()
            if playbackPriority?.target != nil { endPlaybackPriority() }
        }
        if let current = state, let window = authorizedQueue {
            if let extended = window.expanding(current) { state = extended }
            else { authorizedQueue = nil }
        }
        if let control = cachedControl, let current = state, control.matches(current) {
            state = current.withLocalPlayback(playing: control.playing)
        } else if cachedControl != nil { retireCachedControl() }
    }
    private func apply(_ update: PlaybackState) async {
        if downloadedQueue != nil { state = update; return }
        let generation = sessionGeneration
        let revision = controlRevision
        let previous = state
        mergeState(update)
        if let hold = fastForwardHold, !fastForwardMatches(hold) { cancelFastForward() }
        guard let metadataState = state else { return }
        onPlaybackState?(metadataState)
        // Music polling still observes ownership, but must not clear a book's
        // Lock Screen metadata or replace its system controls while suspended.
        if externalOutput { pauseMusicOutput(); return }
        let incomingKey = metadataState.currentTrackId.map { "\($0):\(metadataState.ownerEpoch):\(metadataState.playId)" }
        if let target = playbackPriority?.target, target != incomingKey { endPlaybackPriority() }
        // Acquire protection while the old audio is still running, before pausing
        // or removing its item. Starting it inside the asynchronous prepare task
        // leaves a suspension window for lock-screen skips.
        if ownsOutput, incomingKey != nil, incomingKey != desiredKey {
            cancelPreparation()
            preparationGeneration = UUID()
            let token = preparationGeneration
            if permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: metadataState.playing, mediaReady: true) {
                preparationBackgroundTask = backgroundTasks.begin("Prepare current song") { [weak self] in
                    guard let self, self.preparationGeneration == token else { return }
                    PlaybackDiagnostics.event("preparation-expired")
                    self.failPreparation()
                }
                PlaybackDiagnostics.event("preparation-protection granted=\(preparationBackgroundTask != .invalid)")
            }
        }
        // Fence audio immediately, before any metadata/artwork await can yield.
        if !ownsOutput || !metadataState.playing || (loadedKey != nil && incomingKey != loadedKey) {
            let unchangedPausedSeek = !metadataState.playing && previous?.playing == false &&
                previous?.intent == metadataState.intent && incomingKey == loadedKey &&
                seekCheckpoint?.identity == PlaybackIdentity(metadataState)
            if !unchangedPausedSeek { cancelRecovery() }
            if retainsPausedFastForward { player.pause() } else { pauseMusicOutput() }
            if !ownsOutput { cancelPreparation() }
        }
        if previous?.upcomingTrackIds != metadataState.upcomingTrackIds {
            // A remote queue edit must not wait for an obsolete read-ahead download.
            aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil
        }
        // If a mutation's ACK was lost, the first newer canonical state may
        // confirm that cancelled start; it is not proof of a new user request.
        // Consume it without replaying the command or turning polling into Play.
        let consumesCancelledStart = routeCancelledStartIntent == explicitPlaybackIntent && ownsOutput &&
            (previous.map { metadataState.intent > $0.intent } ?? false)
        if consumesCancelledStart { routeCancelledStartIntent = nil }
        if !consumesCancelledStart, permission.enabled, !permission.interrupted, !pendingPause, let previous,
           !previous.playing, metadataState.playing, metadataState.intent > previous.intent {
            permission.userPlay()
        }
        if metadataRequestedId != metadataState.currentTrackId || (metadataTask == nil && track?.id != metadataState.currentTrackId) {
            metadataRequestedId = metadataState.currentTrackId
            metadataTask?.cancel(); metadataTask = nil
            // Keep the visible player mounted while metadata is in flight. Clearing
            // track here removes the accessory and relays out the entire tab view.
            artworkTask?.cancel()
            if metadataState.currentTrackId == nil {
                track = nil; artwork = nil; receiverArtwork = nil; systemArtwork = nil
            }
            player.currentItem?.externalMetadata = []
            if let id = metadataState.currentTrackId {
                metadataTask?.cancel()
                metadataTask = Task { [weak self] in
                guard let self else { return }
                PlaybackDiagnostics.event("metadata-start")
                let metadata = try? await self.api.track(id)
                PlaybackDiagnostics.event("metadata-ready")
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                if self.state?.currentTrackId == id {
                    self.metadataTask = nil
                    guard let metadata else { return }
                    self.track = metadata
                    // Never label the previous song’s cover with the new title while its image loads.
                    self.artwork = nil; self.receiverArtwork = nil; self.systemArtwork = nil
                    self.artworkRevision += 1
                    self.refreshArtwork()
                }
                }
            }
        }
        guard generation == sessionGeneration, revision == controlRevision,
              let state = self.state else { return }
        if ownsOutput { remoteActivity.localPlaybackDidTakeOwnership() }
        Task { [weak self] in
            guard let self else { return }
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && self.sessionGeneration == generation && !self.externalOutput &&
                self.state?.ownerDeviceId == state.ownerDeviceId && self.state?.ownerEpoch == state.ownerEpoch
            }
            guard stillCurrent() else { return }
            if let update = self.updateLocalPresence { await update(self.api, state, self.ownsOutput) }
            else { await self.localPeer.update(api: self.api, state: state, ownsOutput: self.ownsOutput) }
            guard stillCurrent() else { return }
            await self.remoteActivity.update(state: self.state, track: self.track,
                                             destination: self.displayOutputName, ownsOutput: self.ownsOutput)
        }
        if hasOtherOutput { position = state.positionSeconds; duration = state.durationSeconds ?? 0 }
        guard ownsOutput, permission.enabled, !permission.authorizationRevoked, let id = state.currentTrackId else {
            cancelRecovery(); mediaWindow = [:]
            aheadTask?.cancel(); aheadTask = nil
            cancelPreparation(); prepareTask = nil; pauseMusicOutput(); player.removeAllItems(); queuedTracks = [:]
            protectInstalledCache()
            loadedKey = nil; desiredKey = nil; seekCheckpoint = nil; resumeCheckpoint = nil; busy = false
            systemSession.clear()
            nowPlayingGate = NowPlayingUpdateGate()
            return
        }
        let key = "\(id):\(state.ownerEpoch):\(state.playId)"
        if desiredKey != key {
            endedRetryAfter = nil
            cancelRecovery(); resumeCheckpoint = nil; seekCheckpoint = nil; playbackFailed = false; recoveryUsed = false; resetProgressClock()
        }
        if desiredKey != key, endedInFlight, profile == loadedProfile, queuedEpoch == state.ownerEpoch,
           let next = player.items().dropFirst().first, queuedTracks[ObjectIdentifier(next)] == id {
            // Only a confirmed server transition releases the prebuffered next item.
            if let old = player.currentItem { queuedTracks.removeValue(forKey: ObjectIdentifier(old)) }
            player.advanceToNextItem(); protectInstalledCache()
            desiredKey = key; loadedKey = key; seekIntent = state.seekIntent
            position = 0; duration = 0; resetProgressClock()
            busy = false; clearPreparationMessage(); updateReceiverMetadata()
            // A prebuffered item still needs asynchronous session activation.
            // Keep protection through that handoff just as for a newly prepared item.
            let token = preparationGeneration
            prepareTask = Task { [weak self] in
                guard let self else { return }
                defer { if self.preparationGeneration == token { self.finishPreparationBackgroundTask() } }
                do { try await self.waitForPreparedPlayback(key: key, token: token, started: ProcessInfo.processInfo.systemUptime, localItem: next) }
                catch {
                    guard !Task.isCancelled, self.preparationGeneration == token else { return }
                    self.failPreparation()
                }
            }
            PlaybackDiagnostics.event("track-transition confirmed")
        }
        if desiredKey != key {
            desiredKey = key; aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil
            cache.prioritizePlaybackStartup()
            if player.status == .failed || player.currentItem?.status == .unknown { resetPlayerEngine() }
            pauseMusicOutput(); player.removeAllItems(); queuedTracks = [:]; loadedKey = nil; busy = true
            protectInstalledCache()
            position = max(0, state.positionSeconds); duration = 0
            let preparationToken = preparationGeneration
            prepareTask = Task { [weak self] in await self?.prepare(key: key, id: id, epoch: state.ownerEpoch, token: preparationToken) }
        }
        let applyingSeek = loadedKey == key && seekIntent != state.seekIntent
        // Preparation owns the item's initial seek. Keep later intents pending
        // until it finishes so an older resume position cannot overwrite them.
        if applyingSeek {
            if preparationSeeking {
                resumeCheckpoint = max(0, state.seekTargetSeconds)
                position = resumeCheckpoint ?? position
            } else {
                cancelRecovery()
                seekIntent = state.seekIntent
                beginLoadedSeek(state: state, key: key)
            }
        }
        if !state.playing {
            if !applyingSeek, seekCheckpoint == nil { cancelRecovery() }
            if retainsPausedFastForward { player.pause() } else { pauseMusicOutput() }
            aheadTask?.cancel(); aheadTask = nil
        } else { playIfAllowed() }
        synchronizeQueuedItems()
        if loadedKey != nil, state.playing { startReadAhead() }
        publishNowPlaying()
    }
    private func beginLoadedSeek(state: PlaybackState, key: String) {
        guard let item = player.currentItem else { return }
        let target = max(0, state.seekTargetSeconds), token = UUID(), session = sessionGeneration
        latestSeekStartedAt = ProcessInfo.processInfo.systemUptime
        seekGeneration = token; pendingSeekRecovery = false
        resumeCheckpoint = target; position = target; progressVerifiedKey = nil; playbackFailed = false; recoveryUsed = false
        seekCheckpoint = SeekCheckpoint(key: key, identity: PlaybackIdentity(state), target: target, item: item,
            session: session, token: token, priority: playbackPriority?.token, started: ProcessInfo.processInfo.systemUptime)
        PlaybackDiagnostics.event("seek-start target=\(target) playing=\(state.playing)")
        seekTask = Task { [weak self] in
            guard let self else { return }
            let completed = await self.seekPlayer(self.player, target)
            guard !Task.isCancelled, self.seekGeneration == token, self.sessionGeneration == session,
                  self.loadedKey == key, self.player.currentItem === item,
                  self.seekCheckpoint?.token == token, self.state.map(PlaybackIdentity.init) == PlaybackIdentity(state) else { return }
            self.seekTask = nil
            let sample = self.player.currentTime().seconds
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - (self.seekCheckpoint?.started ?? ProcessInfo.processInfo.systemUptime))
            let landed = sample.isFinite && sample >= target - 0.25 && sample <= target + elapsed + 0.25
            self.seekCheckpoint?.completed = completed && landed
            self.seekCheckpoint?.started = ProcessInfo.processInfo.systemUptime
            PlaybackDiagnostics.event("seek-completed completed=\(completed) landed=\(landed) playing=\(self.state?.playing == true)")
            if completed && landed {
                self.seekCheckpoint?.baseline = max(target, sample)
                self.resetProgressClock()
                if self.state?.playing != true, let priority = self.seekCheckpoint?.priority { self.endPlaybackPriority(priority) }
                self.playIfAllowed()
            } else {
                self.playbackFailed = true
                if self.permission.allowsPlayback(ownsOutput: self.ownsOutput, serverPlaying: self.state?.playing == true, mediaReady: true) {
                    self.pendingSeekRecovery = true
                    self.recoveryUsed = false; self.recoverServerRoute()
                } else {
                    self.pendingSeekRecovery = false
                    if let priority = self.seekCheckpoint?.priority { self.endPlaybackPriority(priority) }
                    self.publishNowPlaying()
                }
            }
        }
    }

    private func finishRecoveryBackgroundTask() {
        if recoveryBackgroundTask != .invalid {
            backgroundTasks.end(recoveryBackgroundTask); recoveryBackgroundTask = .invalid
        }
    }
    private func finishPreparationBackgroundTask() {
        if preparationBackgroundTask != .invalid {
            backgroundTasks.end(preparationBackgroundTask); preparationBackgroundTask = .invalid
        }
    }
    private func cancelPreparation() {
        preparationGeneration = UUID()
        prepareTask?.cancel(); finishPreparationBackgroundTask()
    }
    private func failPreparation() {
        if let target = playbackPriority?.target, target == desiredKey { endPlaybackPriority() }
        cancelPreparation(); pauseMusicOutput(); player.currentItem?.cancelPendingSeeks()
        cache.playbackStarted()
        busy = false; preparationSeeking = false; playbackFailed = true
        finishNavigation()
        message = "This song could not be prepared. Tap Retry or choose another song."
    }
    private func cancelRecovery() {
        pendingSeekRecovery = false
        if seekTask != nil {
            seekGeneration = UUID(); seekTask?.cancel(); seekTask = nil
            player.currentItem?.cancelPendingSeeks()
            seekCheckpoint?.completed = false
            playbackFailed = true
        }
        recoveryRetryAfter = nil
        if recovering { PlaybackDiagnostics.event("recovery-cancelled"); playbackFailed = true; player.currentItem?.cancelPendingSeeks() }
        recoveryGeneration = UUID()
        routeRecoveryTask?.cancel(); routeRecoveryTask = nil
        recoveryDeadlineTask?.cancel(); recoveryDeadlineTask = nil
        finishRecoveryBackgroundTask()
        recovering = false; resetProgressClock()
    }
    private func failRecovery() {
        if let target = playbackPriority?.target, target == loadedKey { endPlaybackPriority() }
        cache.playbackStarted()
        cancelRecovery(); playbackFailed = true; pauseMusicOutput()
        finishNavigation()
        recoveryRetryAfter = ProcessInfo.processInfo.systemUptime + 15
        message = "Waiting for playback to reconnect. Tap Retry to try now."
        PlaybackDiagnostics.event("recovery-exhausted")
        publishNowPlaying()
    }
    /// A successful control connection may restart an exhausted media recovery,
    /// but never a user pause, interruption, changed owner, or completed song.
    func resumeRecoveryAfterConnection(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let retryAfter = recoveryRetryAfter, now >= retryAfter,
              playbackFailed, !recovering, !busy, loadedKey != nil, loadedKey != completedKey,
              permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true) else { return }
        recoveryUsed = false
        recoverServerRoute()
    }
    func resumeEndedAfterConnection(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let retryAfter = endedRetryAfter, now >= retryAfter, !endedInFlight, !commandInFlight,
              loadedKey != nil, loadedKey == completedKey, cachedTransitions.isEmpty, cachedSyncTask == nil,
              !cachedReconcileRequired,
              permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true) else { return }
        endedRetryAfter = now + 15
        if advanceCachedSuccessor() { synchronizeCachedTransitions(); return }
        endedInFlight = true
        let generation = sessionGeneration
        transitionTask = backgroundTasks.begin("Finish song transition") { [weak self] in self?.finishBackgroundTransition() }
        Task { [weak self] in
            guard let self else { return }
            await self.send("next", automatic: true)
            guard self.sessionGeneration == generation else { return }
            self.endedInFlight = false; self.finishBackgroundTransition()
        }
    }
    private func remember(_ manifest: Manifest) {
        if let state {
            cache.rememberCoverage(manifest, state: state)
            if let context = state.context, let id = context.id,
               manifest.ownerEpoch == state.ownerEpoch, manifest.queueRevision == state.queueRevision,
               let ids = manifest.queueTrackIds, ids.first == state.currentTrackId {
                let source = LibrarySource(kind: context.kind, id: id)
                let previous = sourceWindows.first { $0.source == source }
                let preserved: [Int]
                if let previous, previous.identity == PlaybackIdentity(state), previous.revision == state.queueRevision,
                   previous.ids.starts(with: ids) { preserved = previous.ids }
                else { preserved = Array(ids.prefix(64)) }
                sourceWindows.removeAll { $0.source == source }
                sourceWindows.insert(CachedSourceWindow(source: source, identity: PlaybackIdentity(state),
                                                       revision: state.queueRevision, ids: preserved), at: 0)
                sourceWindows = Array(sourceWindows.prefix(8))
            }
        }
        if let current = state, let window = AuthorizedQueueWindow(manifest: manifest, state: current) {
            authorizedQueue = window; state = window.expanding(current) ?? current
        }
        mediaWindow = Dictionary(manifest.items.map { ($0.trackId, $0) }, uniquingKeysWith: { first, _ in first })
        cachedMetadata = cachedMetadata.filter { mediaWindow[$0.key] != nil }
        for item in manifest.items { if let track = item.track { cachedMetadata[item.trackId] = track } }
    }
    /// Route selection may suspend or fail while a complete file arrives. Local
    /// bytes rescue transport trouble only; cancellation and access/identity
    /// rejections still pass through their normal playback barriers.
    func resolvePlaybackURL(local: @MainActor () -> URL?, valid: @MainActor () -> Bool,
                            remote: @MainActor () async throws -> URL) async throws -> URL {
        guard valid(), !Task.isCancelled else { throw CancellationError() }
        if let file = local() { return file }
        let url: URL
        do { url = try await remote() }
        catch {
            guard valid(), !Task.isCancelled else { throw CancellationError() }
            guard !RequestCancellation.matches(error), let network = error as? URLError,
                  [.notConnectedToInternet, .networkConnectionLost, .timedOut,
                   .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(network.code),
                  let file = local() else { throw error }
            PlaybackDiagnostics.event("cache-route-rescue reason=transport")
            return file
        }
        guard valid(), !Task.isCancelled else { throw CancellationError() }
        return local() ?? url
    }
    /// This only replaces the authorized current item; it never advances the queue.
    func recoverServerRoute() {
        if downloadedQueue != nil { failDownloadedItem(); return }
        guard ProcessInfo.processInfo.systemUptime >= routeSettlingUntil else { return }
        // While the command awaits acknowledgement there is no target yet, so
        // recovery must not revive the previous song. Once the authorized target
        // is installed it can recover normally, even before navigation finishes.
        guard (!navigationPending || navigationTarget == loadedKey), routeRecoveryTask == nil, !busy, loadedKey != nil, loadedKey != completedKey,
              permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true),
              let current = player.currentItem, let id = state?.currentTrackId,
              queuedTracks[ObjectIdentifier(current)] == id, let epoch = state?.ownerEpoch else { return }
        guard !recoveryUsed else { failRecovery(); return }
        pendingSeekRecovery = false; recoveryRetryAfter = nil
        recoveryUsed = true; recoveryStableSince = nil; recovering = true; playbackFailed = false; progressVerifiedKey = nil
        let token = UUID(); recoveryGeneration = token
        recoveryBackgroundTask = backgroundTasks.begin("Recover current song") { [weak self] in
            guard let self, self.recoveryGeneration == token else { return }
            self.failRecovery()
        }
        // Recovery now owns protection; retire the preparation deadline before it
        // can fail a replacement item that recovery is already repairing.
        cancelPreparation()
        let key = loadedKey
        let recoveryIdentity = state.map(PlaybackIdentity.init)
        let recoverySession = sessionGeneration
        let sample = current.status == .failed ? .nan : player.currentTime().seconds
        let resumePosition = resumeCheckpoint ?? confirmedPlaybackPosition(current, sample: sample)
        resumeCheckpoint = resumePosition
        let originalURL = (current.asset as? AVURLAsset)?.url
        seekGeneration = UUID(); seekTask?.cancel(); seekTask = nil; current.cancelPendingSeeks()
        // A stalled clock or failed audio engine does not condemn the file.
        // Only an item failure disqualifies this instance from subsequent use.
        if let originalURL, originalURL.isFileURL, current.status == .failed || current.error != nil {
            cache.bypass(id, matching: originalURL)
        }
        aheadTask?.cancel(); aheadTask = nil; aheadGeneration = UUID(); aheadCompletedRevision = nil
        pauseMusicOutput(); message = "Reconnecting playback…"
        PlaybackDiagnostics.event("recovery-start cached=\(cachedPlaybackMedia(id).flatMap { fileForPlayback($0) } != nil)")
        cache.traceLookup(cachedPlaybackMedia(id), purpose: "recovery")
        recoveryDeadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.recoveryGeneration == token else { return }
            self.failRecovery()
        }
        routeRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var retryURL = originalURL
            // A nonprogressing local open/seek gets one try per URL during
            // this bounded recovery, without poisoning later offline playback.
            var unresponsiveLocalFiles: Set<URL> = []
            for attempt in 0..<3 {
                // Fence errors from manifest/activation awaits to the item this
                // attempt owned, updating the fence when it installs a new item.
                var attemptedItem = self.player.currentItem
                var openingLocalMedia = false
                do {
                    try Task.checkCancellation()
                    @MainActor func valid() -> Bool {
                        self.recoveryGeneration == token && self.sessionGeneration == recoverySession &&
                            self.loadedKey == key && self.state.map(PlaybackIdentity.init) == recoveryIdentity &&
                            self.permission.allowsPlayback(ownsOutput: self.ownsOutput, serverPlaying: self.state?.playing == true, mediaReady: true)
                    }
                    @MainActor func local() -> URL? {
                        guard let media = self.cachedPlaybackMedia(id), let file = self.fileForPlayback(media),
                              !unresponsiveLocalFiles.contains(file) else { return nil }
                        return file
                    }
                    let url = try await self.resolvePlaybackURL(local: local, valid: valid) {
                        if attempt == 2, let retryURL, !retryURL.isFileURL,
                           let alternate = try await self.api.alternateMediaURL(retryURL) { return alternate }
                        PlaybackDiagnostics.event("recovery-manifest-start attempt=\(attempt + 1)")
                        let manifest = try await self.api.manifest(deviceId: self.deviceId, epoch: epoch, profile: self.loadedProfile, retry: true, currentOnly: true)
                        guard valid(), !Task.isCancelled else { throw CancellationError() }
                        guard manifest.ownerEpoch == epoch,
                              let media = manifest.items.first(where: { $0.trackId == id }) else { throw self.playbackFailure(.manifestUnavailable) }
                        PlaybackDiagnostics.event("recovery-manifest-ready")
                        self.remember(manifest)
                        self.cache.traceLookup(self.cachedPlaybackMedia(id), purpose: "recovery-manifest")
                        return try await self.resolvePlaybackURL(local: local, valid: valid) {
                            guard media.state == "ready" else { throw self.playbackFailure(.manifestUnavailable) }
                            return try await self.api.mediaURL(media)
                        }
                    }
                    guard valid(), !Task.isCancelled else { return }
                    if !url.isFileURL { retryURL = url }
                    PlaybackDiagnostics.event("recovery-item-install attempt=\(attempt + 1) cached=\(url.isFileURL)")
                    // A stalled initial load or premature EOF can leave the
                    // engine unusable even when the item still reports ready.
                    // Try a fresh engine before disqualifying healthy local bytes.
                    let endedPrematurely = self.player.currentItem.map { self.prematureEndItem === $0 } ?? false
                    if self.player.status == .failed || self.player.currentItem?.status == .unknown ||
                        endedPrematurely { self.resetPlayerEngine() }
                    let replacement = self.makePlayerItem(url)
                    attemptedItem = replacement
                    openingLocalMedia = url.isFileURL
                    self.player.removeAllItems(); self.queuedTracks = [ObjectIdentifier(replacement): id]
                    self.player.insert(replacement, after: nil); self.protectInstalledCache()
                    let itemStarted = ProcessInfo.processInfo.systemUptime
                    try await self.readyAndSeek(replacement, position: resumePosition)
                    // Activation belongs to the audio session, not to this file.
                    openingLocalMedia = false
                    PlaybackDiagnostics.event("recovery-item-ready ms=\(Int((ProcessInfo.processInfo.systemUptime - itemStarted) * 1000))")
                    guard self.recoveryGeneration == token, !Task.isCancelled,
                          self.permission.allowsPlayback(ownsOutput: self.ownsOutput, serverPlaying: self.state?.playing == true, mediaReady: true) else { return }
                    try await self.audioSession.activate()
                    guard self.recoveryGeneration == token, !Task.isCancelled, self.permission.allowsPlayback(ownsOutput: self.ownsOutput, serverPlaying: self.state?.playing == true, mediaReady: true) else { return }
                    guard self.player.currentItem === replacement else {
                        _ = self.playbackFailure(.itemReplaced, item: replacement)
                        throw CancellationError()
                    }
                    self.player.play()
                    openingLocalMedia = url.isFileURL
                    // Ready/seek success is not proof of recovered playback. Observe actual progress
                    // before ending the retry cycle, so a failed cache can fall through to streaming.
                    let clockAfterSeek = self.player.currentTime().seconds
                    let progressBaseline = max(resumePosition, clockAfterSeek.isFinite ? clockAfterSeek : resumePosition)
                    let progressDeadline = ProcessInfo.processInfo.systemUptime + 8
                    while true {
                        try Task.checkCancellation()
                        guard self.player.currentItem === replacement else { _ = self.playbackFailure(.itemReplaced, item: replacement); throw CancellationError() }
                        // A repeated early EOF is already terminal evidence for
                        // this attempt; waiting eight seconds cannot repair it.
                        guard self.prematureEndItem !== replacement else { throw PlaybackFailure(reason: .prematureEnd) }
                        guard replacement.status != .failed else { throw self.playbackFailure(.itemFailed, item: replacement) }
                        guard ProcessInfo.processInfo.systemUptime < progressDeadline else { throw self.playbackFailure(.progressTimeout, item: replacement) }
                        let progress = self.player.currentTime().seconds
                        if progress.isFinite && progress > progressBaseline + 0.05 { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard self.recoveryGeneration == token, !Task.isCancelled else { return }
                    self.recoveryDeadlineTask?.cancel(); self.recoveryDeadlineTask = nil
                    self.finishRecoveryBackgroundTask()
                    self.routeRecoveryTask = nil; self.recovering = false; self.message = nil
                    self.position = resumePosition; self.resumeCheckpoint = nil; self.seekCheckpoint = nil; self.resetProgressClock()
                    self.updateReceiverMetadata(); self.playerStateChanged(); self.publishNowPlaying(); self.startReadAhead()
                    PlaybackDiagnostics.event("recovery-ready attempt=\(attempt + 1) cached=\(url.isFileURL)")
                    return
                } catch {
                    guard self.recoveryGeneration == token, !Task.isCancelled else { return }
                    // A replacement owns the player now. Retire only this recovery;
                    // never pause, bypass its cache, or let our deadline fail it later.
                    if RequestCancellation.matches(error) || attemptedItem.map({ self.player.currentItem !== $0 }) == true {
                        self.recoveryDeadlineTask?.cancel(); self.recoveryDeadlineTask = nil
                        self.finishRecoveryBackgroundTask()
                        self.routeRecoveryTask = nil; self.recovering = false
                        return
                    }
                    if self.handlePlaybackReadFailure(error) { return }
                    self.pauseMusicOutput()
                    if let failedItem = self.player.currentItem,
                       let failedURL = (failedItem.asset as? AVURLAsset)?.url, failedURL.isFileURL {
                        if failedItem.status == .failed || failedItem.error != nil ||
                            (error as? PlaybackFailure)?.reason == .prematureEnd {
                            self.cache.bypass(id, matching: failedURL)
                        } else if openingLocalMedia {
                            unresponsiveLocalFiles.insert(failedURL)
                        }
                    }
                    PlaybackDiagnostics.event("recovery-attempt-failed attempt=\(attempt + 1) \(PlaybackFailure.fields(error))")
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            if self.recoveryGeneration == token { self.failRecovery() }
        }
    }
    /// Capture only bounded state and sanitized error categories; never media addresses or descriptions.
    private func playbackFailure(_ reason: PlaybackFailure.Reason, item: AVPlayerItem? = nil) -> PlaybackFailure {
        let item = item ?? player.currentItem
        let failure = PlaybackFailure(reason: reason, underlying: item?.error ?? player.error)
        let waiting: String
        switch player.reasonForWaitingToPlay {
        case .toMinimizeStalls: waiting = "buffer"
        case .evaluatingBufferingRate: waiting = "evaluating"
        case .noItemToPlay: waiting = "no-item"
        case nil: waiting = "none"
        default: waiting = "other"
        }
        // AVPlayer owns its media connection; app URLSession metrics cannot
        // substitute for these optional, cumulative item access-log counters.
        let access = item?.accessLog()?.events.last
        let transfer = PlaybackTransferObservation(bytes: access?.numberOfBytesTransferred,
            transferDuration: access?.transferDuration, playhead: item?.currentTime().seconds ?? .nan,
            ranges: item?.loadedTimeRanges.prefix(32).map { $0.timeRangeValue } ?? [])
        PlaybackDiagnostics.event("playback-boundary \(failure.fields) engine=\(player.status.rawValue) status=\(item?.status.rawValue ?? -1) time=\(player.timeControlStatus.rawValue) waiting=\(waiting) empty=\(item?.isPlaybackBufferEmpty ?? true) keep-up=\(item?.isPlaybackLikelyToKeepUp ?? false) airplay=\(audioSession.usesAirPlay) cached=\((item?.asset as? AVURLAsset)?.url.isFileURL == true) position=\(item?.currentTime().seconds ?? .nan) duration=\(item?.duration.seconds ?? .nan) \(transfer.fields)")
        return failure
    }
    private func readyAndSeek(_ item: AVPlayerItem, position: Double) async throws {
        try Task.checkCancellation()
        guard player.currentItem === item else { _ = playbackFailure(.itemReplaced, item: item); throw CancellationError() }
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while item.status == .unknown {
            try Task.checkCancellation()
            guard player.currentItem === item else { _ = playbackFailure(.itemReplaced, item: item); throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                PlaybackDiagnostics.event("item-readiness-timeout \(DiagnosticError.fields(item.error))")
                throw playbackFailure(.readinessTimeout, item: item)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard player.currentItem === item else { _ = playbackFailure(.itemReplaced, item: item); throw CancellationError() }
        guard item.status == .readyToPlay else {
            PlaybackDiagnostics.event("item-not-ready \(DiagnosticError.fields(item.error))")
            throw playbackFailure(item.status == .failed ? .itemFailed : .itemNotReady, item: item)
        }
        // A newly installed item already at zero needs no frame-accurate seek.
        // Keep exact seeking for resume/recovery and any nonzero position.
        let currentTime = item.currentTime().seconds
        if position == 0, currentTime.isFinite, currentTime == 0 {
            PlaybackDiagnostics.event("preparation-seek-skipped-at-start")
            return
        }
        let completion = PlaybackSeekCompletion()
        preparedSeek(player, max(0, position)) { finished in completion.finished = finished }
        while completion.finished == nil {
            try Task.checkCancellation()
            guard player.currentItem === item else { item.cancelPendingSeeks(); _ = playbackFailure(.itemReplaced, item: item); throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                item.cancelPendingSeeks()
                PlaybackDiagnostics.event("item-seek-timeout")
                throw playbackFailure(.seekTimeout, item: item)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard completion.finished == true else { throw playbackFailure(.seekFailed, item: item) }
    }
    private func prepare(key: String, id: Int, epoch: Int, token preparationToken: UUID) async {
        guard !Task.isCancelled, desiredKey == key, ownsOutput, preparationGeneration == preparationToken else { return }
        let requestedProfile = profile
        let explicitRetry = retryPreparation; retryPreparation = false
        let started = ProcessInfo.processInfo.systemUptime
        PlaybackDiagnostics.event("preparation-start")
        let deadline = Task { @MainActor [weak self] in
            guard let wait = self?.waitForPreparationDeadline else { return }
            do { try await wait() } catch { return }
            guard let self, !Task.isCancelled, self.desiredKey == key, self.preparationGeneration == preparationToken else { return }
            let stage = self.loadedKey == key ? (self.preparationSeeking ? "stream-open" : "progress") : "manifest"
            let failure = self.playbackFailure(.preparationTimeout)
            PlaybackDiagnostics.event("preparation-failed stage=\(stage) \(failure.fields)")
            self.failPreparation()
        }
        defer {
            deadline.cancel()
            PlaybackDiagnostics.event("preparation-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000))")
            if preparationGeneration == preparationToken { finishPreparationBackgroundTask() }
        }
        do {
            for attempt in 0..<8 {
                try Task.checkCancellation()
                PlaybackDiagnostics.event("preparation-manifest-start attempt=\(attempt + 1)")
                var retryFailedTranscode = attempt == 0 && explicitRetry
                let manifest: Manifest = try await ReadRecovery.load(wait: ReadRecovery.wait, valid: {
                    self.preparationGeneration == preparationToken && self.desiredKey == key && self.ownsOutput
                }) {
                    // An explicit transcode retry is sent once; subsequent reads only observe it.
                    let retry = retryFailedTranscode; retryFailedTranscode = false
                    return try await self.api.manifest(deviceId: self.deviceId, epoch: epoch, profile: requestedProfile, retry: retry, currentOnly: true)
                }
                guard !Task.isCancelled, desiredKey == key, ownsOutput,
                      manifest.ownerEpoch == epoch else { return }
                PlaybackDiagnostics.event("preparation-manifest-ready")
                remember(manifest)
                guard let item = manifest.items.first(where: { $0.trackId == id }) else { throw APIError.invalidResponse }
                if item.state == "ready" || fileForPlayback(item) != nil {
                    cache.traceLookup(item, purpose: "preparation")
                    @MainActor func valid() -> Bool {
                        self.preparationGeneration == preparationToken && self.desiredKey == key && self.ownsOutput &&
                            self.state?.ownerEpoch == epoch && self.state?.currentTrackId == id &&
                            !self.permission.authorizationRevoked && !self.permission.reconciling && !self.cachedReconcileRequired
                    }
                    let url = try await resolvePlaybackURL(local: { self.fileForPlayback(item) }, valid: valid) {
                        try await self.api.mediaURL(item)
                    }
                    guard valid(), !Task.isCancelled else { return }
                    PlaybackDiagnostics.event("preparation-item-install cached=\(url.isFileURL)")
                    let current = makePlayerItem(url)
                    player.removeAllItems(); queuedTracks = [ObjectIdentifier(current): id]; queuedEpoch = epoch
                    player.insert(current, after: nil); protectInstalledCache()
                    updateReceiverMetadata()
                    loadedKey = key; loadedProfile = requestedProfile; clearPreparationMessage()
                    preparationSeeking = true
                    seekIntent = state?.seekIntent ?? -1
                    let initialPosition = max(0, state?.positionSeconds ?? 0)
                    resumeCheckpoint = initialPosition
                    let itemStarted = ProcessInfo.processInfo.systemUptime
                    do { try await readyAndSeek(current, position: initialPosition) }
                    catch {
                        guard !Task.isCancelled, !RequestCancellation.matches(error),
                              preparationGeneration == preparationToken, desiredKey == key,
                              player.currentItem === current else { throw error }
                        // The control command already authorized this song. A
                        // failed first media open should use the same bounded
                        // recovery as a later stall, without replaying the command.
                        preparationSeeking = false; busy = false
                        if let state, seekIntent != state.seekIntent { seekIntent = state.seekIntent }
                        recoverServerRoute()
                        if recovering {
                            PlaybackDiagnostics.event("preparation-recovering cached=\(url.isFileURL)")
                            return
                        }
                        throw error
                    }
                    PlaybackDiagnostics.event("preparation-item-ready ms=\(Int((ProcessInfo.processInfo.systemUptime-itemStarted)*1000)) cached=\(url.isFileURL)")
                    guard !Task.isCancelled, desiredKey == key else { return }
                    preparationSeeking = false; busy = false; playbackFailed = false
                    if let state, seekIntent != state.seekIntent {
                        seekIntent = state.seekIntent
                        beginLoadedSeek(state: state, key: key)
                    } else { resumeCheckpoint = nil; resetProgressClock() }
                    playIfAllowed(); publishNowPlaying()
                    // Activation is asynchronous. Keep the assertion until media time advances,
                    // rather than leaving a suspension gap between preparation and playback.
                    try await waitForPreparedPlayback(key: key, token: preparationToken, started: started)
                    return
                }
                if ["failed", "unavailable"].contains(item.state) { throw playbackFailure(.manifestUnavailable) }
                try await Task.sleep(for: .seconds(min(5, max(1, manifest.retryAfterSeconds))))
            }
            throw playbackFailure(.manifestExhausted)
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch {
            if desiredKey == key, preparationGeneration == preparationToken {
                if handlePlaybackReadFailure(error) { return }
                if let target = playbackPriority?.target, target == desiredKey { endPlaybackPriority() }
                cache.playbackStarted()
                preparationSeeking = false; busy = false; playbackFailed = true; finishNavigation()
                message = "This song could not be prepared. Tap Retry or choose another song."
                PlaybackDiagnostics.event("preparation-failed \(PlaybackFailure.fields(error))")
            }
        }
    }
    private func waitForPreparedPlayback(key: String, token: UUID, started: TimeInterval, localItem: AVPlayerItem? = nil) async throws {
        var initialPosition = player.currentTime().seconds
        while permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: state?.playing == true, mediaReady: true) {
            try Task.checkCancellation()
            guard (desiredKey == key || (localItem != nil && player.currentItem === localItem)),
                  preparationGeneration == token, !playbackFailed else { return }
            let sample = player.currentTime().seconds
            if sample.isFinite {
                if !initialPosition.isFinite || sample < initialPosition - 0.5 { initialPosition = sample }
                if player.timeControlStatus == .playing, sample > initialPosition + 0.1 { return }
            }
            guard ProcessInfo.processInfo.systemUptime - started < 30 else { throw playbackFailure(.progressTimeout) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    private func cachedPlaybackMedia(_ id: Int) -> MediaItem? {
        // Missing source metadata is a temporary lookup failure, not a revocation
        // of previously authenticated local bytes. A known different revision
        // or quality still has to match its own completed representation.
        return cache.playbackMedia(id, preferred: mediaWindow[id])
    }
    /// Called at end-of-item, before any network await. Only completed local
    /// files from the last authorized window qualify; unknown songs never do.
    private func cachedCurrentFile(forExplicitMusic: Bool = false) -> URL? {
        guard ownsOutput, (permission.enabled || restoredCacheEligibility), (!externalOutput || forExplicitMusic), !permission.authorizationRevoked,
              !permission.reconciling, !cachedReconcileRequired,
              let state, let id = state.currentTrackId,
              completedKey != "\(id):\(state.ownerEpoch):\(state.playId)",
              let media = cachedPlaybackMedia(id), let file = fileForPlayback(media) else { return nil }
        return file
    }

    private func hasCachedSelection(ids: [Int]?, source: LibrarySource?, trackId: Int?) -> Bool {
        guard ownsOutput, (permission.enabled || restoredCacheEligibility), !permission.authorizationRevoked,
              !permission.reconciling, !cachedReconcileRequired else { return false }
        let candidates: [Int]
        if let trackId { candidates = [trackId] }
        else if let source { candidates = sourceWindows.first { $0.source == source }?.ids ?? [] }
        else { candidates = Array((ids ?? []).prefix(1)) }
        return candidates.contains { id in
            guard let media = cache.completedMedia(id) else { return false }
            return fileForPlayback(media) != nil
        }
    }

    /// File readability and the signed-in owner are sufficient to start audio.
    /// The receipt journal checks the server after playback; it grants no remote
    /// control capability and never extends an expired command authorization.
    private func startCachedSelection(ids: [Int]?, source: LibrarySource?, trackId: Int?, shuffle: Bool,
                                      selection: UUID?, localStart: UUID?, priority: UUID?, session: UUID) async -> Bool {
        guard ownsOutput, (permission.enabled || restoredCacheEligibility), !permission.authorizationRevoked, !permission.reconciling,
              !cachedReconcileRequired, !pendingPause,
              let before = state,
              !commandMutationInFlight || inFlightMutation != nil else { return false }
        var known: [Int]
        if let ids { known = ids }
        else if let source { known = sourceWindows.first { $0.source == source }?.ids ?? [] }
        else { return false }
        if let trackId {
            if let start = known.firstIndex(of: trackId) { known = Array(known.dropFirst(start)) }
            else { known = [trackId] }
        } else if source != nil {
            // Collection Play can use every readable occurrence from its last
            // authenticated snapshot. Missing files stay in the server tail.
            known = known.filter { id in
                guard let media = cache.completedMedia(id) else { return false }
                return fileForPlayback(media) != nil
            }
            if shuffle { known.shuffle() }
        }
        guard let target = known.first, let media = cache.completedMedia(target),
              let file = fileForPlayback(media) else { return false }
        var prefix: [Int] = []
        for id in known.prefix(64) {
            guard let next = cache.completedMedia(id), fileForPlayback(next) != nil else { break }
            prefix.append(id)
        }
        guard !prefix.isEmpty else { return false }
        var command = PlaybackCommand(action: "play", deviceId: deviceId)
        command.deviceName = UIDevice.current.model
        command.ownerEpoch = before.ownerEpoch; command.expectedRevision = before.queueRevision
        command.expectedCurrent = before.currentTrackId; command.expectedCurrentEmpty = before.currentTrackId == nil ? true : nil
        command.expectedIntent = before.intent; command.expectedPlayId = before.playId
        command.cachedTransitionId = UUID().uuidString.lowercased(); command.cachedPrefixIds = prefix
        command.source = source; command.ids = source == nil ? ids : nil
        command.trackId = trackId; command.shuffle = shuffle
        controlRevision += 1
        let revision = controlRevision, intent = explicitPlaybackIntent
        let dependency = inFlightMutation.map { CachedMutationDependency(operation: $0.operation, before: $0.before) }
        // Cancel older unsent starts before the only local wait: audio activation.
        pendingLocalStarts = localStart.map { Set([$0]) } ?? []
        guard await withPlaybackPriority(priority, operation: {
            await self.activateExplicitSession(generation: session, revision: revision)
        }) else { return true }
        guard sessionGeneration == session, controlRevision == revision, explicitPlaybackIntent == intent,
              selection.map({ $0 == selectionToken }) ?? true,
              localStart.map({ pendingLocalStarts.contains($0) }) ?? true,
              !pendingPause, !permission.authorizationRevoked, !Task.isCancelled,
              state.map(PlaybackIdentity.init) == PlaybackIdentity(before),
              state?.queueRevision == before.queueRevision, state?.intent == before.intent,
              state?.seekIntent == before.seekIntent,
              fileForPlayback(media) == file else { return true }
        guard let selectionPlan = compactUnsentCachedSelections(command, audibleBefore: before) else { return true }
        command = selectionPlan.command
        let after = selectionPlan.after
        retireCachedControl(); offlinePausePending = false
        finishNavigation(); endedGeneration = UUID(); endedTask?.cancel(); endedTask = nil
        endedInFlight = false; finishBackgroundTransition()
        cachedTransitions.append(command)
        if let dependency { cachedMutationDependency = dependency }
        cachedExpected[command.cachedTransitionId!] = after
        cachedBefore[command.cachedTransitionId!] = selectionPlan.before
        cachedConfirmedRevision = nil; authorizedQueue = nil
        aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil
        let useful = source.flatMap { source in sourceWindows.first { $0.source == source }?.ids } ?? ids ?? prefix
        cache.prioritizeCachedTransition(keeping: Set(useful))
        cancelPreparation(); cancelRecovery()
        if player.status == .failed { resetPlayerEngine() }
        let preparation = preparationGeneration
        preparationBackgroundTask = backgroundTasks.begin("Play cached song") { [weak self] in
            guard let self, self.preparationGeneration == preparation else { return }
            self.failPreparation()
        }
        let item = makePlayerItem(file)
        pauseMusicOutput(); player.removeAllItems(); queuedTracks = [ObjectIdentifier(item): target]
        player.insert(item, after: nil); queuedEpoch = after.ownerEpoch
        state = after; mediaWindow[target] = media; track = media.track ?? cachedMetadata[target]
        artwork = nil; receiverArtwork = nil; systemArtwork = nil; refreshArtwork()
        let key = "\(target):\(after.ownerEpoch):\(after.playId)"
        desiredKey = key; loadedKey = key; loadedProfile = media.profile; completedKey = nil
        seekIntent = after.seekIntent; resumeCheckpoint = nil; seekCheckpoint = nil
        position = 0; duration = 0; busy = false; preparationSeeking = false
        playbackFailed = false; recoveryUsed = false; endedRetryAfter = nil
        resetProgressClock(); protectInstalledCache(); message = nil
        player.play(); publishNowPlaying(); handPlaybackPriorityToMedia(priority)
        prepareTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.preparationGeneration == preparation { self.finishPreparationBackgroundTask() } }
            do { try await self.waitForPreparedPlayback(key: key, token: preparation, started: ProcessInfo.processInfo.systemUptime, localItem: item) }
            catch {
                guard !Task.isCancelled, self.preparationGeneration == preparation else { return }
                self.failPreparation()
            }
        }
        PlaybackDiagnostics.event("cached-transition local pending=\(cachedTransitions.count)")
        if let dependency, let result = lastMutationResult, result.operation == dependency.operation {
            rebindUnsentCachedSelection(after: result.state)
        }
        // No route, token, capability, manifest or server state read precedes Play.
        synchronizeCachedTransitions()
        return true
    }

    private func compactUnsentCachedSelections(_ requested: PlaybackCommand, audibleBefore: PlaybackState)
        -> (command: PlaybackCommand, before: PlaybackState, after: PlaybackState)? {
        var command = requested, anchor = audibleBefore
        var keep = cachedTransitions.count
        if keep >= 63 {
            // The submitted head, including a lost response, remains immutable.
            // Only a suffix that has never reached the API may be superseded.
            keep = (cachedTransitions.lastIndex { cachedSubmitted.contains($0.cachedTransitionId ?? $0.transitionId ?? "") }).map { $0 + 1 } ?? 0
            guard keep < cachedTransitions.count,
                  let first = cachedTransitions.dropFirst(keep).first,
                  let base = cachedBefore[first.cachedTransitionId ?? first.transitionId ?? ""] else { return nil }
            anchor = base
            var history: [Int] = []
            for old in cachedTransitions.dropFirst(keep) {
                if let current = old.expectedCurrent { history.append(current) }
                history += old.cachedHistoryIds ?? []
            }
            if let current = audibleBefore.currentTrackId { history.append(current) }
            // Ordinary server Play already appends the anchor's current song.
            if history.first == anchor.currentTrackId { history.removeFirst() }
            command.cachedHistoryIds = Array(history.suffix(250))
        }
        command.ownerEpoch = anchor.ownerEpoch; command.expectedRevision = anchor.queueRevision
        command.expectedCurrent = anchor.currentTrackId; command.expectedCurrentEmpty = anchor.currentTrackId == nil ? true : nil
        command.expectedIntent = anchor.intent; command.expectedPlayId = anchor.playId
        guard let after = anchor.selectingCached(command) else { return nil }
        for old in cachedTransitions.dropFirst(keep) {
            let id = old.cachedTransitionId ?? old.transitionId ?? ""
            cachedExpected.removeValue(forKey: id); cachedBefore.removeValue(forKey: id)
        }
        if keep < cachedTransitions.count { cachedTransitions.removeSubrange(keep...) }
        return (command, anchor, after)
    }

    /// Only unsent operations may bind to a causally known older acknowledgement.
    /// An ambiguous request is never rebased; its exact frozen body is retried.
    private func rebindUnsentCachedSelection(after anchor: PlaybackState) {
        guard !externalOutput, !permission.authorizationRevoked, cachedMutationDependency != nil, !anchor.partial,
              anchor.ownerDeviceId == deviceId, anchor.ownerEpoch == state?.ownerEpoch,
              cachedTransitions.first?.action == "play", let audible = state else { return }
        var projected = anchor, rebound: [PlaybackCommand] = [], expected: [String: PlaybackState] = [:]
        var bases: [String: PlaybackState] = [:]
        for var command in cachedTransitions {
            command.ownerEpoch = projected.ownerEpoch; command.expectedRevision = projected.queueRevision
            command.expectedCurrent = projected.currentTrackId
            if command.action == "play" {
                command.expectedCurrentEmpty = projected.currentTrackId == nil ? true : nil
                command.expectedIntent = projected.intent; command.expectedPlayId = projected.playId
            }
            guard let next = projected.applyingPendingTransitions([command]) else { return }
            let operation = command.cachedTransitionId ?? command.transitionId ?? ""
            bases[operation] = projected
            rebound.append(command); expected[operation] = next
            projected = next
        }
        guard projected.currentTrackId == audible.currentTrackId else { return }
        let oldKey = loadedKey, hadProgress = loadedKey != nil && progressVerifiedKey == loadedKey
        let newKey = projected.currentTrackId.map { "\($0):\(projected.ownerEpoch):\(projected.playId)" }
        cachedTransitions = rebound; cachedExpected = expected; cachedBefore = bases; cachedMutationDependency = nil
        state = projected.withLocalPlayback(playing: audible.playing)
        if let control = cachedControl {
            retireCachedControl(); cachedControl = CachedControl(state: projected, playing: control.playing)
        }
        if let oldKey, let item = player.currentItem,
           queuedTracks[ObjectIdentifier(item)] == projected.currentTrackId {
            if desiredKey == oldKey { desiredKey = newKey }
            loadedKey = newKey; seekIntent = projected.seekIntent
            if completedKey == oldKey { completedKey = newKey }
            if hadProgress { progressVerifiedKey = newKey }
            if playbackPriority?.target == oldKey { playbackPriority?.target = newKey }
            if navigationTarget == oldKey { navigationTarget = newKey }
        }
        // Retagging counters never reinstalls, seeks or restarts the local item.
        publishNowPlaying()
    }

    private func retireCachedControl() {
        cachedControl = nil; cachedControlTask?.cancel(); cachedControlTask = nil
        cachedControlRetryAfter = 0
    }
    private func revokePlaybackAuthorization() {
        restoredCacheEligibility = false
        if !cache.revokePersistedPlayback() { invalidateFailedCachePersistence() }
        authorizationRevision += 1
        permission.revokeAuthorization(); pauseMusicOutput(); cancelRecovery(); cancelPreparation(); prepareTask = nil
        activationTask?.cancel(); activationTask = nil
        busy = false; preparationSeeking = false
        cache.playbackStarted(); endPlaybackPriority()
    }
    private func invalidateMusicCheckpoint() {
        if !cache.forgetPlaybackCheckpoint() { invalidateFailedCachePersistence() }
    }
    private func invalidateFailedCachePersistence() {
        let session = sessionGeneration
        guard let authority = cacheAuthority else { return }
        Task { [weak self] in
            guard let self, self.sessionGeneration == session else { return }
            await self.api.invalidateCachedPlaybackPersistence(authority: authority)
        }
    }
    @discardableResult private func handlePlaybackAccessFailure(_ error: Error) -> Bool {
        guard case APIError.rejected(let status, _, _) = error, [401, 403].contains(status) else { return false }
        revokePlaybackAuthorization()
        connectionFailures = 0; connectionInterrupted = false
        message = Self.accountAccessMessage
        return true
    }

    /// A failed read cannot turn a known denial/conflict into offline consent.
    @discardableResult private func handlePlaybackReadFailure(_ error: Error) -> Bool {
        if handlePlaybackAccessFailure(error) { return true }
        if case APIError.signInRequired = error {
            revokePlaybackAuthorization(); message = Self.accountAccessMessage; return true
        }
        if case APIError.rejected(let status, _, _) = error, status == 409 {
            cachedResumeCandidate = nil; cachedReconcileRequired = true
            permission.beginReconciliation(); cancelPreparation(); cancelRecovery()
            activationTask?.cancel(); activationTask = nil
            pauseMusicOutput(); busy = false; preparationSeeking = false
            cache.playbackStarted(); endPlaybackPriority(); finishNavigation()
            message = Self.changedQueueMessage
            cachedSyncAfter = 0; synchronizeCachedTransitions()
            return true
        }
        if case APIError.serverChanged = error {
            // Explicit Resume may clear a user pause, but must not clear a
            // known identity rejection without newer authenticated evidence.
            revokePlaybackAuthorization(); finishNavigation()
            message = "The server identity changed. Sign in again to continue."
            return true
        }
        return false
    }

    /// A same-owner heartbeat already has durable sequence/current/intent
    /// fencing. Use it to report real local intent without consuming a queue
    /// revision or replaying an ambiguous Resume mutation after a lost response.
    private func synchronizeCachedControl() {
        guard let control = cachedControl, let current = state, control.matches(current),
              cachedControlTask == nil, cachedTransitions.isEmpty, cachedSyncTask == nil,
              !cachedReconcileRequired, ProcessInfo.processInfo.systemUptime >= cachedControlRetryAfter,
              !control.playing || playbackProgressConfirmed else { return }
        updatePlaybackTimeline()
        var heartbeat = PlaybackCommand(action: "heartbeat", deviceId: deviceId)
        heartbeat.ownerEpoch = current.ownerEpoch; heartbeat.intent = current.intent
        heartbeat.expectedCurrent = current.currentTrackId; heartbeat.position = position
        heartbeat.duration = timeline.duration ?? 0
        heartbeat.observed = control.playing ? "playing" : "paused"
        heartbeat.profile = loadedProfile; heartbeat.output = audioSession.outputName
        heartbeat.quality = loadedProfile == "original" ? "Original" : loadedProfile.uppercased()
        let sequence = heartbeatSequence.next()
        UserDefaults.standard.set(sequence, forKey: "arrify.native.heartbeat-sequence")
        heartbeat.reportSeq = sequence
        let session = sessionGeneration
        cachedControlTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.cachedControl?.token == control.token { self.cachedControlTask = nil } }
            do {
                let received = try await self.api.command(heartbeat)
                guard self.sessionGeneration == session, self.cachedControl?.token == control.token,
                      !Task.isCancelled else { return }
                if !control.matches(received) || received.playing == control.playing {
                    self.cachedControl = nil; self.cachedControlTask = nil; self.cachedControlRetryAfter = 0
                    let revision = self.controlRevision, intent = self.explicitPlaybackIntent
                    // A newer authoritative owner, song or intent wins. A stale
                    // response to an older local tap never reaches this branch.
                    await self.apply(received)
                    let connection = await self.api.connection()
                    guard self.sessionGeneration == session, self.controlRevision == revision,
                          self.explicitPlaybackIntent == intent, !Task.isCancelled else { return }
                    self.connectionFailures = 0; self.connectionInterrupted = false
                    self.serverConnection = connection
                } else {
                    // A newer report sequence may have won. Keep the local
                    // intent and retry with a new sequence, never a blind Resume.
                    self.cachedControlRetryAfter = ProcessInfo.processInfo.systemUptime + 3
                }
            } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch {
                guard self.sessionGeneration == session, self.cachedControl?.token == control.token else { return }
                let connection = await self.api.connection()
                guard self.sessionGeneration == session, self.cachedControl?.token == control.token,
                      !Task.isCancelled else { return }
                self.cachedControlRetryAfter = ProcessInfo.processInfo.systemUptime + 3
                self.serverConnection = connection
                if case APIError.rejected(let status, _, _) = error, [401, 403, 409].contains(status) {
                    self.handlePlaybackAccessFailure(error)
                    self.cachedControl = nil; self.cachedControlTask = nil
                    self.pauseMusicOutput(); self.permission.userPause()
                    if status == 409 { self.message = Self.changedQueueMessage }
                    self.publishNowPlaying()
                    if status == 409 {
                        self.cachedReconcileRequired = true
                        self.permission.beginReconciliation()
                        self.synchronizeCachedTransitions()
                    }
                }
                PlaybackDiagnostics.event("cached-resume sync-deferred \(DiagnosticError.fields(error))")
            }
        }
    }

    private struct CachedSuccessor {
        let before: PlaybackState
        let after: PlaybackState
        let id: Int
        let file: URL
        let media: MediaItem
    }
    /// Permission may need explicit session activation. All file/queue/owner
    /// eligibility is still knowable synchronously before that activation waits.
    private func cachedSuccessor(automatic: Bool) -> CachedSuccessor? {
        // Explicit Next can leave a failed/stalled current item using the
        // already witnessed cached queue. Automatic completion still requires
        // a healthy current item and must not skip an opening/recovering song.
        guard !automatic || (player.status == .readyToPlay && player.currentItem?.status == .readyToPlay && !busy && !recovering),
              (!commandMutationInFlight || cachedMutationDependency != nil), !permission.authorizationRevoked,
              cachedTransitions.count < 63, !cachedReconcileRequired, let before = state,
              ownsOutput, let id = before.upcomingTrackIds?.first,
              let media = cachedPlaybackMedia(id), let file = fileForPlayback(media),
              let after = before.advancingCached(to: id, automatic: automatic) else { return nil }
        return CachedSuccessor(before: before, after: after, id: id, file: file, media: media)
    }
    private func advanceCachedSuccessor(automatic: Bool = true, prepared: CachedSuccessor? = nil, installed: AVPlayerItem? = nil, transitionID: String? = nil) -> Bool {
        defer { persistMusicCheckpoint(force: true) }
        let started = ProcessInfo.processInfo.systemUptime
        // Explicit intent can replace an unhealthy current engine with an
        // authorized complete successor without waiting for a server request.
        guard let successor = prepared ?? cachedSuccessor(automatic: automatic),
              permission.allowsPlayback(ownsOutput: ownsOutput, serverPlaying: successor.before.playing, mediaReady: true) else { return false }
        let before = successor.before, after = successor.after, id = successor.id, file = successor.file
        cache.traceLookup(successor.media, purpose: "next")
        // Next itself sets playing on the server. Retire an older same-song
        // report; its current/intent fences prevent a late heartbeat rewinding it.
        retireCachedControl()
        var command = PlaybackCommand(action: "next", deviceId: deviceId)
        command.ownerEpoch = before.ownerEpoch; command.expectedRevision = before.queueRevision
        command.expectedCurrent = before.currentTrackId; command.expectedNext = id
        command.automatic = automatic; command.transitionId = transitionID ?? (automatic ? (endedTransitionID ?? UUID().uuidString.lowercased()) : UUID().uuidString.lowercased())
        cachedTransitions.append(command)
        cachedExpected[command.transitionId!] = after
        cachedBefore[command.transitionId!] = before
        aheadTask?.cancel(); aheadTask = nil; aheadCompletedRevision = nil
        cache.prioritizeCachedTransition(keeping: Set([id] + (after.upcomingTrackIds ?? [])))
        cancelPreparation(); cancelRecovery()
        if player.status == .failed || (installed == nil && player.currentItem?.status != .readyToPlay) { resetPlayerEngine() }
        let token = preparationGeneration
        preparationBackgroundTask = backgroundTasks.begin("Prepare current song") { [weak self] in
            guard let self, self.preparationGeneration == token else { return }
            self.failPreparation()
        }
        let queueStarted = ProcessInfo.processInfo.systemUptime
        let item: AVPlayerItem
        if let installed, player.currentItem === installed { item = installed }
        else if let next = player.items().dropFirst().first, queuedTracks[ObjectIdentifier(next)] == id,
           next.status != .failed, (next.asset as? AVURLAsset)?.url == file {
            if let old = player.currentItem { queuedTracks.removeValue(forKey: ObjectIdentifier(old)) }
            player.advanceToNextItem(); protectInstalledCache(); item = next
        } else {
            item = makeQueuedPlayerItem(file)
            player.removeAllItems(); queuedTracks = [ObjectIdentifier(item): id]; player.insert(item, after: nil); protectInstalledCache()
        }
        let queueFinished = ProcessInfo.processInfo.systemUptime
        authorizedQueue?.witnessedNext(from: before, to: after)
        cache.witnessedCoverageNext(from: before, to: after)
        state = after
        mediaWindow[id] = successor.media; loadedProfile = successor.media.profile
        track = cachedMetadata[id] ?? successor.media.track
        artwork = nil; receiverArtwork = nil; systemArtwork = nil
        refreshArtwork()
        let key = "\(id):\(after.ownerEpoch):\(after.playId)"
        endedRetryAfter = nil
        desiredKey = key; loadedKey = key; completedKey = nil; seekIntent = after.seekIntent
        position = 0; duration = 0; busy = false; playbackFailed = false; recoveryUsed = false
        resetProgressClock(); message = nil
        // Audio session remains active through a natural transition.
        let playStarted = ProcessInfo.processInfo.systemUptime
        player.play()
        let playFinished = ProcessInfo.processInfo.systemUptime
        publishNowPlaying()
        let metadataFinished = ProcessInfo.processInfo.systemUptime
        prepareTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.preparationGeneration == token { self.finishPreparationBackgroundTask() } }
            do { try await self.waitForPreparedPlayback(key: key, token: token, started: ProcessInfo.processInfo.systemUptime, localItem: item) }
            catch {
                guard !Task.isCancelled, self.preparationGeneration == token else { return }
                self.failPreparation()
            }
        }
        PlaybackDiagnostics.event("cached-transition local pending=\(cachedTransitions.count) ms=\(Int((metadataFinished-started)*1000)) queue-ms=\(Int((queueFinished-queueStarted)*1000)) play-ms=\(Int((playFinished-playStarted)*1000)) metadata-ms=\(Int((metadataFinished-playFinished)*1000))")
        return true
    }

    private func recoverNewerUnsentSelectionAfterRejection() -> Bool {
        guard let head = cachedTransitions.first,
              let base = cachedBefore[head.cachedTransitionId ?? head.transitionId ?? ""],
              let latest = cachedTransitions.lastIndex(where: { $0.action == "play" }), latest > 0,
              cachedTransitions.dropFirst(latest).allSatisfy({ !cachedSubmitted.contains($0.cachedTransitionId ?? $0.transitionId ?? "") }) else { return false }
        var history: [Int] = []
        for old in cachedTransitions.prefix(latest + 1) {
            if let current = old.expectedCurrent { history.append(current) }
            history += old.cachedHistoryIds ?? []
        }
        if history.first == base.currentTrackId { history.removeFirst() }
        var remaining = Array(cachedTransitions.dropFirst(latest))
        remaining[0].cachedHistoryIds = Array(history.suffix(250))
        let kept = Set(remaining.map { $0.cachedTransitionId ?? $0.transitionId ?? "" })
        cachedExpected = cachedExpected.filter { kept.contains($0.key) }
        cachedBefore = cachedBefore.filter { kept.contains($0.key) }
        cachedSubmitted = cachedSubmitted.intersection(kept)
        cachedTransitions = remaining
        cachedMutationDependency = CachedMutationDependency(operation: UUID(), before: base)
        cachedSyncAfter = 0; cachedSyncFailures = 0
        return true
    }

    private func synchronizeCachedTransitions() {
        guard !externalOutput, !commandMutationInFlight,
              cachedTransitions.first?.action != "play" || playbackProgressConfirmed || playbackFailed || recovering ||
                  (loadedKey != nil && completedKey == loadedKey) ||
                  (state?.playing == false && cachedControl?.playing == false) || offlinePausePending,
              cachedSyncTask == nil, ProcessInfo.processInfo.systemUptime >= cachedSyncAfter,
              !cachedTransitions.isEmpty || cachedReconcileRequired else { return }
        let generation = cachedSyncGeneration
        cachedSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.cachedSyncGeneration == generation {
                    self.cachedSyncTask = nil
                    if self.cachedTransitions.isEmpty, !self.cachedReconcileRequired, self.offlinePausePending {
                        self.offlinePausePending = false
                        Task { [weak self] in await self?.send("pause") }
                    }
                    self.synchronizeCachedControl()
                }
            }
            do {
                if let dependency = self.cachedMutationDependency {
                    // The previous response was lost. This NEW Play has never
                    // been submitted. Bind it once to the fresh same-owner state,
                    // like ordinary explicit Play; strict CAS fences a late older
                    // commit. A submitted/ambiguous body is never changed.
                    let fresh = try await self.api.state()
                    guard self.cachedSyncGeneration == generation, !Task.isCancelled else { return }
                    guard fresh.ownerDeviceId == dependency.before.ownerDeviceId,
                          fresh.ownerEpoch == dependency.before.ownerEpoch else {
                        throw APIError.rejected(status: 409, code: "playback_changed", message: Self.changedQueueMessage)
                    }
                    self.rebindUnsentCachedSelection(after: fresh)
                    guard self.cachedMutationDependency == nil else { throw APIError.invalidResponse }
                }
                while let command = self.cachedTransitions.first {
                    guard !self.externalOutput, self.cachedSyncGeneration == generation, !Task.isCancelled else { return }
                    // A different Play can be appended while an earlier Next is
                    // awaiting its ACK. Recheck its own audio start at every head.
                    if command.action == "play", !self.playbackProgressConfirmed, !self.playbackFailed, !self.recovering,
                       !(self.loadedKey != nil && self.completedKey == self.loadedKey),
                       !(self.state?.playing == false && self.cachedControl?.playing == false), !self.offlinePausePending { return }
                    self.cachedSubmitted.insert(command.cachedTransitionId ?? command.transitionId ?? "")
                    let received = try await self.api.command(command)
                    var ack = self.authorizedQueue?.expanding(received) ?? received
                    let operation = command.cachedTransitionId ?? command.transitionId ?? ""
                    if let expected = self.cachedExpected[operation],
                       ack.ownerDeviceId == expected.ownerDeviceId, ack.ownerEpoch == expected.ownerEpoch,
                       ack.queueRevision == expected.queueRevision, ack.currentTrackId == expected.currentTrackId,
                       ack.intent == expected.intent, ack.playId == expected.playId,
                       let tail = expected.upcomingTrackIds, let receivedTail = ack.upcomingTrackIds,
                       Array(tail.prefix(3)) == Array(receivedTail.prefix(min(3, tail.count))) {
                        // A cached Play needs explicit acceptance proof; Next uses
                        // its existing immutable last-transition receipt.
                        let selectionAccepted = command.action != "play" ||
                            (received.cachedPlaybackReceipt?.id == operation &&
                             received.cachedPlaybackReceipt?.prefixIds == command.cachedPrefixIds &&
                             received.cachedPlaybackReceipt?.queueRevision == expected.queueRevision &&
                             received.cachedPlaybackReceipt?.intent == expected.intent &&
                             received.cachedPlaybackReceipt?.playId == expected.playId)
                        if selectionAccepted, tail.count > receivedTail.count { ack.upcomingTrackIds = tail }
                    }
                    guard self.cachedSyncGeneration == generation, !Task.isCancelled else { return }
                    // A lost acknowledgement can return a newer remote change.
                    guard ack.ownerDeviceId == self.deviceId, ack.ownerEpoch == command.ownerEpoch,
                          ack.queueRevision == (command.expectedRevision ?? -1) + 1,
                          ack.currentTrackId == (command.action == "play" ? command.cachedPrefixIds?.first : command.expectedNext), ack.playing,
                          command.action != "play" || (ack.cachedPlaybackReceipt?.id == command.cachedTransitionId &&
                              ack.cachedPlaybackReceipt?.prefixIds == command.cachedPrefixIds &&
                              ack.cachedPlaybackReceipt?.ownerEpoch == ack.ownerEpoch &&
                              ack.cachedPlaybackReceipt?.queueRevision == ack.queueRevision &&
                              ack.cachedPlaybackReceipt?.currentTrackId == ack.currentTrackId &&
                              ack.cachedPlaybackReceipt?.intent == ack.intent && ack.cachedPlaybackReceipt?.playId == ack.playId) else {
                        self.cachedTransitions = []; self.cachedExpected = [:]; self.cachedBefore = [:]; self.cachedSubmitted = []; self.cachedMutationDependency = nil; self.cachedReconcileRequired = false
                        self.retireCachedControl()
                        self.state = nil; await self.apply(ack)
                        PlaybackDiagnostics.event("cached-transition superseded")
                        return
                    }
                    self.cachedSyncFailures = 0; self.cachedSyncAfter = 0
                    self.cachedTransitions.removeFirst()
                    self.cachedExpected.removeValue(forKey: operation)
                    self.cachedBefore.removeValue(forKey: operation); self.cachedSubmitted.remove(operation)
                    self.cachedConfirmedRevision = ack.queueRevision
                    if self.cachedTransitions.isEmpty {
                        // Same play ID: applying the acknowledgement must not seek,
                        // replay, or replace the local item already making progress.
                        await self.apply(ack)
                        if self.ownsOutput, self.state?.playing == true,
                           self.playbackFailed || self.recovering || self.player.currentItem?.status == .failed {
                            // The server now owns this exact occurrence. Retire
                            // any recovery that inspected its older queue and
                            // permit one fresh streaming attempt for failed bytes.
                            self.cancelRecovery(); self.recoveryUsed = false
                            self.recoverServerRoute()
                        }
                    } else if let projected = ack.applyingPendingTransitions(self.cachedTransitions),
                              projected.currentTrackId == self.state?.currentTrackId,
                              projected.playId == self.state?.playId,
                              projected.queueRevision == self.state?.queueRevision {
                        // Preserve the audible item while incorporating the newly
                        // authorized tail behind the still-pending local transitions.
                        self.mergeState(projected)
                        self.aheadTask?.cancel(); self.aheadTask = nil; self.aheadCompletedRevision = nil
                        self.startReadAhead()
                    } else {
                        // The acknowledged tail no longer admits the local journal.
                        // Stop before sending or playing another stale successor.
                        self.cachedTransitions = []; self.cachedExpected = [:]; self.cachedBefore = [:]; self.cachedSubmitted = []; self.cachedMutationDependency = nil; self.cachedReconcileRequired = true
                        self.retireCachedControl()
                        self.aheadTask?.cancel(); self.aheadTask = nil
                        self.pauseMusicOutput(); self.permission.userPause(); self.cancelRecovery()
                        self.finishNavigation(); self.message = Self.changedQueueMessage
                        self.publishNowPlaying()
                        PlaybackDiagnostics.event("cached-transition tail-changed")
                        return
                    }
                    PlaybackDiagnostics.event("cached-transition acknowledged")
                }
                if self.cachedReconcileRequired {
                    try await self.reconcileRejectedCachedTransition(generation: generation)
                }
                self.startReadAhead()
            } catch {
                guard self.cachedSyncGeneration == generation, !Task.isCancelled else { return }
                self.cachedSyncFailures = min(self.cachedSyncFailures + 1, 5)
                self.cachedSyncAfter = ProcessInfo.processInfo.systemUptime + min(60, 3 * pow(2, Double(self.cachedSyncFailures - 1))) * Double.random(in: 0.8...1.2)
                if case APIError.unsupportedServer = error {
                    self.cachedSyncAfter = ProcessInfo.processInfo.systemUptime + 300
                    return
                }
                if case APIError.rejected(let status, _, _) = error, [400, 404, 409, 422].contains(status),
                   self.recoverNewerUnsentSelectionAfterRejection() { return }
                let selectionRejected: Bool
                if case APIError.rejected(let status, _, _) = error {
                    selectionRejected = self.cachedTransitions.first?.action == "play" && [400, 404, 422].contains(status)
                } else { selectionRejected = false }
                if case APIError.rejected(let status, let code, _) = error,
                   [401, 403, 409].contains(status) || selectionRejected {
                    self.handlePlaybackAccessFailure(error)
                    self.retireCachedControl()
                    // Capture the entire local projection before clearing its journal.
                    // Authentication failures and an unknown conflict never grant resume.
                    if status == 409, code == "playback_changed", let projected = self.state,
                       !self.externalOutput, !self.busy, !self.recovering, !self.playbackFailed,
                       !self.offlinePausePending, !self.pendingPause, self.pendingUserPlaybackRequests == 0,
                       self.permission.allowsPlayback(ownsOutput: self.ownsOutput, serverPlaying: projected.playing, mediaReady: true) {
                        self.cachedResumeCandidate = CachedResumeCandidate(projected: projected,
                            controlRevision: self.controlRevision, selection: self.selectionToken,
                            transitionId: self.cachedTransitions.last?.transitionId)
                    } else { self.cachedResumeCandidate = nil }
                    self.cachedTransitions = []; self.cachedExpected = [:]; self.cachedBefore = [:]; self.cachedSubmitted = []; self.cachedMutationDependency = nil; self.cachedReconcileRequired = true
                    self.permission.beginReconciliation()
                    self.cancelPreparation()
                    self.protectCachedReconciliation()
                    self.pauseMusicOutput(); self.cancelRecovery()
                    self.activationTask?.cancel(); self.activationTask = nil
                    if self.busy || self.preparationSeeking {
                        self.desiredKey = nil; self.loadedKey = nil; self.busy = false; self.preparationSeeking = false
                    }
                    self.finishNavigation()
                    self.message = [401, 403].contains(status) ? Self.accountAccessMessage : "Playback paused while checking the queue."
                    self.publishNowPlaying()
                    PlaybackDiagnostics.event("cached-transition rejected status=\(status)")
                    // One immediate read, never a replayed mutating Next. A failed
                    // read retains the barrier and uses the existing bounded backoff.
                    if status == 409 || selectionRejected {
                        do { try await self.reconcileRejectedCachedTransition(generation: generation) }
                        catch {
                            guard self.cachedSyncGeneration == generation, !Task.isCancelled else { return }
                            PlaybackDiagnostics.event("cached-transition sync-deferred")
                        }
                    }
                } else {
                    PlaybackDiagnostics.event("cached-transition sync-deferred")
                }
            }
        }
    }

    private func reconcileRejectedCachedTransition(generation: UUID) async throws {
        protectCachedReconciliation()
        let protection = preparationGeneration
        defer { if preparationGeneration == protection { finishPreparationBackgroundTask() } }
        let fresh = try await api.state()
        guard cachedSyncGeneration == generation, !Task.isCancelled else { return }
        let candidate = cachedResumeCandidate
        cachedResumeCandidate = nil
        let confirmed = candidate.map {
            $0.controlRevision == controlRevision && $0.selection == selectionToken &&
            !externalOutput && !offlinePausePending && !pendingPause && pendingUserPlaybackRequests == 0 &&
            fresh.confirmsCachedPlayback($0.projected, deviceId: deviceId, transitionId: $0.transitionId)
        } ?? false
        // This task owns the single reconciliation barrier; stop() invalidates its
        // generation. Never restore a permission snapshot over a newer Pause.
        permission.finishReconciliation(confirmed: confirmed)
        cachedReconcileRequired = false
        cachedSyncFailures = 0; cachedSyncAfter = 0
        state = nil
        if confirmed { message = nil } else { message = Self.changedQueueMessage }
        await apply(fresh)
        // Same-item confirmation has no new prepare task. Retain the bounded
        // assertion through activation; a new item has its own preparation token.
        if confirmed, preparationGeneration == protection { await activationTask?.value }
    }

    private func protectCachedReconciliation() {
        guard cachedResumeCandidate != nil, preparationBackgroundTask == .invalid else { return }
        let token = preparationGeneration
        preparationBackgroundTask = backgroundTasks.begin("Verify playback transition") { [weak self] in
            guard let self, self.preparationGeneration == token else { return }
            self.cachedResumeCandidate = nil
            self.permission.userPause()
            self.pauseMusicOutput(); self.finishNavigation()
            self.message = Self.changedQueueMessage
            self.publishNowPlaying()
            self.finishPreparationBackgroundTask()
        }
    }

    private func protectInstalledCache() {
        let installed = player.items() + (soundStage?.standby?.items() ?? []) + (soundTail?.items() ?? [])
        sound.retain(items: installed)
        let identities = Set(installed.map(ObjectIdentifier.init))
        queuedTracks = queuedTracks.filter { identities.contains($0.key) }
        cache.protect(Set(installed.compactMap { ($0.asset as? AVURLAsset)?.url }.filter(\.isFileURL)))
        let urls = Set(installed.compactMap { ($0.asset as? AVURLAsset)?.url })
        downloadedInstalled = downloadedInstalled.filter { _, song in musicDownloads?.url(for: song).map(urls.contains) == true }
        musicDownloads?.protect((downloadedQueue?.songs ?? []) + Array(downloadedInstalled.values))
    }

    // A prepared marker is deliberately not a replayable transition receipt.
    // Restore ignores it and starts paused at the last confirmed checkpoint.
    @MainActor private final class SoundStage {
        let id = UUID()
        let engine: AVQueuePlayer
        let old: AVPlayerItem
        let next: AVPlayerItem
        let file: URL
        let media: MediaItem
        let session: UUID
        let control: Int
        let authorization: Int
        let localID: UUID?
        let localOccurrence: UUID?
        let localVersion: Int
        let localAfter: DownloadedMusicQueue?
        let cached: CachedSuccessor?
        let preferences: NativeSoundPreferences
        let marker: URL
        var standby: AVQueuePlayer?
        var boundary: Any?
        var task: Task<Void, Never>?
        var armed = false
        var background: UIBackgroundTaskIdentifier = .invalid
        init(engine: AVQueuePlayer, old: AVPlayerItem, next: AVPlayerItem, file: URL, media: MediaItem,
             session: UUID, control: Int, authorization: Int, local: DownloadedMusicQueue?, localVersion: Int,
             localAfter: DownloadedMusicQueue?, cached: CachedSuccessor?, preferences: NativeSoundPreferences) {
            self.engine = engine; self.old = old; self.next = next; self.file = file; self.media = media
            self.session = session; self.control = control; self.authorization = authorization
            localID = local?.id; localOccurrence = local?.occurrence; self.localVersion = localVersion
            self.localAfter = localAfter; self.cached = cached; self.preferences = preferences
            marker = file.deletingLastPathComponent().appendingPathComponent(id.uuidString + ".sound-stage")
        }
    }
    @ObservationIgnored private var soundStage: SoundStage?
    @ObservationIgnored private var soundTail: AVQueuePlayer?
    @ObservationIgnored private var soundFade: Task<Void, Never>?
    private var nextSoundAttemptAfter = 0.0
    var soundTransitionPrepared: Bool { soundStage?.armed == true }
    var soundTransitionOverlapping: Bool { soundTail != nil }

    private func pauseMusicOutput() {
        cancelFastForward()
        cancelSoundTransition()
        player.pause()
    }
    private func cancelSoundTransition() {
        if let stage = soundStage {
            soundStage = nil; stage.task?.cancel(); stage.engine.actionAtItemEnd = .pause
            if stage.background != .invalid { backgroundTasks.end(stage.background); stage.background = .invalid }
            if let boundary = stage.boundary { stage.engine.removeTimeObserver(boundary); stage.boundary = nil }
            stage.standby?.pause(); stage.standby?.cancelPendingPrerolls(); stage.standby?.removeAllItems()
            if stage.engine.currentItem === stage.next { stage.engine.pause() }
            else if stage.engine.items().contains(where: { $0 === stage.next }) { stage.engine.remove(stage.next) }
            Task { await SoundTransitionStorage.shared.remove(stage.marker) }
        }
        soundFade?.cancel(); soundFade = nil
        soundTail?.pause(); soundTail?.removeAllItems(); soundTail = nil
        player.volume = 1
    }
    private func soundStageMatches(_ stage: SoundStage, advanced: Bool = false) -> Bool {
        guard soundStage === stage, stage.session == sessionGeneration, stage.control == controlRevision,
              stage.authorization == authorizationRevision, stage.engine === player, !externalOutput,
              stage.preferences == sound.preferences, !busy, !recovering, !preparationSeeking,
              permission.allowsPlayback(ownsOutput: controlsLocalOutput, serverPlaying: currentPlayingIntent, mediaReady: true),
              sleepTimer.choice != .endOfSong, !(sleepTimer.deadline.map { $0 <= Date() } ?? false),
              stage.engine.currentItem === (advanced ? stage.next : stage.old) else { return false }
        if let queue = downloadedQueue {
            guard queue.id == stage.localID, queue.occurrence == stage.localOccurrence, downloadedVersion == stage.localVersion,
                  let next = stage.localAfter?.current, musicDownloads?.file(next) == stage.file else { return false }
        } else {
            guard stage.localID == nil, let plan = stage.cached, let current = state,
                  PlaybackIdentity(current) == PlaybackIdentity(plan.before), current.queueRevision == plan.before.queueRevision,
                  current.intent == plan.before.intent, current.seekIntent == plan.before.seekIntent,
                  current.playing == plan.before.playing, current.repeatMode == plan.before.repeatMode,
                  current.shuffle == plan.before.shuffle, current.upcomingTrackIds == plan.before.upcomingTrackIds,
                  !cachedReconcileRequired, cachedTransitions.count < 63,
                  !commandMutationInFlight || cachedMutationDependency != nil,
                  fileForPlayback(stage.media) == stage.file else { return false }
        }
        return true
    }
    private func validateSoundTransition() {
        if let stage = soundStage, !soundStageMatches(stage, advanced: stage.engine.currentItem === stage.next) { cancelSoundTransition() }
    }
    private func refreshSoundTransition() {
        guard !fastForwarding else { return }
        validateSoundTransition()
        guard soundStage == nil, soundTail == nil, sound.preferences.transition != .off,
              ProcessInfo.processInfo.systemUptime >= nextSoundAttemptAfter,
              controlsLocalOutput, !externalOutput, !busy, !recovering, !preparationSeeking,
              loadedKey != nil, loadedKey != completedKey, isPlaying, !endedInFlight,
              sleepTimer.choice != .endOfSong, let old = player.currentItem,
              old.status == .readyToPlay, player.timeControlStatus == .playing else { return }
        let prefs = sound.preferences
        if prefs.transition == .crossfade && repeatMode == "one" { return }
        var localAfter: DownloadedMusicQueue?, cached: CachedSuccessor?, media: MediaItem?, file: URL?
        if var queue = downloadedQueue, queue.advance(automatic: true), let next = queue.current,
           let verified = musicDownloads?.file(next) {
            localAfter = queue; media = next.media; file = verified
            downloadedInstalled[next.key] = next
        } else if downloadedQueue == nil, let successor = cachedSuccessor(automatic: true) {
            cached = successor; media = successor.media; file = successor.file
        }
        guard let media, let file, file.isFileURL else { return }
        let remaining = old.duration.seconds - old.currentTime().seconds
        if let deadline = sleepTimer.deadline, (!remaining.isFinite || deadline.timeIntervalSinceNow <= remaining) { return }
        nextSoundAttemptAfter = ProcessInfo.processInfo.systemUptime + 2
        let next: AVPlayerItem
        if prefs.transition == .gapless, let installed = player.items().dropFirst().first,
           (installed.asset as? AVURLAsset)?.url == file, installed.status != .failed { next = installed }
        else { next = makeQueuedPlayerItem(file) }
        // The engine is allowed exactly one verified automatic successor.
        for extra in player.items().dropFirst() where extra !== next { player.remove(extra) }
        queuedTracks[ObjectIdentifier(next)] = media.trackId
        let stage = SoundStage(engine: player, old: old, next: next, file: file, media: media,
            session: sessionGeneration, control: controlRevision, authorization: authorizationRevision,
            local: downloadedQueue, localVersion: downloadedVersion, localAfter: localAfter, cached: cached, preferences: prefs)
        soundStage = stage
        if prefs.transition == .crossfade {
            let standby = AVQueuePlayer(); standby.allowsExternalPlayback = false; standby.actionAtItemEnd = .pause
            standby.volume = 0; standby.insert(next, after: nil); stage.standby = standby
        } else if !player.items().contains(where: { $0 === next }) { player.insert(next, after: old) }
        sound.prepare(next, media: media); protectInstalledCache()
        stage.task = Task { [weak self, weak stage] in
            guard let self, let stage else { return }
            guard (try? await next.asset.load(.isPlayable)) == true else {
                if self.soundStage === stage { self.cancelSoundTransition() }; return
            }
            if stage.standby != nil {
                for _ in 0..<500 {
                    guard self.soundStageMatches(stage), !Task.isCancelled, next.status != .failed else {
                        if self.soundStage === stage { self.cancelSoundTransition() }; return
                    }
                    if next.status == .readyToPlay, stage.standby?.status == .readyToPlay { break }
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                }
            }
            guard self.soundStageMatches(stage), next.status != .failed, !Task.isCancelled else {
                if self.soundStage === stage { self.cancelSoundTransition() }; return
            }
            if let standby = stage.standby {
                guard standby.status == .readyToPlay, await standby.preroll(atRate: 1),
                      self.soundStageMatches(stage), !Task.isCancelled else {
                    if self.soundStage === stage { self.cancelSoundTransition() }; return
                }
            }
            let marker = SoundTransitionStorage.Marker(id: stage.id, current: self.currentTrackID ?? 0, next: media.trackId,
                source: media.sourceRevision, localQueue: stage.localID, occurrence: stage.localOccurrence,
                ownerEpoch: stage.cached?.before.ownerEpoch, playID: stage.cached?.before.playId)
            let saved = await SoundTransitionStorage.shared.prepare(marker, at: stage.marker)
            guard saved, self.soundStageMatches(stage), !Task.isCancelled else {
                await SoundTransitionStorage.shared.remove(stage.marker)
                if self.soundStage === stage { self.cancelSoundTransition() }; return
            }
            if prefs.transition == .gapless {
                let items = stage.engine.items()
                guard items.count == 2, items.first === stage.old, items.last === stage.next else {
                    self.cancelSoundTransition(); return
                }
            }
            stage.armed = true
            if prefs.transition == .gapless { stage.engine.actionAtItemEnd = .advance }
            else { self.armCrossfade(stage) }
        }
    }
    private func armCrossfade(_ stage: SoundStage) {
        let length = stage.old.duration.seconds
        guard length.isFinite, length > 1, soundStageMatches(stage) else { cancelSoundTransition(); return }
        let seconds = min(stage.preferences.crossfadeSeconds, length / 2)
        let target = length - seconds
        if stage.old.currentTime().seconds >= target { beginCrossfade(stage); return }
        stage.boundary = stage.engine.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: target, preferredTimescale: 600))], queue: .main) { [weak self, weak stage] in
            MainActor.assumeIsolated { if let self, let stage { self.beginCrossfade(stage) } }
        }
    }
    private func beginCrossfade(_ stage: SoundStage) {
        guard stage.armed, soundStageMatches(stage), stage.engine.timeControlStatus == .playing,
              let incoming = stage.standby, incoming.currentItem === stage.next, stage.next.status == .readyToPlay else {
            cancelSoundTransition(); return
        }
        let seconds = min(stage.preferences.crossfadeSeconds, stage.old.duration.seconds - stage.old.currentTime().seconds)
        guard seconds.isFinite, seconds > 0.25,
              !(sleepTimer.deadline.map { $0.timeIntervalSinceNow <= seconds } ?? false) else { cancelSoundTransition(); return }
        soundStage = nil; stage.task = nil
        if let boundary = stage.boundary { stage.engine.removeTimeObserver(boundary); stage.boundary = nil }
        if let observer = timeObserver { stage.engine.removeTimeObserver(observer); timeObserver = nil }
        statusObservation = nil; currentObservation = nil; itemObservation = nil
        player = incoming; stage.standby = nil; installTimeObserver()
        if systemSession.replacePlayer(player) { nowPlayingGate = NowPlayingUpdateGate(); configureSystemControls() }
        guard commitSoundTransition(stage) else {
            incoming.pause(); incoming.removeAllItems(); stage.engine.pause(); stage.engine.removeAllItems()
            Task { await SoundTransitionStorage.shared.remove(stage.marker) }; return
        }
        soundTail = stage.engine; protectInstalledCache()
        let session = sessionGeneration, revision = controlRevision, authorization = authorizationRevision
        let occurrence = downloadedQueue?.occurrence, key = loadedKey, started = ProcessInfo.processInfo.systemUptime
        soundFade = Task { [weak self, weak incoming] in
            guard let self, let incoming else { return }
            while !Task.isCancelled {
                guard self.player === incoming, self.sessionGeneration == session, self.controlRevision == revision,
                      self.authorizationRevision == authorization, self.loadedKey == key,
                      self.downloadedQueue?.occurrence == occurrence, !self.externalOutput,
                      self.permission.allowsPlayback(ownsOutput: self.controlsLocalOutput, serverPlaying: self.currentPlayingIntent, mediaReady: true) else { break }
                if self.checkSleepTimer() { break }
                let fraction = min(1, (ProcessInfo.processInfo.systemUptime - started) / seconds)
                incoming.volume = Float(fraction); stage.engine.volume = Float(1 - fraction)
                if fraction >= 1 { break }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
            }
            stage.engine.pause(); stage.engine.removeAllItems()
            if self.soundTail === stage.engine { self.soundTail = nil; self.soundFade = nil }
            if self.player === incoming { incoming.volume = 1 }
            self.protectInstalledCache()
        }
    }
    private func handlePreparedGaplessEnd(_ identity: ObjectIdentifier?) -> Bool {
        guard let stage = soundStage, stage.armed, stage.preferences.transition == .gapless,
              identity == ObjectIdentifier(stage.old), soundStageMatches(stage) else { return false }
        if checkSleepTimer(songEnded: true) { return true }
        // End and current-item notifications have no guaranteed ordering. The
        // prepared arm owns this end; the ordinary EOF path must not also consume
        // it. Usually KVO adopts immediately. A short, fenced fallback advances
        // the already queued item if the engine keeps the ended item installed.
        stage.task?.cancel()
        if stage.background == .invalid {
            stage.background = backgroundTasks.begin("Finish prepared song transition") { [weak self, weak stage] in
                guard let self, let stage, self.soundStage === stage else { return }
                self.pauseMusicOutput(); self.permission.userPause(); self.completedKey = self.loadedKey
                self.message = "Couldn’t continue to the next song. Tap Next to retry."
            }
        }
        stage.task = Task { [weak self, weak stage] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let stage, self.soundStage === stage, stage.armed, !Task.isCancelled else { return }
            if self.checkSleepTimer(songEnded: true) { return }
            if stage.engine.currentItem === stage.old, self.soundStageMatches(stage) {
                stage.engine.actionAtItemEnd = .pause
                stage.engine.advanceToNextItem()
            }
            self.adoptSoundTransitionIfNeeded()
        }
        return true
    }
    private func adoptSoundTransitionIfNeeded() {
        guard let stage = soundStage, stage.engine.currentItem === stage.next else { return }
        guard stage.armed, stage.preferences.transition == .gapless, soundStageMatches(stage, advanced: true) else {
            cancelSoundTransition(); return
        }
        soundStage = nil; stage.task = nil; stage.engine.actionAtItemEnd = .pause
        _ = commitSoundTransition(stage)
    }
    @discardableResult private func commitSoundTransition(_ stage: SoundStage) -> Bool {
        Task { await SoundTransitionStorage.shared.remove(stage.marker) }
        if stage.background != .invalid { backgroundTasks.end(stage.background); stage.background = .invalid }
        if let after = stage.localAfter, let song = after.current {
            downloadedQueue = after; downloadedVersion += 1
            let key = "download:\(after.id):\(after.occurrence)"
            loadedKey = key; desiredKey = key; completedKey = nil; loadedProfile = "original"
            track = song.track; position = 0; duration = song.durationSeconds ?? 0
            artwork = nil; receiverArtwork = nil; systemArtwork = nil; refreshArtwork(); updateReceiverMetadata()
            resetProgressClock(); playbackFailed = false; message = nil; player.play()
            protectInstalledCache(); publishNowPlaying(); persistMusicCheckpoint(force: true)
            Task { await reconcileDownloadedMusic(report: true) }
            return true
        }
        guard let plan = stage.cached,
              advanceCachedSuccessor(prepared: plan, installed: stage.next, transitionID: stage.id.uuidString.lowercased()) else { return false }
        synchronizeCachedTransitions(); return true
    }

    private func soundMedia(_ url: URL) -> MediaItem? {
        if let song = downloadedInstalled.values.first(where: { musicDownloads?.file($0) == url }) { return song.media }
        return mediaWindow.values.first { media in
            cache.file(for: media) == url || musicDownloads?.song(for: media).flatMap({ musicDownloads?.file($0) }) == url ||
            (!url.isFileURL && url.path == "/api/v1/stream/\(media.trackId)")
        }
    }
    private func makePlayerItem(_ url: URL) -> AVPlayerItem {
        let item = itemFactory(url)
        if sound.preferences.needsAudioTap { sound.prepare(item, media: sound.preferences.normalization == .off ? nil : soundMedia(url)) }
        return item
    }
    private func makeQueuedPlayerItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        if sound.preferences.needsAudioTap { sound.prepare(item, media: sound.preferences.normalization == .off ? nil : soundMedia(url)) }
        return item
    }
    private func refreshSoundProcessing() {
        for item in player.items() + (soundStage?.standby?.items() ?? []) + (soundTail?.items() ?? []) {
            let url = (item.asset as? AVURLAsset)?.url
            sound.prepare(item, media: sound.preferences.normalization == .off ? nil : url.flatMap { soundMedia($0) })
        }
    }
    private func fileForPlayback(_ media: MediaItem) -> URL? {
        if let file = cache.file(for: media) { return file }
        guard let downloads = musicDownloads, let song = downloads.song(for: media), let file = downloads.file(song) else { return nil }
        downloadedInstalled[song.key] = song
        downloads.protect((downloadedQueue?.songs ?? []) + Array(downloadedInstalled.values))
        return file
    }

    func playDownloaded(_ collection: MusicDownloadCollection, startingKey: String? = nil, shuffled: Bool = false) async {
        PlaybackDiagnostics.event("downloaded-playback-start stage=begin files=\(collection.songs.count)")
        adoptSoundTransitionIfNeeded(); cancelSoundTransition()
        guard let downloads = musicDownloads else {
            PlaybackDiagnostics.event("downloaded-playback-failed stage=storage reason=unavailable")
            return
        }
        guard !permission.authorizationRevoked else {
            PlaybackDiagnostics.event("downloaded-playback-failed stage=begin reason=authentication")
            message = Self.accountAccessMessage; return
        }
        onUserPlaybackIntent?(); onExplicitMusic?(); externalOutput = false
        explicitPlaybackIntent = UUID(); startAdmission = UUID(); controlRevision += 1
        selectionToken = UUID(); pendingLocalStarts.removeAll()
        let requestedSession = sessionGeneration, requestedRevision = controlRevision, requestedIntent = explicitPlaybackIntent
        guard let authentication = try? await api.sessionScope() else {
            PlaybackDiagnostics.event("downloaded-playback-failed stage=begin reason=authentication")
            return
        }
        await downloads.configure()
        PlaybackDiagnostics.event("downloaded-playback-start stage=storage files=\(downloads.readyCount(collection))")
        guard authentication == (try? await api.sessionScope()), sessionGeneration == requestedSession,
              controlRevision == requestedRevision, explicitPlaybackIntent == requestedIntent, !Task.isCancelled else { return }
        persistMusicCheckpoint(force: true)
        let ready = collection.songs.filter { downloads.isReady($0) }
        let readyByKey = Dictionary(ready.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var queue: DownloadedMusicQueue
        var initialPosition = 0.0
        if startingKey == nil, !shuffled, let checkpoint = downloads.savedPlayback,
           checkpoint.queue.collectionId == collection.id,
           let restored = checkpoint.queue.refreshingReleaseYears(from: readyByKey) {
            queue = restored; queue.setPlaying(true); initialPosition = checkpoint.position
        } else if let fresh = try? DownloadedMusicQueue(collection: collection, readySongs: ready, startingKey: startingKey, shuffled: shuffled) {
            queue = fresh
        } else {
            PlaybackDiagnostics.event("downloaded-playback-failed stage=selection reason=not-cached")
            message = "Download this song before playing it on this device."; return
        }
        guard
              let current = queue.current, downloads.file(current) != nil else {
            PlaybackDiagnostics.event("downloaded-playback-failed stage=local-open reason=file-missing")
            message = "Download this song before playing it on this device."; return
        }
        let witnessed = !commandInFlight && !reconciling && cachedTransitions.isEmpty && cachedSyncTask == nil &&
            downloadedSyncTask == nil && !cachedReconcileRequired && !restoredCacheEligibility ? state : nil
        let startSnapshot = state
        cancelRecovery(); cancelPreparation(); prepareTask = nil; activationTask?.cancel(); activationTask = nil
        resumeCheckpoint = nil; seekCheckpoint = nil; pendingSeekRecovery = false; preparationSeeking = false
        downloadedLoadTask?.cancel(); downloadedSyncTask?.cancel(); downloadedSyncTask = nil
        cachedSyncGeneration = UUID(); cachedSyncTask?.cancel(); cachedSyncTask = nil
        cachedTransitions = []; cachedBefore = [:]; cachedExpected = [:]; cachedSubmitted = []
        cachedReconcileRequired = false; cachedResumeCandidate = nil; retireCachedControl(); invalidateMusicCheckpoint()
        aheadTask?.cancel(); aheadTask = nil; aheadGeneration = UUID(); cache.pausePrefetch()
        sleepTimer.cancel(); downloadedQueue = queue; downloadedVersion = 1; downloadedBoundVersion = -1
        downloadedBase = witnessed; downloadedStartSnapshot = startSnapshot
        downloadedPending = nil; downloadedSyncConflict = false; downloadedSyncAfter = 0
        permission = PlaybackPermission(); downloadedInstalled[current.key] = current
        downloads.protect(queue.songs + Array(downloadedInstalled.values))
        Task { await remoteActivity.stop() }
        await loadDownloadedCurrent(position: initialPosition, explicit: true)
    }
    private func leaveDownloadedPlayback(retainInstalled: Bool = false, cancelSynchronization: Bool = true) {
        guard downloadedQueue != nil || downloadedLoadTask != nil else { return }
        persistMusicCheckpoint(force: true)
        downloadedLoadGeneration = UUID(); downloadedLoadTask?.cancel(); downloadedLoadTask = nil
        if cancelSynchronization { downloadedSyncTask?.cancel() }
        downloadedSyncTask = nil; downloadedPending = nil; downloadedBase = nil; downloadedStartSnapshot = nil
        downloadedQueue = nil; downloadedBoundVersion = -1; downloadedSyncConflict = false; sleepTimer.cancel()
        if !retainInstalled { pauseMusicOutput(); player.removeAllItems(); downloadedInstalled = [:] }
        protectInstalledCache()
    }
    private func loadDownloadedCurrent(position target: Double, explicit: Bool, forceReplacement: Bool = false) async {
        guard let queue = downloadedQueue, let song = queue.current, let file = musicDownloads?.file(song),
              !permission.authorizationRevoked else { failDownloadedItem(); return }
        downloadedLoadTask?.cancel()
        if !forceReplacement { downloadedRecoveryUsed = false }
        downloadedStableSince = nil
        let operation = UUID(); downloadedLoadGeneration = operation
        let session = sessionGeneration, occurrence = queue.occurrence
        busy = true; playbackFailed = false; message = nil
        let priority = beginPlaybackPriority(retainingActiveDownload: false)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.endUncommittedPlaybackPriority(priority)
                if self.downloadedLoadGeneration == operation { self.downloadedLoadTask = nil; self.busy = false }
            }
            @MainActor func current() -> Bool {
                self.sessionGeneration == session && self.downloadedQueue?.id == queue.id && self.downloadedQueue?.occurrence == occurrence &&
                    self.downloadedLoadGeneration == operation && !self.permission.authorizationRevoked && !self.externalOutput && !Task.isCancelled
            }
            do {
                if explicit && self.downloadedQueue?.playing == true {
                    PlaybackDiagnostics.event("downloaded-playback-start stage=preparation source=system")
                    await self.deactivationTask?.value
                    guard current() else { return }
                    try await self.audioSession.activate()
                    guard current() else { return }
                    self.permission.userPlayAfterSessionActivation()
                }
                guard current() else { return }
                PlaybackDiagnostics.event("downloaded-playback-start stage=local-open")
                let key = "download:\(queue.id):\(occurrence)"
                let item: AVPlayerItem
                if !forceReplacement, self.loadedKey == key, let installed = self.player.currentItem, (installed.asset as? AVURLAsset)?.url == file,
                   installed.status != .failed { item = installed; self.pauseMusicOutput() }
                else {
                    if self.player.status == .failed { self.resetPlayerEngine() }
                    item = self.makePlayerItem(file)
                    self.pauseMusicOutput(); self.player.removeAllItems(); self.queuedTracks = [ObjectIdentifier(item): song.id]
                    self.downloadedInstalled[song.key] = song; self.player.insert(item, after: nil)
                }
                self.loadedKey = key; self.desiredKey = key; self.completedKey = nil; self.loadedProfile = "original"
                self.track = song.track; self.position = max(0, target); self.duration = song.durationSeconds ?? 0
                self.artwork = nil; self.receiverArtwork = nil; self.systemArtwork = nil; self.refreshArtwork()
                self.protectInstalledCache(); self.updateReceiverMetadata()
                try await self.readyAndSeek(item, position: max(0, target))
                guard current(), self.player.currentItem === item else { return }
                PlaybackDiagnostics.event("downloaded-playback-ready stage=local-open cached=true")
                self.busy = false; self.preparationSeeking = false; self.playbackFailed = false; self.resetProgressClock()
                if self.permission.allowsPlayback(ownsOutput: true, serverPlaying: self.downloadedQueue?.playing == true, mediaReady: true) { self.player.play() }
                self.refreshOutput(trigger: "downloaded-playback"); self.publishNowPlaying(); self.handPlaybackPriorityToMedia(priority)
                await self.reconcileDownloadedMusic(report: true)
            } catch {
                guard current(), !RequestCancellation.matches(error) else { return }
                PlaybackDiagnostics.event("downloaded-playback-failed stage=preparation \(DiagnosticError.fields(error))")
                self.failDownloadedItem()
            }
        }
        downloadedLoadTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if !Task.isCancelled { persistMusicCheckpoint(force: true) }
    }
    private func pauseDownloadedMusic(synchronize: Bool = true) {
        guard downloadedQueue != nil else { return }
        downloadedLoadGeneration = UUID(); downloadedLoadTask?.cancel(); downloadedLoadTask = nil
        pauseMusicOutput(); player.currentItem?.cancelPendingSeeks(); permission.userPause()
        downloadedQueue?.setPlaying(false); downloadedVersion += 1; controlRevision += 1; busy = false
        endPlaybackPriority(); publishNowPlaying()
        persistMusicCheckpoint(force: true)
        if synchronize { Task { await reconcileDownloadedMusic(report: true) } }
    }
    private func failDownloadedItem() {
        guard downloadedQueue != nil else { return }
        pauseMusicOutput(); permission.userPause(); downloadedQueue?.setPlaying(false); downloadedVersion += 1
        busy = false; playbackFailed = true; endPlaybackPriority()
        message = "This downloaded song couldn’t play. Try it again or choose another downloaded song."
        publishNowPlaying()
    }
    private func finishDownloadedSong() {
        guard let queue = downloadedQueue, queue.playing,
              permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true) else { return }
        if checkSleepTimer(songEnded: true) { return }
        completedKey = loadedKey
        guard downloadedQueue?.advance(automatic: true) == true else {
            pauseDownloadedMusic(); return
        }
        downloadedVersion += 1
        let session = sessionGeneration, revision = controlRevision, queueID = downloadedQueue?.id, occurrence = downloadedQueue?.occurrence
        Task {
            guard sessionGeneration == session, controlRevision == revision, downloadedQueue?.id == queueID,
                  downloadedQueue?.occurrence == occurrence, !Task.isCancelled else { return }
            await loadDownloadedCurrent(position: 0, explicit: false)
        }
    }
    private func downloadedControl(_ action: String, seek: Double? = nil, automatic: Bool = false,
                                   shuffle: Bool? = nil, mode: String? = nil, index: Int? = nil, from: Int? = nil, to: Int? = nil) async {
        guard downloadedQueue != nil else { return }
        if !automatic { onUserPlaybackIntent?(); explicitPlaybackIntent = UUID(); controlRevision += 1 }
        if action == "pause" { pauseDownloadedMusic(); return }
        if permission.authorizationRevoked {
            guard ["resume", "takeover"].contains(action) else { return }
            let session = sessionGeneration, revision = controlRevision, authorization = authorizationRevision, queueID = downloadedQueue?.id
            do {
                _ = try await api.state()
                guard sessionGeneration == session, controlRevision == revision, authorizationRevision == authorization,
                      downloadedQueue?.id == queueID, !Task.isCancelled else { return }
                permission.confirmAuthorization()
            } catch {
                _ = handlePlaybackAccessFailure(error)
                return
            }
        }
        if externalOutput { onExplicitMusic?(); externalOutput = false }
        switch action {
        case "resume", "takeover":
            downloadedQueue?.setPlaying(true); downloadedVersion += 1
            if completedKey == loadedKey {
                if downloadedQueue?.advance() != true, let key = downloadedQueue?.current?.key { _ = downloadedQueue?.jump(to: key) }
                position = 0
            }
            await loadDownloadedCurrent(position: position, explicit: true)
        case "next":
            if downloadedQueue?.advance(automatic: automatic) == true {
                downloadedVersion += 1; await loadDownloadedCurrent(position: 0, explicit: !automatic)
            } else { pauseDownloadedMusic() }
        case "previous":
            if position > 3 { downloadedVersion += 1; await loadDownloadedCurrent(position: 0, explicit: !automatic) }
            else { downloadedQueue?.previous(); downloadedVersion += 1; await loadDownloadedCurrent(position: 0, explicit: !automatic) }
        case "seek":
            guard let seek, seek.isFinite else { return }
            downloadedVersion += 1; await loadDownloadedCurrent(position: timeline.duration.map { min($0, max(0, seek)) } ?? max(0, seek), explicit: false)
        case "shuffle":
            // Compute the toggle before opening the queue's mutating access.
            // shuffleEnabled also reads downloadedQueue; evaluating it as an
            // inout argument traps under Swift's runtime exclusivity checks.
            let enabled = shuffle ?? !shuffleEnabled
            downloadedQueue?.setShuffle(enabled); downloadedVersion += 1
        case "repeat": _ = downloadedQueue?.setRepeat(mode ?? "off"); downloadedVersion += 1
        case "queue_jump":
            if let index, let queue = downloadedQueue, queue.songs.indices.contains(index), downloadedQueue?.jump(to: queue.songs[index].key) == true {
                downloadedVersion += 1; await loadDownloadedCurrent(position: 0, explicit: true)
            }
        case "remove":
            if let index, let queue = downloadedQueue {
                let target = queue.index + 1 + index
                if queue.songs.indices.contains(target) { _ = downloadedQueue?.remove(queue.songs[target].key); downloadedVersion += 1; protectInstalledCache() }
            }
        case "reorder":
            if let from, let to, let queue = downloadedQueue {
                let start = queue.index + 1 + from, end = queue.index + 1 + to
                if queue.songs.indices.contains(start), queue.songs.indices.contains(end) {
                    var keys = queue.songs.map(\.key); let moved = keys.remove(at: start); keys.insert(moved, at: end)
                    let before = end + 1 < keys.count ? keys[end + 1] : nil
                    _ = downloadedQueue?.move(moved, before: before); downloadedVersion += 1
                }
            }
        default: return
        }
        if let queue = downloadedQueue { sleepTimer.validateLocal(session: queue.id, occurrence: queue.occurrence) }
        publishNowPlaying(); await reconcileDownloadedMusic(report: true)
    }
    func keepDownloadedPlaybackHere() async {
        guard let id = downloadedQueue?.id, downloadedSyncTask == nil else { return }
        let session = sessionGeneration, revision = controlRevision, authorization = authorizationRevision
        do {
            let fresh = try await api.state()
            guard downloadedQueue?.id == id, sessionGeneration == session, controlRevision == revision,
                  authorizationRevision == authorization, !Task.isCancelled else { return }
            state = fresh; downloadedBase = fresh; downloadedPending = nil; downloadedSyncConflict = false
            downloadedStartSnapshot = nil
            downloadedBoundVersion = -1; downloadedSyncAfter = 0
            await reconcileDownloadedMusic(report: true)
        } catch {
            if handlePlaybackAccessFailure(error) { return }
            if case APIError.signInRequired = error { revokePlaybackAuthorization() }
        }
    }
    func followDownloadedPlaybackElsewhere() async {
        guard let queueID = downloadedQueue?.id else { return }
        let session = sessionGeneration, revision = controlRevision
        do {
            let fresh = try await api.state()
            guard downloadedQueue?.id == queueID, sessionGeneration == session, controlRevision == revision, !Task.isCancelled else { return }
            leaveDownloadedPlayback(retainInstalled: true)
            await apply(fresh)
        } catch {
            if case APIError.signInRequired = error { revokePlaybackAuthorization(); return }
            if !handlePlaybackAccessFailure(error), downloadedQueue?.id == queueID {
                message = "Can’t reach the other device. Downloaded music is still available here."
            }
        }
    }
    private func adoptDownloadedServerChange(base: PlaybackState, version: Int) async throws {
        guard let before = downloadedQueue else { return }
        let session = sessionGeneration
        let snapshot = try await api.downloadedPlaybackState(), fresh = snapshot.playback
        guard downloadedQueue?.id == before.id, sessionGeneration == session, !Task.isCancelled else { return }
        guard downloadedVersion == version, downloadedBoundVersion == version, downloadedPending == nil else {
            downloadedBase = nil; downloadedBoundVersion = -1; downloadedSyncConflict = true; return
        }
        guard fresh.serverTime >= base.serverTime, fresh.queueRevision >= base.queueRevision else { return }
        if downloadedStateMatches(fresh, base), fresh.upcomingTrackIds == base.upcomingTrackIds,
           snapshot.queueId == before.id, snapshot.occurrenceId == before.occurrence {
            downloadedBase = fresh; state = fresh; return
        }
        if fresh.ownerDeviceId != deviceId || fresh.ownerEpoch != base.ownerEpoch ||
            fresh.context?.kind != "downloads" || fresh.context?.id != before.collectionId || snapshot.queueId != before.id {
            // A fully synchronized local output follows a newer authenticated
            // controller selection/takeover. Offline unsent intent never enters
            // this path; it requires the explicit choice above instead.
            leaveDownloadedPlayback(retainInstalled: true, cancelSynchronization: false)
            await apply(fresh); return
        }
        guard let id = fresh.currentTrackId, let occurrence = snapshot.occurrenceId,
              let selection = musicDownloads?.savedSongs([id] + (fresh.upcomingTrackIds ?? []), preferring: before.songs) else {
            leaveDownloadedPlayback(retainInstalled: true, cancelSynchronization: false)
            await apply(fresh); return
        }
        var local = before
        guard local.adoptServerQueue(selection, occurrence: occurrence, playing: fresh.playing,
                                    shuffle: fresh.shuffle ?? false, repeatMode: fresh.repeatMode ?? "off") else { return }
        let newOccurrence = before.occurrence != occurrence
        let seek = fresh.seekIntent != base.seekIntent
        downloadedQueue = local; downloadedVersion += 1; downloadedBoundVersion = downloadedVersion
        downloadedBase = fresh; state = fresh; downloadedSyncConflict = false
        sleepTimer.validateLocal(session: local.id, occurrence: local.occurrence)
        if !fresh.playing {
            downloadedLoadGeneration = UUID(); downloadedLoadTask?.cancel(); downloadedLoadTask = nil
            pauseMusicOutput(); permission.userPause(); busy = false; endPlaybackPriority()
        } else if !base.playing, fresh.intent > base.intent, permission.enabled, !permission.interrupted {
            permission.userPlay()
        }
        if newOccurrence || seek { await loadDownloadedCurrent(position: max(0, fresh.seekTargetSeconds), explicit: false) }
        else { playIfAllowed() }
        protectInstalledCache(); publishNowPlaying(); persistMusicCheckpoint(force: true)
    }
    private func downloadedStateMatches(_ update: PlaybackState, _ base: PlaybackState) -> Bool {
        update.ownerDeviceId == base.ownerDeviceId && update.ownerEpoch == base.ownerEpoch &&
        update.currentTrackId == base.currentTrackId && update.queueRevision == base.queueRevision &&
        update.intent == base.intent && update.playId == base.playId && update.seekIntent == base.seekIntent &&
        update.playing == base.playing
    }
    private var downloadedObservation: String {
        permission.interrupted ? "interrupted" : playbackFailed ? "failed" :
        (isPlaying && progressVerifiedKey == loadedKey ? "playing" : showsPauseControl ? "buffering" : "paused")
    }
    private func reconcileDownloadedMusic(report: Bool) async {
        guard let queue = downloadedQueue, !externalOutput, downloadedSyncTask == nil,
              ProcessInfo.processInfo.systemUptime >= downloadedSyncAfter else { return }
        let queueID = queue.id, session = sessionGeneration
        downloadedSyncTask = Task { [weak self] in
            guard let self else { return }
            var followup = false
            defer {
                if self.downloadedQueue?.id == queueID, self.sessionGeneration == session {
                    self.downloadedSyncTask = nil
                    if followup { Task { await self.reconcileDownloadedMusic(report: true) } }
                }
            }
            @MainActor func current() -> Bool { self.downloadedQueue?.id == queueID && self.sessionGeneration == session && !self.externalOutput && !Task.isCancelled }
            do {
                guard let local = self.downloadedQueue else { return }
                if self.downloadedPending == nil, let base = self.downloadedBase, self.downloadedBoundVersion != self.downloadedVersion {
                    let request = try DownloadedPlaybackRequest(deviceId: self.deviceId, deviceName: UIDevice.current.model, expected: base,
                        queue: local, position: min(86400, max(0, self.position)), duration: min(86400, max(0, self.duration)),
                        playing: local.playing && (!self.permission.needsUserResume || self.permission.interrupted),
                        output: self.audioSession.outputName, observed: self.downloadedObservation)
                    self.downloadedPending = (request, self.downloadedVersion)
                }
                if let pending = self.downloadedPending {
                    let accepted = try await self.api.reconcileDownloadedPlayback(pending.request)
                    guard current() else { return }
                    self.downloadedBase = accepted; self.state = accepted; self.downloadedPending = nil
                    self.downloadedStartSnapshot = nil
                    self.downloadedBoundVersion = pending.version; self.downloadedSyncConflict = false
                    self.downloadedSyncAfter = 0; followup = self.downloadedVersion != pending.version
                } else if let base = self.downloadedBase, self.downloadedBoundVersion >= 0 {
                    let version = self.downloadedVersion
                    if !report {
                        let changed = try await self.api.state()
                        guard current() else { return }
                        if self.downloadedStateMatches(changed, base) {
                            self.downloadedBase = PlaybackState.merging(changed, into: base); self.state = self.downloadedBase
                            return
                        }
                        try await self.adoptDownloadedServerChange(base: base, version: version)
                        return
                    }
                    var heartbeat = PlaybackCommand(action: "heartbeat", deviceId: self.deviceId)
                    heartbeat.ownerEpoch = base.ownerEpoch; heartbeat.intent = base.intent; heartbeat.expectedCurrent = base.currentTrackId
                    heartbeat.position = min(86400, max(0, self.position)); heartbeat.duration = min(86400, max(0, self.duration))
                    heartbeat.observed = self.downloadedObservation
                    heartbeat.reportSeq = self.heartbeatSequence.next()
                    UserDefaults.standard.set(heartbeat.reportSeq!, forKey: "arrify.native.heartbeat-sequence")
                    heartbeat.profile = "original"; heartbeat.output = self.audioSession.outputName
                    let update = try await self.api.command(heartbeat)
                    guard current() else { return }
                    guard self.downloadedStateMatches(update, base) else {
                        try await self.adoptDownloadedServerChange(base: base, version: version); return
                    }
                    self.downloadedBase = PlaybackState.merging(update, into: base); self.state = self.downloadedBase
                } else {
                    let fresh = try await self.api.state()
                    guard current() else { return }
                    self.state = fresh
                    if self.downloadedBase == nil {
                        let unchangedHere = fresh.ownerDeviceId == self.deviceId &&
                            (self.downloadedStartSnapshot.map { self.downloadedStateMatches(fresh, $0) } ?? true)
                        if !self.downloadedSyncConflict, fresh.ownerDeviceId == nil || unchangedHere {
                            // Local files start immediately, even during a refresh.
                            // Bind an unchanged owner on this phone with the usual
                            // server precondition; never take over a different owner.
                            self.downloadedBase = fresh; followup = true
                            PlaybackDiagnostics.event("downloaded-sync-bootstrap local=\(unchangedHere)")
                        } else {
                            self.downloadedSyncConflict = true
                            PlaybackDiagnostics.event("downloaded-sync-conflict reason=conflict local=\(fresh.ownerDeviceId == self.deviceId)")
                        }
                    }
                }
                let connection = await self.api.connection()
                guard current() else { return }
                self.serverConnection = connection; self.connectionInterrupted = false
            } catch {
                guard current(), !RequestCancellation.matches(error) else { return }
                if self.handlePlaybackAccessFailure(error) { return }
                if case APIError.signInRequired = error { self.revokePlaybackAuthorization(); return }
                if case APIError.rejected(let status, _, _) = error, status == 409 {
                    if let base = self.downloadedBase, self.downloadedPending == nil,
                       self.downloadedBoundVersion == self.downloadedVersion {
                        do { try await self.adoptDownloadedServerChange(base: base, version: self.downloadedVersion); return }
                        catch { if self.handlePlaybackAccessFailure(error) { return } }
                    }
                    self.downloadedBase = nil; self.downloadedPending = nil; self.downloadedBoundVersion = -1; self.downloadedSyncConflict = true
                    self.downloadedStartSnapshot = nil
                    PlaybackDiagnostics.event("downloaded-sync-conflict reason=http-409")
                }
                let unsupported: Bool
                if case APIError.rejected(let status, _, _) = error { unsupported = [404, 405].contains(status) } else { unsupported = false }
                self.downloadedSyncAfter = ProcessInfo.processInfo.systemUptime + (unsupported ? 60 : 3)
                let connection = await self.api.connection()
                if current() { self.serverConnection = connection }
            }
        }
    }
    private func synchronizeQueuedItems() {
        let expected = state?.repeatMode == "one" ? [] : Array((state?.upcomingTrackIds ?? []).prefix(3))
        let queued = Array(player.items().dropFirst())
        if queued.map({ queuedTracks[ObjectIdentifier($0)] }) != Array(expected.prefix(queued.count)).map({ Optional($0) }) {
            for item in queued { player.remove(item); queuedTracks.removeValue(forKey: ObjectIdentifier(item)) }
            protectInstalledCache()
        }
    }
    private func enqueueAhead(_ manifest: Manifest, expectedRevision: Int? = nil) async throws {
        guard soundStage == nil else { return }
        let revision = expectedRevision ?? manifest.queueRevision
        guard state?.queueRevision == revision, player.currentItem != nil, !endedInFlight else { return }
        // currentItem KVO does not fire when a future item is appended. Protect
        // those URLs synchronously before a settings change can trim the cache.
        defer { protectInstalledCache() }
        synchronizeQueuedItems()
        let next = state?.repeatMode == "one" ? [] : Array((state?.upcomingTrackIds ?? []).prefix(3))
        let count = max(0, player.items().count - 1)
        for id in next.dropFirst(count) {
            guard let media = manifest.items.first(where: { $0.trackId == id }) else { break }
            let url: URL
            if let file = fileForPlayback(media) { url = file } else { break }
            guard !Task.isCancelled, ownsOutput, state?.ownerEpoch == manifest.ownerEpoch, state?.queueRevision == revision else { return }
            let item = makeQueuedPlayerItem(url)
            if player.canInsert(item, after: player.items().last) {
                queuedTracks[ObjectIdentifier(item)] = id; player.insert(item, after: player.items().last)
            }
        }
    }
    /// Refresh only future media; retain the current output and queue fences.
    func refreshCachedSuccessors(_ manifest: Manifest, expectedRevision: Int) async throws {
        guard state?.queueRevision == expectedRevision, state?.ownerEpoch == manifest.ownerEpoch,
              ownsOutput, !endedInFlight else { return }
        defer { protectInstalledCache() }
        for queued in player.items().dropFirst() {
            if let id = queuedTracks[ObjectIdentifier(queued)],
               let media = manifest.items.first(where: { $0.trackId == id }),
               let file = fileForPlayback(media),
               (queued.status == .failed || (queued.asset as? AVURLAsset)?.url != file) {
                player.remove(queued); queuedTracks.removeValue(forKey:ObjectIdentifier(queued))
            }
        }
        try await enqueueAhead(manifest,expectedRevision:expectedRevision)
    }
    private func replenishRequestedSuccessor(priority: UUID, session: UUID, revision: Int) async {
        guard let expected = state, let id = expected.upcomingTrackIds?.first,
              expected.advancingCached(to: id, automatic: false) != nil,
              !cachedTransitions.isEmpty, cachedConfirmedRevision != nil,
              mediaWindow[id].flatMap({ fileForPlayback($0) }) == nil else { return }
        func isCurrent() -> Bool {
            playbackPriority?.token == priority && playbackPriority?.target == nil &&
                sessionGeneration == session && controlRevision == revision && navigationPending &&
                !pendingPause && !externalOutput && !busy && !recovering && !playbackFailed &&
                ownsOutput && permission.enabled && state?.playing == true &&
                state?.ownerEpoch == expected.ownerEpoch && state?.currentTrackId == expected.currentTrackId &&
                state?.playId == expected.playId && state?.queueRevision == expected.queueRevision &&
                state?.upcomingTrackIds?.first == id && !Task.isCancelled
        }
        // Retry admission is bounded independently of the existing network-call
        // timeout. Real transfer failures retain their longer cache cooldown;
        // only short intentional deferrals/preparation are retried here.
        let retryDeadline = ProcessInfo.processInfo.systemUptime + 10
        for attempt in 0..<3 {
            guard isCurrent(), ProcessInfo.processInfo.systemUptime < retryDeadline else { return }
            let retry: TimeInterval
            do {
                let manifest = try await api.manifest(deviceId: deviceId, epoch: expected.ownerEpoch,
                    profile: loadedProfile, windowCount: 4, forPlayback: true)
                guard isCurrent(), acceptsReadAhead(manifest, expected: expected, requestedPlayback: priority),
                      let media = manifest.items.first(where: { $0.trackId == id }) else { return }
                if media.state == "ready" {
                    remember(manifest)
                    protectInstalledCache()
                    await cache.fill(manifest, api: api, prioritizing: [id], requestedPlayback: (priority, id))
                    guard isCurrent() else { return }
                    if fileForPlayback(media) != nil {
                        PlaybackDiagnostics.event("cache-requested-successor-finished")
                        return
                    }
                    guard let delay = cache.requestedPlaybackRetryDelay(for: media, token: priority) else { return }
                    retry = delay
                } else {
                    guard ["queued", "preparing"].contains(media.state) else { return }
                    retry = TimeInterval(min(5, max(1, manifest.retryAfterSeconds)))
                }
            } catch where RequestCancellation.matches(error) || Task.isCancelled { return }
            catch {
                PlaybackDiagnostics.event("cache-requested-successor-deferred \(DiagnosticError.fields(error))")
                guard case APIError.retryDeferred(let until) = error else { return }
                retry = max(0, until.timeIntervalSinceNow)
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard attempt < 2, retry <= 5, now + retry <= retryDeadline else { return }
            let wake = now + retry
            while ProcessInfo.processInfo.systemUptime < wake {
                guard isCurrent() else { return }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func startReadAhead() {
        guard downloadedQueue == nil else { return }
        let needsSuccessorMetadata = (state?.upcomingTrackIds ?? []).prefix(3).contains { mediaWindow[$0] == nil }
        guard cache.plan.allowDownloads || needsSuccessorMetadata else { return }
        guard !cachedTransitions.contains(where: { $0.action == "play" }),
              playbackPriority == nil, !externalOutput, !networkPolicyPending, !cachedReconcileRequired, !cache.startupPending,
              cachedTransitions.isEmpty || cachedConfirmedRevision != nil else { return }
        guard aheadTask == nil, !endedInFlight, !recovering, !playbackFailed, !busy, ownsOutput, permission.enabled, state?.playing == true, aheadCompletedRevision != state?.queueRevision else { return }
        let generation = UUID(); aheadGeneration = generation
        aheadTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.aheadGeneration == generation { self.aheadTask = nil } }
            while !Task.isCancelled, !self.externalOutput, self.ownsOutput, let state = self.state, state.playing {
                do {
                    let cachePlan = self.cache.plan
                    let windowCount = cachePlan.allowDownloads ? max(cachePlan.windowCount, (state.upcomingTrackIds?.count ?? 0) + 1) : 4
                    let manifest = try await self.api.manifest(deviceId: self.deviceId, epoch: state.ownerEpoch, profile: self.loadedProfile, windowCount: windowCount)
                    guard self.acceptsReadAhead(manifest, expected: state) else { return }
                    self.remember(manifest)
                    // Streaming and reuse of already-cached successors remain
                    // useful when extra downloads are disabled. Only metadata is
                    // refreshed here; recheck policy after the network await.
                    if !self.cache.plan.allowDownloads {
                        try await self.refreshCachedSuccessors(manifest, expectedRevision: state.queueRevision)
                        self.aheadCompletedRevision = state.queueRevision
                        return
                    }
                    // Artwork is independently best-effort; it never gates audio downloads.
                    self.artworkPrefetchTask?.cancel()
                    self.artworkPrefetchTask = Task { [artworkStore = self.artworkStore] in
                        guard !self.cache.plan.deferNonessential else { return }
                        for item in manifest.items.prefix(4) {
                            guard !Task.isCancelled else { return }
                            let metadata = (try? await self.api.track(item.trackId)) ?? item.track
                            guard !Task.isCancelled else { return }
                            if let metadata {
                                self.cachedMetadata[item.trackId] = metadata
                            }
                            _ = await artworkStore.image(metadata?.artwork ?? "/api/v1/artwork/\(item.trackId)", pixels: 2048)
                        }
                    }
                    // Download current first. Do not open duplicate remote players for future songs.
                    self.protectInstalledCache()
                    await self.cache.fill(manifest, api: self.api, prioritizing: [state.currentTrackId].compactMap { $0 } + (state.upcomingTrackIds ?? []), position: self.position, currentDuration: self.duration) { [weak self] in
                        guard let self, self.acceptsReadAhead(manifest, expected: state) else { return }
                        try? await self.enqueueAhead(manifest, expectedRevision: state.queueRevision)
                        self.resilience.refresh()
                    }
                    guard self.acceptsReadAhead(manifest, expected: state) else { return }
                    try await self.refreshCachedSuccessors(manifest, expectedRevision: state.queueRevision)
                    if !cachePlan.sameWork(as: self.cache.plan) { continue }
                    PlaybackDiagnostics.event("cache-coverage seconds=\(self.cache.coverage(state: self.state, position: self.position, currentDuration: self.duration).rounded()) bytes=\(self.cache.downloadedBytes)")
                    if self.cache.items.allSatisfy({ ["ready", "oversized", "budget", "storage-full"].contains($0.state) }) {
                        self.aheadCompletedRevision = state.queueRevision
                        return
                    }
                } catch { /* Streaming remains available; bounded retries on the next pass. */ }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }
    private func acceptsReadAhead(_ manifest: Manifest, expected: PlaybackState, requestedPlayback: UUID? = nil) -> Bool {
        let admission = requestedPlayback.map { cache.permitsRequestedPlayback($0) } ?? !cache.startupPending
        guard !Task.isCancelled, !endedInFlight, ownsOutput, !cachedReconcileRequired,
              admission, state?.currentTrackId == expected.currentTrackId,
              state?.ownerEpoch == expected.ownerEpoch, state?.queueRevision == expected.queueRevision,
              manifest.ownerEpoch == expected.ownerEpoch,
              manifest.items.contains(where: { $0.trackId == expected.currentTrackId }) else { return false }
        if cachedTransitions.isEmpty { return manifest.queueRevision == expected.queueRevision }
        guard let confirmed = cachedConfirmedRevision else { return false }
        return manifest.queueRevision >= confirmed && manifest.queueRevision <= expected.queueRevision
    }
    private func playIfAllowed() {
        if checkSleepTimer() { return }
        guard !externalOutput else { return }
        guard loadedKey != completedKey, !busy, !preparationSeeking, !recovering, !playbackFailed,
              seekCheckpoint?.key != loadedKey || seekCheckpoint?.completed == true else { return }
        if player.currentItem?.status == .failed { recoverServerRoute(); return }
        guard permission.allowsPlayback(ownsOutput: controlsLocalOutput, serverPlaying: currentPlayingIntent, mediaReady: loadedKey != nil) else { return }
        guard player.timeControlStatus == .paused else { return }
        guard activationTask == nil else { return }
        let generation = sessionGeneration
        let activation = UUID(); activationGeneration = activation
        activationTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.sessionGeneration == generation, self.activationGeneration == activation { self.activationTask = nil } }
            do {
                await self.deactivationTask?.value
                guard !Task.isCancelled, self.sessionGeneration == generation, self.activationGeneration == activation else { return }
                try await self.audioSession.activate()
                guard !Task.isCancelled, self.sessionGeneration == generation, self.activationGeneration == activation,
                      self.loadedKey == self.desiredKey, !self.busy, !self.recovering, !self.playbackFailed,
                      self.permission.allowsPlayback(ownsOutput: self.controlsLocalOutput, serverPlaying: self.currentPlayingIntent, mediaReady: self.loadedKey != nil) else { return }
                self.refreshOutput(trigger: "playback-activated"); self.player.play()
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation, self.activationGeneration == activation, !RequestCancellation.matches(error) else { return }
                self.pauseMusicOutput(); self.permission.userPause(); self.finishNavigation()
                self.message = "Audio is unavailable. Tap Play to try again."
            }
        }
    }
    private func updateReceiverMetadata() {
        guard let track, track.id == currentTrackID else { return }
        guard let item = player.currentItem else { return }
        let key = "\(ObjectIdentifier(item)):\(track.id):\(track.releaseYear ?? 0):\(artworkRevision)"
        guard receiverMetadataKey != key else { return }
        receiverMetadataKey = key
        item.externalMetadata = ReceiverMetadata.make(track: track, artwork: receiverArtwork)
    }
    private func publishNowPlaying() {
        let seekPublication = "\(sessionGeneration):\(authorizationRevision):\(controlRevision):\(loadedKey ?? "none")"
        if systemSeekPublicationKey != seekPublication {
            systemSeekPublicationKey = seekPublication; systemSeekNotBefore = ProcessInfo.processInfo.systemUptime
        }
        refreshSystemFavorite()
        systemSession.commands.seekForwardCommand.isEnabled = canFastForward
        guard !externalOutput else { return }
        guard controlsLocalOutput, permission.enabled, loadedKey != nil, let track else { return }
        let displayTimeline = timeline
        let occurrence = downloadedQueue?.occurrence.uuidString ?? String(state?.playId ?? 0)
        let signature = "\(track.id):\(track.releaseYear ?? 0):\(artworkRevision):\(Int(displayTimeline.duration ?? 0)):\(occurrence)"
        guard nowPlayingGate.shouldPublish(signature: signature, position: position,
                                          rate: isPlaying ? Double(player.rate) : 0, now: ProcessInfo.processInfo.systemUptime) else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: track.playbackTitle,
            MPMediaItemPropertyArtist: track.artist, MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: displayTimeline.position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(player.rate) : 0.0]
        if let duration = displayTimeline.duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let systemArtwork { info[MPMediaItemPropertyArtwork] = systemArtwork }
        systemSession.publish(info, playing:isPlaying)
    }
    private func configureSystemControls() {
        let commands = systemSession.commands
        favoriteSystemBinding = nil; commands.likeCommand.isEnabled = false
        commands.seekForwardCommand.isEnabled = false
        let seekSession = ObjectIdentifier(systemSession.session)
        commands.seekForwardCommand.addTarget { @Sendable [weak self] event in
            guard let seek = event as? MPSeekCommandEvent else { return .commandFailed }
            let begin = seek.type == .beginSeeking, timestamp = seek.timestamp
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.systemSession.session) == seekSession else { return }
                self.systemFastForward(begin: begin, timestamp: timestamp)
            }
            return .success
        }
        commands.playCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in await self?.systemCommand("resume") }; return .success }
        commands.pauseCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in await self?.systemCommand("pause") }; return .success }
        commands.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in guard let self else { return }; if self.externalControl?("toggle", nil) != true { await self.send(self.showsPauseControl ? "pause" : "resume") } }; return .success
        }
        commands.nextTrackCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in await self?.systemCommand("next") }; return .success }
        commands.previousTrackCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in await self?.systemCommand("previous") }; return .success }
        commands.skipBackwardCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in _ = self?.externalControl?("back", nil) }; return .success }
        commands.skipForwardCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in _ = self?.externalControl?("forward", nil) }; return .success }
        commands.skipBackwardCommand.isEnabled = false; commands.skipForwardCommand.isEnabled = false
        commands.changePlaybackRateCommand.isEnabled = false
        commands.changePlaybackRateCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = Double(event.playbackRate)
            Task { @MainActor in _ = self?.externalControl?("rate", rate) }; return .success
        }
        commands.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in await self?.systemCommand("seek", position:seconds) }; return .success
        }
    }
    private func systemCommand(_ action: String, position: Double? = nil) async {
        if externalControl?(action, position) == true { return }
        await send(action, seek:position)
    }
}
@MainActor private final class PlaybackSeekCompletion { var finished: Bool? }
/// Bounded numeric-only snapshot. Missing access logs are unknown, not zero transfer.
struct PlaybackTransferObservation {
    let accessLog: Bool
    let transferred: Int64
    let transferMilliseconds: Int
    let bufferedSeconds: Double

    init(bytes: Int64?, transferDuration: TimeInterval?, playhead: Double, ranges: [CMTimeRange]) {
        accessLog = bytes != nil || transferDuration != nil
        transferred = bytes.flatMap { $0 >= 0 ? min($0, 1_000_000_000_000) : nil } ?? -1
        if let duration = transferDuration, duration.isFinite, duration >= 0 {
            transferMilliseconds = Int(min(duration, 86_400) * 1_000)
        } else { transferMilliseconds = -1 }
        guard playhead.isFinite, playhead >= 0 else { bufferedSeconds = -1; return }
        // These ranges can be discontinuous and unsorted. Bound work before
        // sorting; never count later media across an unavailable interval.
        let available = ranges.prefix(32).compactMap { range -> (start: Double, end: Double)? in
            let start = range.start.seconds, duration = range.duration.seconds
            let end = start + duration
            guard start.isFinite, duration.isFinite, duration >= 0, end.isFinite else { return nil }
            return (start, end)
        }.sorted { $0.start < $1.start }
        var end = playhead
        for range in available {
            if range.end < end { continue }
            if range.start > end { break }
            end = max(end, range.end)
        }
        // Millisecond precision is sufficient for failure diagnosis and keeps
        // values finite/bounded without serializing framework objects.
        bufferedSeconds = Double(Int(min(max(0, end - playhead), 86_400) * 1_000)) / 1_000
    }
    var fields: String {
        "access-log=\(accessLog) transferred=\(transferred) transfer-ms=\(transferMilliseconds) buffered-seconds=\(bufferedSeconds)"
    }
}

enum MusicEndValidation {
    static func isPremature(position: Double, duration: Double) -> Bool {
        // AVFoundation can end just before its reported duration (the observed
        // normal EOF was 0.84 seconds early). Unknown durations retain the
        // framework's ordinary EOF behavior instead of blocking a valid end.
        position.isFinite && duration.isFinite && position >= 0 && duration > 0 && position < duration - 2
    }
}

struct PlaybackFailure: Error {
    enum Reason: String, Sendable {
        case readinessTimeout = "readiness-timeout", itemFailed = "item-failed", itemNotReady = "item-not-ready"
        case itemReplaced = "item-replaced", progressTimeout = "progress-timeout", prematureEnd = "premature-end"
        case seekTimeout = "seek-timeout", seekFailed = "seek-failed"
        case manifestUnavailable = "manifest-unavailable", manifestExhausted = "manifest-exhausted"
        case preparationTimeout = "preparation-timeout"
    }
    let reason: Reason
    // Store sanitized text rather than retaining NSError userInfo/media URLs.
    let errorFields: String
    init(reason: Reason, underlying: Error? = nil) {
        self.reason = reason; errorFields = DiagnosticError.fields(underlying)
    }
    var fields: String { "reason=\(reason.rawValue) \(errorFields)" }
    static func fields(_ error: Error) -> String {
        (error as? PlaybackFailure)?.fields ?? DiagnosticError.fields(error)
    }
}

private struct AudioNotice: Sendable {
    let errorFields: String
    let itemId: ObjectIdentifier?
    let routeReason: UInt?
    let previousOutputs: [RoutePortDetails]?
    let receivedAt: TimeInterval
    let position: Double?
    let duration: Double?
    init(_ note: Notification) {
        receivedAt = ProcessInfo.processInfo.systemUptime
        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
        // Never log localized descriptions, URLs or arbitrary userInfo.
        errorFields = DiagnosticError.fields(error)
        itemId = (note.object as? AVPlayerItem).map(ObjectIdentifier.init)
        position = (note.object as? AVPlayerItem)?.currentTime().seconds
        duration = (note.object as? AVPlayerItem)?.duration.seconds
        routeReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        previousOutputs = (note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?.outputs.map(RoutePortDetails.init)
    }
}
