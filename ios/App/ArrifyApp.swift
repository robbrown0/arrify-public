import SwiftUI
import ArrifyCore
import AVKit

@MainActor @Observable final class AppModel {
    let api: APIClient
    let playback: PlaybackCoordinator
    let library: LibraryStore
    let favorites: FavoritesStore
    let artwork: ArtworkStore
    let books: AudiobookStore
    let musicDownloads: MusicDownloads
    let songIdentification: SongIdentificationStore
    let voiceSearch: VoiceSearchStore
    var musicPlayerPresented = false
    let homeQuickActions: HomeScreenQuickActionInbox
    private let resumeHistory: HomeScreenResumeHistory
    private var resumeHistoryScope: String?
    private var resumeHistoryWrite: Task<Void, Never>?
    var quickActionMessage: String?
    var brandIcon: UIImage?
    var signedIn = false
    var restoring = true
    var endpoint = "https://arrify.robnets.com"
    var homeEndpoint = ""
    var error: String?
    var accountDeleted = false
    private var restoreTask: Task<Bool,Never>?
    private var restored = false
    private var authenticationGeneration=UUID()
    private var siriGeneration = UUID()
    private var siriTask: Task<Void, Error>?
    private var signingOut=false
    private var pendingSongLink: SongShareLink?
    private var songLinkGeneration = UUID()
    private var songLinkTask: Task<Void, Never>?
    init(api suppliedAPI: APIClient? = nil, playback suppliedPlayback: PlaybackCoordinator? = nil,
         books suppliedBooks: AudiobookStore? = nil, musicDownloads suppliedDownloads: MusicDownloads? = nil, quickActions: HomeScreenQuickActionInbox = .shared,
         resumeHistory: HomeScreenResumeHistory = HomeScreenResumeHistory(), songIdentification: SongIdentificationStore? = nil) {
        homeQuickActions = quickActions; self.resumeHistory = resumeHistory
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1", let mode = ProcessInfo.processInfo.environment["ARRIFY_UI_VOICE_SEARCH"] {
            voiceSearch = VoiceSearchStore(capture: UITestVoiceSearchCapture(mode: mode))
        } else { voiceSearch = VoiceSearchStore() }
        #else
        voiceSearch = VoiceSearchStore()
        #endif
        if let suppliedAPI { api = suppliedAPI }
        else if let existing = RemoteControlRuntime.api { api = existing }
        else {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" {
            api = APIClient(transport: UITestTransport(), store: UITestStore())
        } else { api = APIClient(transport: SessionTransport(diagnostic: { PlaybackDiagnostics.writer.record($0) }, multipathEnabled: { NetworkResilienceSettings.current.multipath && !ProcessInfo.processInfo.isLowPowerModeEnabled }), store: KeychainStore()) }
        #else
        api = APIClient(transport: SessionTransport(diagnostic: { PlaybackDiagnostics.writer.record($0) }, multipathEnabled: { NetworkResilienceSettings.current.multipath && !ProcessInfo.processInfo.isLowPowerModeEnabled }), store: KeychainStore())
        #endif
        }
        if let songIdentification { self.songIdentification = songIdentification }
        else {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" {
            if let mode = ProcessInfo.processInfo.environment["ARRIFY_UI_IDENTIFICATION"] {
                if ProcessInfo.processInfo.environment["ARRIFY_UI_TAGGED_LAYOUT"] == "1" {
                    self.songIdentification = SongIdentificationStore(identifier: UITestSongIdentifier(mode: mode), files: UITestTaggedSongsFiles())
                } else { self.songIdentification = SongIdentificationStore(identifier: UITestSongIdentifier(mode: mode)) }
            } else { self.songIdentification = SongIdentificationStore() }
        } else { self.songIdentification = SongIdentificationStore(remote: APITaggedSongsSync(api: api)) }
        #else
        self.songIdentification = SongIdentificationStore(remote: APITaggedSongsSync(api: api))
        #endif
        }
        if let suppliedDownloads { musicDownloads = suppliedDownloads }
        else {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" {
            musicDownloads = MusicDownloads(api: api, configuration: { _ in
                let config = URLSessionConfiguration.ephemeral
                if ProcessInfo.processInfo.environment["ARRIFY_UI_MUSIC_DOWNLOADS"] != nil {
                    config.protocolClasses = [UITestMusicDownloadProtocol.self]
                }
                return config
            })
        } else { musicDownloads = MusicDownloads(api: api) }
        #else
        musicDownloads = MusicDownloads(api: api)
        #endif
        }
        if let suppliedPlayback { playback = suppliedPlayback }
        else {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" {
            if ProcessInfo.processInfo.environment["ARRIFY_UI_SEARCH_LOCAL_PLAYBACK"] == "1" {
                let audio = try? UITestAudiobookAudio.make(seconds: 120)
                playback = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(),
                    makePlayerItem: { AVPlayerItem(url: audio ?? $0) })
            } else { playback = PlaybackCoordinator(api: api, audioSession: UITestAudioSession()) }
        } else { playback = PlaybackCoordinator(api: api) }
        #else
        playback = PlaybackCoordinator(api: api)
        #endif
        }
        favorites = FavoritesStore(api: api)
        playback.favorites = favorites
        favorites.onChange = { [weak playback] in playback?.refreshSystemFavorite() }
        library = LibraryStore(api: api)
        artwork = playback.artworkStore
        if let suppliedBooks { books = suppliedBooks }
        else {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARRIFY_UI_AUDIOBOOKS"] == "1" {
            let audio = try? UITestAudiobookAudio.make()
            let downloads = ProcessInfo.processInfo.environment["ARRIFY_UI_DOWNLOAD_CONTROL"] == "1" ? AudiobookDownloads(api:api,configuration:{ _ in
                let value = URLSessionConfiguration.ephemeral; value.protocolClasses = [UITestBookDownloadProtocol.self]; return value
            }) : nil
            books = AudiobookStore(api:api, music:playback, audioSession:UITestAudioSession(), localMedia:{ _,_ in audio }, downloads:downloads)
        } else { books = AudiobookStore(api:api, music:playback) }
        #else
        books = AudiobookStore(api:api, music:playback)
        #endif
        }
        playback.musicDownloads = musicDownloads
        playback.onPlaybackPriority = { [weak books, weak musicDownloads] token, enabled in
            books?.downloads.setExplicitPlaybackPriority(token, enabled: enabled)
            musicDownloads?.setExplicitPlaybackPriority(token, enabled: enabled)
        }
        playback.onUserPlaybackIntent = { [weak self] in self?.userPlaybackIntent() }
        books.onUserPlaybackIntent = { [weak self] in self?.userPlaybackIntent() }
        books.onInstalledBook = { [weak self] id in self?.recordInstalledBook(id) }
        homeQuickActions.bind(authentication: authenticationGeneration, executor: { [weak self] action, ticket in
            await self?.performHomeQuickAction(action, authentication: ticket) ?? false
        }, report: { [weak self] message in self?.quickActionMessage = message })
        playback.onExplicitMusic = { [weak books] in books?.stopForMusic() }
        playback.onPlaybackState = { [weak books] state in books?.observe(state) }
        playback.externalControl = { [weak books] action, position in books?.remote(action, position:position) ?? false }
        playback.onHistoryRecorded = { [weak library] in
            library?.scheduleRefresh()
        }
        playback.onNetworkPolicy = { [weak books, weak musicDownloads] plan in
            musicDownloads?.updateNetworkPolicy(plan)
            guard let books else { return }
            books.downloads.updatePlaybackPriority(book: books.active ? books.book : nil,
                position: books.position, rate: books.preferences.speed, plan: plan)
        }
        playback.onNetworkAvailable = { [weak self] in
            Task { await self?.recoverReads() }
        }
        RemoteControlRuntime.api = api
        self.songIdentification.willCapture = { [weak voiceSearch] in voiceSearch?.cancel() }
        voiceSearch.onCapture = { [weak playback, weak books] in
            let player = playback?.player
            let musicActive = playback?.controlsLocalOutput == true && (player?.rate ?? 0) > 0
            let bookActive = books?.active == true && books?.playing == true
            let volume = player?.volume ?? 1, reduced = min(volume, 0.12)
            if musicActive { player?.volume = reduced }
            let restoreBook = books?.duckForVoiceSearch()
            return VoiceSearchPlaybackLease(active: musicActive || bookActive, restore: { [weak playback, weak player] in
                if musicActive, let player, playback?.player === player, player.volume == reduced { player.volume = volume }
                restoreBook?()
            })
        }
    }
    func beginVoiceSearch(onQuery: @escaping @MainActor (String) -> Void) {
        guard signedIn else { return }
        songIdentification.stop()
        voiceSearch.start(deliver: onQuery)
    }
    private func configureResumeScope(authentication ticket: UUID) async {
        let stable = await api.artworkCacheScope()
        let musicScope = await api.musicCacheScope()
        let session = try? await api.sessionScope()
        guard ticket == authenticationGeneration, signedIn else { return }
        resumeHistoryScope = stable ?? session
        if let scope = musicScope {
            await songIdentification.configure(scope: scope)
            guard ticket == authenticationGeneration, signedIn else { return }
            homeQuickActions.canIdentify(authentication: ticket)
        }
        // Locally restored credentials supply the account scope, or a narrower
        // legacy session-family scope that remains stable across token rotation.
        if let musicScope {
            await playback.restoreMusicCache(scope: musicScope) { [weak self] in
                self?.authenticationGeneration == ticket && self?.signedIn == true
            }
        }
    }
    private func recordInstalledBook(_ id: String) {
        guard signedIn, let scope = resumeHistoryScope else { return }
        let previous = resumeHistoryWrite, history = resumeHistory
        resumeHistoryWrite = Task {
            await previous?.value
            await history.installedBook(id, scope: scope)
        }
    }
    private func userPlaybackIntent() {
        if SongShareContext.delivery != songLinkGeneration {
            songLinkGeneration = UUID(); pendingSongLink = nil
            songLinkTask?.cancel(); songLinkTask = nil
        }
        voiceSearch.cancel()
        homeQuickActions.userPlaybackIntent()
        songIdentification.stop()
        if SiriPlaybackContext.delivery == nil { siriGeneration = UUID(); siriTask?.cancel() }
    }
    private func performHomeQuickAction(_ action: HomeScreenQuickAction, authentication ticket: UUID, reportsFailure: Bool = true) async -> Bool {
        if action == .identify {
            guard ticket == authenticationGeneration, signedIn, !Task.isCancelled else { return false }
            if voiceSearch.carPlayConnected {
                quickActionMessage = "Song identification is unavailable while CarPlay is connected."
                return false
            }
            return songIdentification.startFromQuickAction()
        }
        guard ticket == authenticationGeneration, signedIn, !restoring, !Task.isCancelled else { return false }
        let succeeded: Bool
        switch action {
        case .music:
            succeeded = await playback.resumeMusicFromQuickAction()
            if reportsFailure, !succeeded, ticket == authenticationGeneration, !Task.isCancelled {
                quickActionMessage = playback.message ?? "Choose some music to start your listening queue."
            }
        case .audiobook:
            succeeded = await playback.prioritizeHomeScreenResume { [self] in
                await resumeHistoryWrite?.value
                let last = if let scope = resumeHistoryScope { await resumeHistory.lastBook(scope: scope) } else { nil as String? }
                guard ticket == authenticationGeneration, signedIn, !Task.isCancelled else { return false }
                return await books.resumeLastFromQuickAction(lastBookID: last)
            }
            if reportsFailure, !succeeded, ticket == authenticationGeneration, !Task.isCancelled {
                quickActionMessage = books.message ?? "Choose an audiobook to start listening."
            }
        case .identify: return false // Handled before optional playback restoration.
        }
        guard ticket == authenticationGeneration, signedIn, !Task.isCancelled else { return false }
        // Optional book/provider warming follows the explicit resume operation.
        Task { [weak self] in
            guard let self, self.authenticationGeneration == ticket, self.signedIn else { return }
            await self.books.restore()
        }
        return succeeded
    }
    /// Siri shares the same authenticated model used by phone and CarPlay.
    /// Never resolve a private catalog through an extension or take over a
    /// different device in response to a generic transport/timer command.
    func resumeSiriCurrentMedia() async throws {
        if restoring || !signedIn { await restore() }
        try await performSiri(books.active || books.preparing ? .resumeAudiobook : .resumeMusic)
    }
    func performSiri(_ request: SiriPlaybackRequest) async throws {
        siriTask?.cancel()
        let delivery = UUID()
        siriGeneration = delivery
        homeQuickActions.userPlaybackIntent()
        let task = Task { try await self.executeSiri(request, delivery: delivery) }
        siriTask = task
        defer { if siriGeneration == delivery { siriTask = nil } }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private func executeSiri(_ request: SiriPlaybackRequest, delivery: UUID) async throws {
        let authentication = authenticationGeneration
        if restoring || !signedIn { await restore() }
        @MainActor func current() -> Bool {
            authentication == authenticationGeneration && delivery == siriGeneration && !Task.isCancelled
        }
        guard current() else { throw CancellationError() }
        guard signedIn, !restoring else { throw SiriPlaybackError.signIn }
        try await SiriPlaybackContext.$delivery.withValue(delivery) {
            switch request {
            case .playNamed(let selected, let shuffled):
                guard let scope = await api.musicCacheScope(), selected.scope == SiriContentResolver.digest(scope) else { throw SiriPlaybackError.signIn }
                let resolver = try await SiriContentResolver(api: api, downloadsRoot: musicDownloads.baseDirectory)
                guard let content = try await resolver.resolve(selected.id) else { throw SiriPlaybackError.chooseMedia }
                guard current() else { throw CancellationError() }
                if content.kind == .audiobook {
                    guard !books.needsPlaceReview(content.contentId) else { throw SiriPlaybackError.reviewBook }
                    guard await books.resumeLastFromQuickAction(lastBookID: content.contentId) else {
                        if books.needsPlaceReview(content.contentId) { throw SiriPlaybackError.reviewBook }
                        throw SiriPlaybackError.playbackUnavailable
                    }
                } else {
                    guard !playback.hasOtherOutput else { throw SiriPlaybackError.localPlayback }
                    await musicDownloads.configure()
                    guard current() else { throw CancellationError() }
                    if content.kind == .song, let id = Int(content.contentId) {
                        if let collection = musicDownloads.sortedCollections.first(where: { $0.songs.contains { $0.id == id && musicDownloads.isReady($0) } }),
                           let song = collection.songs.first(where: { $0.id == id }) {
                            await playback.playDownloaded(collection, startingKey: song.key, shuffled: shuffled)
                        } else { await playback.send("play", ids: [id]) }
                    } else if let source = content.source { await playback.play(source: source, shuffle: shuffled) }
                    guard current(), playback.showsPauseControl || playback.busy else { throw SiriPlaybackError.playbackUnavailable }
                }
            case .resumeMusic, .resumeAudiobook:
                let action: HomeScreenQuickAction = request == .resumeMusic ? .music : .audiobook
                guard await performHomeQuickAction(action, authentication: authentication, reportsFailure: false) else {
                    throw SiriPlaybackError.chooseMedia
                }
            case .transport(let action):
                if books.active || books.preparing {
                    if action != .pause {
                        guard !books.conflict, !books.preparing else { throw SiriPlaybackError.reviewBook }
                    }
                    switch action {
                    case .pause: books.pause()
                    case .forward: books.seek(books.position + Double(books.preferences.forwardSeconds))
                    case .back: books.seek(books.position - Double(books.preferences.backSeconds))
                    case .nextSong, .previousSong: throw SiriPlaybackError.musicOnly
                    }
                } else {
                    guard playback.controlsLocalOutput, playback.currentTrackID != nil else { throw SiriPlaybackError.localPlayback }
                    guard action != .forward && action != .back else { throw SiriPlaybackError.bookOnly }
                    let before = playback.downloadedQueue?.occurrence.uuidString ?? String(playback.state?.playId ?? -1)
                    await playback.send(action == .pause ? "pause" : action == .nextSong ? "next" : "previous")
                    guard current() else { throw CancellationError() }
                    let after = playback.downloadedQueue?.occurrence.uuidString ?? String(playback.state?.playId ?? -1)
                    if action != .pause, before == after { throw SiriPlaybackError.playbackUnavailable }
                }
            case .sleep(let duration):
                if books.active {
                    guard !books.conflict else { throw SiriPlaybackError.reviewBook }
                    books.setSleep(duration == .end ? "chapter" : duration.rawValue)
                } else {
                    guard playback.canSetSleepTimer else { throw SiriPlaybackError.localPlayback }
                    playback.setSleepTimer(duration == .end ? .endOfSong : .minutes(duration.minutes))
                }
            case .cancelSleep:
                if books.active { books.setSleep("off") }
                else { playback.setSleepTimer(.off) }
            case .speed(let speed):
                guard books.active, !books.conflict else { throw SiriPlaybackError.bookOnly }
                var preferences = books.preferences; preferences.speed = speed.value
                await books.updatePreferences(preferences)
            case .bookmark:
                guard books.active, !books.conflict, !books.preparing else { throw SiriPlaybackError.bookOnly }
                guard await books.addBookmark() else { throw SiriPlaybackError.bookmarkUnavailable }
            }
            guard current(), signedIn else { throw CancellationError() }
        }
    }
    func refreshHome() async {
        songIdentification.refreshAccount()
        async let home: Void = library.refresh()
        async let savedSongs: Void = favorites.refresh()
        _ = await (home, savedSongs)
        Task { await books.refresh() }
    }
    func recoverReads() async {
        guard signedIn else { return }
        songIdentification.refreshAccount()
        async let home: Void = recoverLibrary()
        async let savedSongs: Void = recoverFavorites()
        _ = await (home, savedSongs)
        await books.networkAvailable()
    }
    private func recoverLibrary() async { if library.needsRecovery, !library.loading { await library.refresh() } }
    private func recoverFavorites() async { if favorites.needsRecovery, !favorites.refreshing { await favorites.refresh() } }
    func authenticationEvent(_ event: String) async {
        PlaybackDiagnostics.event("auth-" + event)
        if event == "refresh-ready", signedIn {
            Task { [weak self] in
                guard let self, self.signedIn else { return }
                await self.playback.reconcile(report: false)
            }
            return
        }
        guard event == "sign-in-required" else { return }
        authenticationGeneration=UUID(); homeQuickActions.authenticationChanged(authenticationGeneration); resumeHistoryScope = nil
        homeQuickActions.restored(authentication: authenticationGeneration, signedIn: false)
        songIdentification.clear(); voiceSearch.cancel(); musicPlayerPresented = false
        books.clear(); playback.stop(); musicDownloads.clear(); library.clear(); favorites.clear(); artwork.clear()
        signedIn = false; error = "Your session has ended. Please sign in again."
        await playback.remoteActivity.stop()
    }
    func restore() async {
        if let restoreTask { _ = await restoreTask.value; return }
        guard !restored else { return }
        let task=Task { await self.restoreSession() }
        restoreTask=task
        restored=await task.value; restoreTask=nil
    }
    private func restoreSession() async -> Bool {
        let ticket=authenticationGeneration
        await api.setConnectionEvents { PlaybackDiagnostics.writer.record($0) }
        await api.setAuthEvents { [weak self] event in
            await self?.authenticationEvent(event)
        }
        defer {
            if ticket==authenticationGeneration, !signedIn, ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] != "1",
               let addresses = SavedServerAddresses.value {
                endpoint = addresses["public"] ?? endpoint
                homeEndpoint = addresses["home"] ?? ""
            }
            if ticket==authenticationGeneration {
                restoring = false
                homeQuickActions.restored(authentication: ticket, signedIn: signedIn)
            }
        }
        do {
            if let saved = try await api.restore() {
                let home=await api.connectionAddresses()?.homeAddress ?? ""
                guard ticket==authenticationGeneration else { return false }
                endpoint=saved; homeEndpoint=home; signedIn=true; restoring=true; error=nil
                playback.remoteActivity.beginRestoringForSession()
                guard ticket==authenticationGeneration, signedIn else { return false }
                await configureResumeScope(authentication: ticket)
                guard ticket==authenticationGeneration, signedIn else { return false }
                restoring=false
                playback.start()
                Task { [weak self] in await self?.musicDownloads.configure() }
                if !homeQuickActions.hasPendingAction, pendingSongLink == nil, songLinkTask == nil {
                    Task { [weak self] in
                        guard let self, self.authenticationGeneration==ticket, self.signedIn else { return }
                        await self.books.restore()
                    }
                }
            }
            return true
        } catch {
            if ticket==authenticationGeneration { self.error = error.localizedDescription }
            return false
        }
    }
    func login(username: String, password: String) async {
        guard !signingOut else { return }
        authenticationGeneration=UUID(); let ticket=authenticationGeneration
        homeQuickActions.authenticationChanged(ticket); resumeHistoryScope = nil
        songIdentification.clear(); voiceSearch.cancel(); musicPlayerPresented = false
        do {
            try await api.login(endpoint: endpoint, homeEndpoint: homeEndpoint, username: username, password: password, deviceName: UIDevice.current.model)
            guard ticket==authenticationGeneration else { return }
            signedIn = true; restoring=true; error = nil; playback.remoteActivity.beginRestoringForSession()
            guard ticket==authenticationGeneration, signedIn else { return }
            await configureResumeScope(authentication: ticket)
            guard ticket==authenticationGeneration, signedIn else { return }
            restoring=false
            homeQuickActions.restored(authentication: ticket, signedIn: true)
            playback.start()
            Task { [weak self] in await self?.musicDownloads.configure() }
            if !homeQuickActions.hasPendingAction, pendingSongLink == nil, songLinkTask == nil {
                Task { [weak self] in
                    guard let self, self.authenticationGeneration==ticket, self.signedIn else { return }
                    await self.books.restore()
                }
            }
        } catch {
            if ticket==authenticationGeneration {
                self.error = error.localizedDescription
                homeQuickActions.restored(authentication: ticket, signedIn: false)
            }
        }
    }
    func receiveSongLink(_ url: URL) {
        guard let link = SongShareLink(url: url) else { return }
        userPlaybackIntent()
        pendingSongLink = link
        if !signedIn { error = "Sign in to listen to this shared song." }
        openPendingSongLink()
    }
    func openPendingSongLink() {
        guard signedIn, !restoring, let link = pendingSongLink else { return }
        pendingSongLink = nil
        let delivery = songLinkGeneration, authentication = authenticationGeneration
        songLinkTask = Task { [weak self] in
            guard let self else { return }
            defer { if delivery == songLinkGeneration { songLinkTask = nil } }
            await SongShareContext.$delivery.withValue(delivery) {
                do {
                    let song = try await api.resolveSongShare(link)
                    guard !Task.isCancelled, authentication == authenticationGeneration,
                          delivery == songLinkGeneration, signedIn else { return }
                    guard !playback.hasOtherOutput else {
                        quickActionMessage = "Music is playing on another device. Choose Play here in Arrify before opening this song."; return
                    }
                    voiceSearch.cancel(); songIdentification.stop()
                    await playback.send("play", ids: [song.id])
                    guard !Task.isCancelled, authentication == authenticationGeneration, delivery == songLinkGeneration else { return }
                    if playback.showsPauseControl || playback.busy { musicPlayerPresented = true }
                    else { quickActionMessage = playback.message ?? "This shared song couldn’t start. Try again." }
                } catch {
                    guard !Task.isCancelled, authentication == authenticationGeneration, delivery == songLinkGeneration else { return }
                    quickActionMessage = error.localizedDescription
                }
            }
        }
    }
    func refreshBranding() async {
        let scope = await api.artworkCacheScope()
        let result = await artwork.refreshBranding()
        guard let icon = result.image, signedIn,
              scope == (await api.artworkCacheScope()) else { return }
        brandIcon = icon
        if result.changed { playback.refreshArtwork() }
    }
    func finishAccountDeletion() async {
        await playback.remoteActivity.stop()
        playback.sound.eraseAccountFiles()
        playback.stop()
        await musicDownloads.eraseAccountFiles()
        await artwork.clearPersistentCache()
        UserDefaults.standard.set(false, forKey: "playbackDiagnostics")
        PlaybackDiagnostics.configure(active: false)
        await PlaybackDiagnostics.writer.clear()
        await PerformanceDiagnostics.archive.clear()
        await RemoteControlDiagnostics.clear()
        await resumeHistoryWrite?.value
        if let scope = resumeHistoryScope { await resumeHistory.remove(scope: scope) }
        do { try await songIdentification.eraseAccountFiles() }
        catch { self.error = "Your account was deleted, but Tagged songs could not be removed from this device." }
        await logout()
        accountDeleted = true
    }
    func logout() async {
        guard !signingOut else { return }
        signingOut=true; authenticationGeneration=UUID(); signedIn=false; restoring=true
        songLinkGeneration = UUID(); pendingSongLink = nil; songLinkTask?.cancel(); songLinkTask = nil
        homeQuickActions.authenticationChanged(authenticationGeneration); resumeHistoryScope = nil
        quickActionMessage = nil
        songIdentification.clear(); voiceSearch.cancel(); musicPlayerPresented = false
        defer {
            signingOut=false; restoring=false
            homeQuickActions.restored(authentication: authenticationGeneration, signedIn: false)
        }
        books.clear(); brandIcon = nil; playback.stop(); musicDownloads.clear(); library.clear(); favorites.clear(); artwork.clear()
        let remoteCleanup = playback.remoteActivity.beginSignOutCleanup()
        await api.logout()
        await remoteCleanup.value
    }
}

@main struct ArrifyApp: App {
    @UIApplicationDelegateAdaptor(ArrifyApplicationDelegate.self) private var applicationDelegate
    @State private var model = AppRuntime.model
    @Environment(\.scenePhase) private var scenePhase
    private var diagnosticContext: DiagnosticContext {
        let music = model.playback, books = model.books
        let mode: DiagnosticContext.Mode = !model.signedIn ? .idle : books.active ? .localAudiobook : music.hasOtherOutput ? .remoteController : music.track != nil ? .localMusic : .idle
        let phase: DiagnosticContext.Phase = mode == .idle ? .idle : books.active
            ? (books.preparing ? .preparing : books.recovery != nil ? .recovering : books.playing ? .playing : .paused)
            : mode == .remoteController ? (music.showsPauseControl ? .playing : .paused)
            : (music.recovering ? .recovering : music.busy ? .preparing : music.playbackProgressConfirmed ? .playing : music.showsPauseControl ? .buffering : .paused)
        // Read only. Never activate the controller's audio session or inspect route names.
        let route: DiagnosticContext.Route = mode == .idle || mode == .remoteController ? .none
            : AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay } ? .airPlay : .local
        return DiagnosticContext(mode: mode, phase: phase, visibility: scenePhase == .active ? .foreground : .background, route: route)
    }
    var body: some Scene {
        WindowGroup {
            Group {
                if model.restoring { ProgressView("Opening Arrify…") }
                else if model.signedIn { MainView(model: model) }
                else { SignInView(model: model) }
            }
            .tint(.green).preferredColorScheme(.dark)
            .onOpenURL { url in
                if url.scheme == "arrify", url.host == "player" {
                    if model.books.active { model.books.presented = true } else { model.musicPlayerPresented = true }
                } else { model.receiveSongLink(url) }
            }
            .onChange(of: model.signedIn && !model.restoring) {
                if model.signedIn && !model.restoring { model.openPendingSongLink() }
            }
            .fullScreenCover(isPresented: Binding(get: { model.songIdentification.presented || model.musicPlayerPresented || model.books.presented }, set: { visible in
                if !visible { model.songIdentification.close(); model.musicPlayerPresented = false; model.books.presented = false }
            })) {
                Group {
                    if model.songIdentification.presented { SongIdentificationView(model: model) }
                    else if model.books.presented { AudiobookPlayer(model: model) }
                    else { NowPlayingView(model: model) }
                }.tint(.green).preferredColorScheme(.dark)
            }
            .sheet(isPresented: Binding(get: { model.voiceSearch.presented }, set: { if !$0 { model.voiceSearch.cancel() } })) {
                VoiceSearchView(store: model.voiceSearch).tint(.green)
            }
            .alert("Account deleted", isPresented: $model.accountDeleted) {
                Button("OK", role: .cancel) {}
            } message: { Text("Your account and personal data have been deleted. You are signed out on all devices.") }
            .alert("Resume playback", isPresented: Binding(get: { model.quickActionMessage != nil }, set: { if !$0 { model.quickActionMessage = nil } })) {
                Button("OK", role: .cancel) { model.quickActionMessage = nil }
            } message: { Text(model.quickActionMessage ?? "") }
            .task {
                model.songIdentification.setForeground(scenePhase == .active)
                PlaybackDiagnostics.event("launch build=" + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"))
                PlaybackDiagnostics.configure(active: scenePhase == .active)
                await AppRuntime.setPhoneActive(scenePhase == .active)
                await model.restore()
            }
            .onChange(of: diagnosticContext, initial: true) {
                PerformanceDiagnostics.update(diagnosticContext)
                model.playback.resilience.executionAllowed(scenePhase == .active || model.playback.isPlaying || model.books.playing)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSProcessInfoPowerStateDidChange)) { _ in model.playback.resilience.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in PerformanceDiagnostics.memoryWarning() }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in PerformanceDiagnostics.update(diagnosticContext) }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue { model.songIdentification.stop(); model.voiceSearch.cancel() }
            }
            .onChange(of: scenePhase) {
                if scenePhase == .background { model.songIdentification.setForeground(false); model.voiceSearch.cancel() }
                if scenePhase == .active { model.songIdentification.setForeground(true) }
                if scenePhase != .active { model.playback.checkpointMusicForBackground() }
                if scenePhase == .active { model.playback.remoteActivity.foregroundEntered() }
                Task { await AppRuntime.setPhoneActive(scenePhase == .active) }
                PlaybackDiagnostics.event("scene=\(scenePhase)")
                PlaybackDiagnostics.configure(active: scenePhase == .active)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { _ in PlaybackDiagnostics.record("keyboard-frame-change") }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in PlaybackDiagnostics.record("keyboard-hidden") }
        }
    }
}

struct SignInView: View {
    @Bindable var model: AppModel
    @State private var username = ""
    @State private var password = ""
    @State private var submitting = false
    @State private var creatingAccount = false
    @State private var recoveringAccount = false
    @State private var deletingAccount = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Image("BrandLogo").resizable().scaledToFit().frame(height: 96).frame(maxWidth: .infinity).accessibilityHidden(true)
                    Text("Your music. Wherever you listen.").font(.title2.bold())
                    Text("Sign in with your Arrify account.").foregroundStyle(.secondary)
                }
                Section { Link("Privacy policy", destination: URL(string: "https://arrify.robnets.com/privacy")!).accessibilityIdentifier("privacyPolicy") }
                Section("Server") {
                    TextField("Public server address", text: $model.endpoint)
                        .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityIdentifier("serverAddress")
                    DisclosureGroup("Local network address (optional)") {
                        TextField("https://local.example.com", text: $model.homeEndpoint)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Text("Use HTTPS. Arrify verifies and prefers the local network address when reachable, then falls back to public.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Account") {
                    TextField("Username", text: $username).textContentType(.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("username")
                    AccountPasswordField(title: "Password", text: $password, identifier: "password", newPassword: false)
                }
                if let error = model.error { Section { Text(error).foregroundStyle(.orange) } }
                Section {
                    Button {
                        submitting = true
                        Task { await model.login(username: username, password: password); password = ""; submitting = false }
                    } label: {
                        HStack { Spacer(); if submitting { ProgressView() }; Text("Sign in").bold(); Spacer() }
                    }.disabled(submitting || username.isEmpty || password.isEmpty).accessibilityIdentifier("signIn")
                }
                Section {
                    Button("Forgot password?") { recoveringAccount = true }
                    Button("Create account") { creatingAccount = true }.accessibilityIdentifier("createAccount")
                    Button("Delete an existing account", role: .destructive) { deletingAccount = true }.accessibilityIdentifier("deleteExistingAccount")
                }
            }.navigationTitle("Arrify")
                .sheet(isPresented: $recoveringAccount) { AccountRecoveryView(model: model) }
                .sheet(isPresented: $creatingAccount) { CreateAccountView(model: model) }
                .sheet(isPresented: $deletingAccount) { NavigationStack { DeleteAccountView(model: model, signedIn: false) } }
        }
    }
}

struct MainView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = "Home"
    @State private var libraryRoot = UUID()
    var body: some View {
        ZStack {
            if UIDevice.current.userInterfaceIdiom == .pad {
                TabletShell(model: model) { model.musicPlayerPresented = true }
            } else { tabs }
        }.onChange(of: model.musicPlayerPresented) { PlaybackDiagnostics.record("player-presented=\(model.musicPlayerPresented)") }
        .onChange(of: selectedTab) { old, new in
            if old == "Search" { PlaybackDiagnostics.event("search-tab-left") }
            if new == "Search" { PlaybackDiagnostics.event("search-tab-entered") }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                Task { await model.books.refresh() }
                Task { await model.refreshBranding() }
            }
        }
        .task { await model.refreshBranding(); await model.favorites.refresh() }
        .task(id: scenePhase == .active && (model.library.needsRecovery || model.favorites.needsRecovery)) {
            #if DEBUG
            // The manual-Retry UI fixture must retain its simulated error until
            // the test taps Retry, independently of slow simulator interactions.
            if ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1",
               ProcessInfo.processInfo.environment["ARRIFY_UI_MANUAL_READ_RETRY"] == "1" { return }
            #endif
            guard scenePhase == .active else { return }
            var attempt = 0
            while model.signedIn, model.library.needsRecovery || model.favorites.needsRecovery {
                do { try await Task.sleep(for: .seconds([10.0, 30.0, 60.0][min(attempt, 2)] * Double.random(in: 0.8...1.2))) }
                catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                await model.recoverReads(); attempt += 1
            }
        }
    }
    private var tabs: some View {
        TabView(selection: Binding(get: { selectedTab }, set: { value in
            if value == "Library" { libraryRoot = UUID() }; selectedTab = value
        })) {
            Tab("Home", systemImage: "house", value: "Home") { withPlayer(HomeScreen(model: model)) }
            Tab("Library", systemImage: "square.stack", value: "Library") { withPlayer(LibraryHome(model: model).id(libraryRoot)) }
            Tab("Channels", systemImage: "antenna.radiowaves.left.and.right", value: "Channels") { withPlayer(NavigationStack { CollectionScreen(model: model, section: "channels", title: "Channels") }) }
            Tab("Search", systemImage: "magnifyingglass", value: "Search", role: .search) { withPlayer(SearchScreen(model: model), searchHost: true) }
            Tab("Settings", systemImage: "gearshape", value: "Settings") { withPlayer(SettingsView(model: model)) }
        }
        .tabViewStyle(.sidebarAdaptable)
    }
    @ViewBuilder private func withPlayer<Content: View>(_ content: Content, searchHost: Bool = false) -> some View {
        // Reserve the footer's actual height outside navigation/scroll content.
        // A fixed scroll margin cannot cover banners, wrapping text, and errors.
        if searchHost {
            PhoneSearchPlayerLayout(content: content, footer: phoneFooter, isActive: selectedTab == "Search")
        } else {
            VStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                phoneFooter
            }
        }
    }
    private var phoneFooter: PhonePlaybackFooter {
        PhonePlaybackFooter(model: model, openPlayer: { model.musicPlayerPresented = true }, browseMusic: {
            libraryRoot = UUID(); selectedTab = "Library"
        })
    }
}

/// Keyboard transitions resize Search content without invalidating the TabView
/// definition while UIKit is selecting a tab or changing its first responder.
private struct PhoneSearchPlayerLayout<Content: View>: View {
    let content: Content
    let footer: PhonePlaybackFooter
    let isActive: Bool
    @State private var keyboardVisible = false
    var body: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            // iOS places the search field directly above its keyboard. Keep
            // playback controls out of that input area and restore them afterward.
            if !isActive || !keyboardVisible { footer }
        }
        .onChange(of: isActive) { if !isActive { keyboardVisible = false } }
        .onDisappear { keyboardVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            guard isActive else { return }
            PlaybackDiagnostics.event("search-keyboard-will-show")
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            guard isActive else { return }
            PlaybackDiagnostics.event("search-keyboard-did-show")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            guard isActive else { return }
            PlaybackDiagnostics.event("search-keyboard-will-hide")
            keyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            guard isActive else { return }
            PlaybackDiagnostics.event("search-keyboard-did-hide")
        }
    }
}

/// Observe fast-changing playback state below the tab-definition owner.
private struct PhonePlaybackFooter: View {
    let model: AppModel
    let openPlayer: () -> Void
    let browseMusic: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            if model.books.active { AudiobookMiniPlayer(model:model) }
            else {
            // Keep status beside playback controls and out of search fields.
            if model.playback.downloadedSyncConflict { DownloadedPlaybackConflictView(playback: model.playback) }
            if model.playback.offersTakeover {
                PlaybackTakeoverBanner(playback: model.playback)
            }
            if model.playback.showsConnectionRecoveryNotice {
                Label("Reconnecting… Playback continues where possible.", systemImage: "wifi.exclamationmark")
                    .font(.footnote).padding().frame(maxWidth: .infinity).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            if let message = RemoteControlPolicy.supplementaryMessage(model.playback.message, needsTakeover: model.playback.needsTakeover) {
                Text(message).font(.footnote).padding().frame(maxWidth: .infinity)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("playbackStatusMessage")
            }
            if UIDevice.current.userInterfaceIdiom != .pad {
                if model.playback.track != nil {
                    MiniPlayerView(playback: model.playback, expand: openPlayer).background(.regularMaterial, in: Capsule())
                } else {
                    EmptyPlayerView(browse: browseMusic)
                }
            }
            }
        }.padding(.horizontal, 16).padding(.bottom, 8)
            // Keep the compact controls from consuming the browsing viewport.
            // The expanded player and primary content retain full Dynamic Type.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("phonePlaybackFooter")
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        if let image = model.brandIcon { Image(uiImage: image).resizable().scaledToFit().frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10)) }
                        Text("Arrify").font(.title2.bold())
                    }
                }
                Section { Link("Privacy policy", destination: URL(string: "https://arrify.robnets.com/privacy")!).accessibilityIdentifier("privacyPolicy") }
                Section("Connection") { NavigationLink("Server addresses") { ServerAddressesView(model: model) } }
                if model.books.enabled { Section { NavigationLink("Audiobooks") { AudiobookSettings(books:model.books) } } }
                Section("Audio") {
                    Picker("Quality", selection: Binding(get: { model.playback.profile }, set: { model.playback.profile = $0 })) {
                        Text("Original").tag("original"); Text("AAC").tag("aac"); Text("MP3").tag("mp3")
                    }
                    Text("Applies to the next song.").font(.footnote).foregroundStyle(.secondary)
                    NavigationLink("Sound") { NativeSoundSettingsView(sound: model.playback.sound) }
                    NavigationLink("Playback diagnostics") { PlaybackDiagnosticsView() }
                    #if DEBUG
                    NavigationLink("Audio output diagnostics") { AudioRouteDiagnosticsView(playback: model.playback) }
                    #endif
                }
                Section("Siri") { SiriAuthorizationRow() }
                Section("Lock Screen") {
                    Toggle("Automatic Lock Screen controls", isOn: Binding(get: { model.playback.remoteActivity.automatic }, set: { model.playback.remoteActivity.automatic = $0 }))
                    Text("Follow playback from another device on the same account while connected to Wi-Fi on the same local network. Open Arrify once to connect; iOS manages Lock Screen availability.").font(.footnote)
                    Text(model.playback.remoteActivity.status).font(.footnote).foregroundStyle(.secondary)
                    if model.playback.remoteActivity.active {
                        Button("Stop Lock Screen controls") { model.playback.remoteActivity.automatic = false }
                    }
                    if let error = model.playback.remoteActivity.error {
                        Text(error).font(.footnote).foregroundStyle(.orange)
                    }
                    if model.playback.remoteActivity.error != nil || model.playback.remoteActivity.needsPresentationRetry {
                        Button("Retry connection") {
                            Task {
                                let playback=model.playback
                                await playback.remoteActivity.retry(state:playback.state,track:playback.track,
                                    destination:playback.displayOutputName,ownsOutput:playback.ownsOutput)
                            }
                        }.disabled(model.playback.remoteActivity.connecting)
                    }
                }
                Section("Artwork cache") {
                    Text("Recently viewed covers are kept on this device, up to 100 MB. They can be reused after signing back into the same account.").font(.footnote)
                    Button("Clear artwork cache") { Task { await model.artwork.clearPersistentCache() } }
                }
                Section("Device cache") {
                    NavigationLink("Listening cache") { ListeningCacheSettings(playback: model.playback) }
                    CacheStatusView(cache: model.playback.cache, items: model.playback.cacheStatusItems)
                }
                Section("Account") {
                    NavigationLink { DeleteAccountView(model: model, signedIn: true) } label: { Text("Delete account").foregroundStyle(.red) }.accessibilityIdentifier("deleteAccountSettings")
                    Button("Sign out", role: .destructive) { Task { await model.logout() } }
                }
                Section { Text("Arrify • \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown") (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"))").foregroundStyle(.secondary).accessibilityIdentifier("settingsBuildVersion") }
            }.navigationTitle("Settings").task { await model.refreshBranding() }
        }
    }
}

struct ArtworkView: View {
    let image: UIImage?
    @ObservedObject var artwork: ArtworkStore
    var body: some View {
        Group {
            if let image = image ?? artwork.placeholderImage { Image(uiImage: image).resizable().scaledToFit() }
            else { Rectangle().fill(.white.opacity(0.05)).overlay { Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.green) } }
        }.accessibilityHidden(true)
    }
}

struct ServerAddressesView: View {
    @Bindable var model: AppModel
    @State private var publicAddress = ""
    @State private var homeAddress = ""
    @State private var saving = false
    @State private var result: String?
    var body: some View {
        Form {
            Section("Public server") {
                TextField("https://music.example.com", text: $publicAddress)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Section("Local network server · optional") {
                TextField("https://local.example.com", text: $homeAddress)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Arrify uses this address only after verifying it is the same server. Both addresses need a valid HTTPS certificate.").font(.footnote)
            }
            Section {
                HStack { ServerConnectionBadge(connection: model.playback.serverConnection); Text(model.playback.serverConnection.detail).font(.footnote) }
                if let notice = model.playback.serverConnection.homeNotice { Text(notice).font(.footnote) }
                if let result { Text(result).font(.footnote) }
                Button(saving ? "Verifying…" : "Save addresses") {
                    saving = true; result = nil
                    Task {
                        do {
                            try await model.api.updateAddresses(publicAddress: publicAddress, homeAddress: homeAddress)
                            model.endpoint = publicAddress; model.homeEndpoint = homeAddress
                            await model.playback.reconcile(); result = "Addresses saved."
                        } catch { result = error.localizedDescription }
                        saving = false
                    }
                }.disabled(saving)
            }
        }.navigationTitle("Server addresses")
            .onAppear { publicAddress = model.endpoint; homeAddress = model.homeEndpoint }
    }
}
