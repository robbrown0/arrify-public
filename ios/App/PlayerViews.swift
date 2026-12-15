import SwiftUI
import ArrifyCore
import AVKit
import MediaPlayer

struct EmptyPlayerView: View {
    let browse: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Group {
            if sizeClass == .compact && typeSize.isAccessibilitySize {
                Button(action: browse) {
                    Label("Browse music", systemImage: "music.note")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.tint(.green).accessibilityHint("Choose something to play")
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary)
                        .frame(width: 40, height: 40).accessibilityHidden(true)
                    Text("Choose something to play").font(.subheadline)
                    Spacer(minLength: 8)
                    Button("Browse music", action: browse).font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44).tint(.green)
                }
            }
        }.padding(.horizontal, 16).padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            .accessibilityIdentifier("emptyPlayer")
    }
}

struct MiniPlayerView: View {
    @Bindable var playback: PlaybackCoordinator
    let expand: () -> Void
    var body: some View {
        if let track = playback.track {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button(action: expand) {
                        HStack(spacing: 10) {
                            ArtworkView(image: playback.artwork, artwork: playback.artworkStore).frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Now playing, \(track.title), \(track.artist)").accessibilityIdentifier("expandPlayer")
                    if !playback.serverConnection.connected || playback.serverConnection.degraded { ServerConnectionBadge(connection: playback.serverConnection) }
                    AirPlayPicker(enabled: playback.controlsLocalOutput, onDismiss: { playback.outputSelectionChanged() }, onPresent: { playback.refreshOutput(trigger: "picker-presented") }).frame(width: 44, height: 44).accessibilityIdentifier("miniAirPlay")
                    Button { Task { await playback.send(playback.showsPauseControl ? "pause" : "resume") } } label: {
                        Image(systemName: playback.showsPauseControl ? "pause.fill" : "play.fill")
                            .font(.system(size: 21, weight: .semibold)).frame(width: 44, height: 44).overlay { PlaybackProgressRing(progress: playback.progress).padding(3) }
                    }.accessibilityLabel(playback.showsPauseControl ? "Pause" : "Play")
                    Button { Task { await playback.send("next") } } label: {
                        Image(systemName: "forward.end.fill").opacity(playback.skipPending ? 0 : 1).overlay { if playback.skipPending { ProgressView().tint(.green) } }.font(.system(size: 19)).frame(width: 44, height: 44)
                    }.accessibilityLabel(playback.skipPending ? "Skipping" : "Next song").disabled(playback.skipPending)
                }.padding(.horizontal, 10).padding(.vertical, 8)
            }.foregroundStyle(.white)
        }
    }
}

/// Presentation only: an unknown media length must not look like completion.
struct PlaybackPositionSlider: View {
    let timeline: PlaybackTimeline
    let ownsOutput: Bool
    @Binding var seeking: Bool
    @Binding var seekPosition: Double
    let seek: (Double) -> Void

    var range: ClosedRange<Double> { 0...max(1, timeline.duration ?? 0) }
    var enabled: Bool { timeline.duration != nil && ownsOutput }
    var value: Binding<Double> {
        Binding(get: {
            guard timeline.duration != nil else { return 0 }
            let position = seeking ? seekPosition : timeline.position
            return min(range.upperBound, max(0, position.isFinite ? position : 0))
        }, set: { seekPosition = $0 })
    }
    func editingChanged(_ editing: Bool) {
        guard enabled else { seeking = false; return }
        if editing { seekPosition = timeline.position }
        let target = value.wrappedValue
        seeking = editing
        if !editing { seek(target) }
    }
    var body: some View {
        Slider(value: value, in: range, onEditingChanged: editingChanged)
            .disabled(!enabled).accessibilityLabel("Playback position")
    }
}

struct NowPlayingView: View {
    let model: AppModel
    private var playback: PlaybackCoordinator { model.playback }
    private var favorites: FavoritesStore { model.favorites }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var showQueue = false
    @State private var showArtwork = false
    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width >= 700 && proxy.size.width > proxy.size.height && !dynamicTypeSize.isAccessibilitySize
            let tablet = UIDevice.current.userInterfaceIdiom == .pad
            ZStack {
                PlayerBackdrop(image: playback.artwork)
                ScrollView {
                    VStack(spacing: 20) {
                        HStack {
                            Button("Close player", systemImage: "chevron.down") { dismiss() }
                                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                            Text(playback.contextName).font(.subheadline.weight(.semibold)).lineLimit(1).frame(maxWidth: .infinity)
                            if let track = playback.track {
                                SongActionsMenu(track: track, model: model, includesSleepTimer: true).equatable()
                            }
                        }
                        if landscape {
                            HStack(alignment: .center, spacing: 36) {
                                cover.frame(width: min(proxy.size.width * 0.4, max(120, proxy.size.height - 110)))
                                controls.frame(maxWidth: 480)
                            }
                        } else {
                            PortraitPlayerLayout(
                                availableHeight: max(0, proxy.size.height - 100),
                                maximumArtworkWidth: max(0, proxy.size.width - (tablet ? 96 : 48)),
                                maximumControlsWidth: tablet ? 640 : 520
                            ) {
                                cover
                                controls
                            }
                        }
                    }.padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 24)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                }
            }.accessibilityIdentifier("fullScreenPlayer").foregroundStyle(.white).tint(.white)
        }.onAppear { PlaybackDiagnostics.record("expanded-player-appeared") }
            .onDisappear { PlaybackDiagnostics.record("expanded-player-disappeared") }
            .onChange(of: showQueue) { PlaybackDiagnostics.record("queue-presented=\(showQueue)") }
            .onChange(of: showArtwork) { PlaybackDiagnostics.record("artwork-presented=\(showArtwork)") }
            .sheet(isPresented: $showQueue) { UpNextView(playback: playback) }
            .fullScreenCover(isPresented: $showArtwork) { ArtworkPresentationView(playback: playback) }
    }
    private var cover: some View {
        Button { showArtwork = true } label: {
            ArtworkView(image: playback.artwork, artwork: playback.artworkStore).aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.25), radius: 20, y: 12)
        }.buttonStyle(.plain).accessibilityLabel("Show artwork")
    }
    private var remainingTime: String {
        guard let duration = playback.timeline.duration else { return "–:––" }
        let seconds = seeking ? max(0, duration - seekPosition).rounded(.up) : playback.timeline.remainingDisplaySeconds
        guard let seconds else { return "–:––" }
        return "−" + time(seconds)
    }
    private var controls: some View {
        VStack(spacing: 18) {
            HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(playback.track?.title ?? "Nothing playing").font(.title2.bold()).lineLimit(2)
                Text(playback.track?.artist ?? "").font(.title3).foregroundStyle(.white.opacity(0.65)).lineLimit(2)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let track = playback.track {
                MusicDownloadedBadge(ready: model.musicDownloads.isDownloaded(track.id))
                    .accessibilityIdentifier("nowPlayingDownloadedBadge")
                FavoriteButton(favorites: favorites, track: track)
            }
            }
            FavoritesRefreshStatus(favorites: favorites)
            if playback.downloadedSyncConflict { DownloadedPlaybackConflictView(playback: playback) }
            if playback.sleepTimer.isActive {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Label("Sleep timer · \(playback.sleepTimer.remaining(at: context.date))", systemImage: "moon.zzz")
                        .font(.caption).foregroundStyle(.green).monospacedDigit()
                        .accessibilityIdentifier("musicSleepTimerStatus")
                }
            }
            if let message = RemoteControlPolicy.supplementaryMessage(playback.message, needsTakeover: playback.needsTakeover) {
                HStack { Text(message).font(.caption); Button("Retry") { playback.retry() } }
            }
            if let transition = playback.transitionMessage { Text(transition).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("playbackTransition") }
            VStack(spacing: 4) {
                PlaybackPositionSlider(timeline: playback.timeline, ownsOutput: playback.controlsLocalOutput,
                                       seeking: $seeking, seekPosition: $seekPosition) { position in
                    Task { await playback.send("seek", seek: position) }
                }
                HStack {
                    Text(time(seeking ? seekPosition : playback.position)); Spacer()
                    Text(remainingTime)
                }.font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
            }
            HStack {
                Button { Task { await playback.send("shuffle") } } label: {
                    Image(systemName: "shuffle").font(.title3).foregroundStyle(playback.shuffleEnabled ? Color.green : Color.white).frame(width: 44, height: 44)
                }.accessibilityLabel("Shuffle upcoming songs").accessibilityValue(playback.shuffleEnabled ? "on" : "off").disabled(!playback.queueControlsAvailable)
                Spacer(minLength: 4)
                Button { Task { await playback.send("previous") } } label: {
                    Image(systemName: "backward.end.fill").font(.system(size: 27)).frame(width: 44, height: 44)
                }.accessibilityLabel("Previous song").disabled(playback.skipPending)
                Spacer(minLength: 4)
                Button { Task { await playback.send(playback.showsPauseControl ? "pause" : "resume") } } label: {
                    ZStack {
                        Circle().fill(.white)
                        if playback.busy { ProgressView().tint(.black) }
                        else { Image(systemName: playback.showsPauseControl ? "pause.fill" : "play.fill").font(.system(size: 30, weight: .semibold)).foregroundStyle(.black) }
                    }.frame(width: 68, height: 68).padding(5).overlay { PlaybackProgressRing(progress: playback.progress) }
                }.accessibilityLabel(playback.showsPauseControl ? "Pause" : "Play").accessibilityIdentifier("expandedPlayPause")
                Spacer(minLength: 4)
                Button { Task { await playback.send("next") } } label: {
                    Image(systemName: "forward.end.fill").opacity(playback.skipPending ? 0 : 1).overlay { if playback.skipPending { ProgressView().tint(.green) } }.font(.system(size: 27)).frame(width: 44, height: 44)
                }.accessibilityLabel(playback.skipPending ? "Skipping" : "Next song").disabled(playback.skipPending)
                Spacer(minLength: 4)
                Button { Task { await playback.cycleRepeat() } } label: {
                    Image(systemName: playback.repeatMode == "one" ? "repeat.1" : "repeat")
                        .font(.title3).foregroundStyle(playback.repeatMode == "off" ? Color.white : Color.green)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Repeat").accessibilityValue(playback.repeatMode)
                    .disabled(!playback.queueControlsAvailable)
            }.buttonStyle(.plain)
            if playback.hasOtherOutput {
                if playback.offersTakeover { PlaybackTakeoverBanner(playback: playback, actionIdentifier: "fullScreenTakeOverPlayback").tint(.green) }
            } else {
                SystemVolumeSlider(onCreate: { playback.expandedVolumeView = $0 })
                    .frame(height: 44).padding(.top, 6)
                    .accessibilityIdentifier("localVolumeControl")
            }
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    ServerConnectionBadge(connection: playback.serverConnection)
                }.frame(width: 92, alignment: .leading)
                VStack(spacing: 0) {
                    AirPlayPicker(enabled: playback.controlsLocalOutput, onDismiss: { playback.outputSelectionChanged() }, onPresent: { playback.refreshOutput(trigger: "picker-presented") }).frame(width: 54, height: 44).accessibilityIdentifier("playerAirPlay")
                    Text(playback.routeDescription).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityIdentifier("playerOutputDescription")
                }.frame(maxWidth: .infinity)
                Button { showQueue = true } label: { Image(systemName: "list.bullet").frame(width: 44, height: 44) }
                    .accessibilityLabel("Up next").accessibilityIdentifier("upNext")
                    .frame(width: 92, alignment: .trailing)
            }.font(.title3)
        }
    }
    private func time(_ seconds: Double) -> String {
        let n = Int(seconds.isFinite ? max(0, seconds) : 0)
        return "\(n / 60):\(String(format: "%02d", n % 60))"
    }
}

struct PlayerBackdrop: View {
    let image: UIImage?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(white: 0.09)
                if let image, !reduceTransparency {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .blur(radius: 70).opacity(0.35)
                }
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
            }.clipped()
        }.ignoresSafeArea().accessibilityHidden(true)
    }
}

struct UpNextView: View {
    @Bindable var playback: PlaybackCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [QueueEntry] = []
    @State private var revision: Int?
    @State private var nextOffset: Int?
    @State private var total = 0
    @State private var editing = false
    @State private var loading = false
    @State private var loadGeneration = UUID()
    @State private var error: String?
    @State private var following = true
    @State private var editMode: EditMode = .inactive
    @State private var viewport = CGRect.zero
    @State private var failedOffset = 0
    @ViewBuilder var body: some View {
        if playback.downloadedQueue != nil { DownloadedUpNextView(playback: playback) }
        else { remoteQueue }
    }
    private var remoteQueue: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                if let track = playback.track {
                    Section {
                        trackRow(track, status: playback.rowStatus(for: track.id))
                            .background { NativeListScrollObserver { following = false }.accessibilityHidden(true) }
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(playback.rowStatus(for: track.id)?.rawValue ?? "")
                            .listRowBackground(Color.green.opacity(0.12))
                            .accessibilityIdentifier("queueCurrentTrack").id("current")
                    } header: { Text("Current track") } footer: { Text(playback.contextName) }
                }
                Section("Up Next · \(total)") {
                    ForEach(entries) { entry in
                        Button { Task { await change("queue_jump", index: entry.index) } } label: {
                            HStack { trackRow(entry.track); Spacer(); Image(systemName: "play.fill").font(.caption) }
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("Play queued \(entry.track.title)")
                            .accessibilityIdentifier("queueEntry-\(entry.index)")
                            .contextMenu {
                                Button("Play now", systemImage: "play.fill") { Task { await change("queue_jump", index: entry.index) } }
                                if playback.queueControlsAvailable {
                                    Button("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") { Task { await change("reorder", from: entry.index, to: 0) } }
                                    Button("Remove", systemImage: "minus.circle", role: .destructive) { Task { await change("remove", index: entry.index) } }
                                }
                            }
                    }.onDelete { offsets in
                        guard let first = offsets.first, entries.indices.contains(first) else { return }
                        Task { await change("remove", index: entries[first].index) }
                    }.onMove { offsets, destination in
                        guard let first = offsets.first, entries.indices.contains(first) else { return }
                        let target = destination > first ? destination - 1 : destination
                        guard entries.indices.contains(target) else { return }
                        Task { await change("reorder", from: entries[first].index, to: entries[target].index) }
                    }.deleteDisabled(!playback.queueControlsAvailable)
                        .moveDisabled(!playback.queueControlsAvailable)
                    if let error {
                        Text(error).foregroundStyle(.orange)
                        Button("Retry") { Task { await load(offset: failedOffset, preservingPages: failedOffset == 0) } }.disabled(loading)
                    }
                    if error == nil, let nextOffset {
                        AutomaticCatalogPage(offset: nextOffset, loading: loading, viewport: viewport) { await load(offset: nextOffset) }.id(nextOffset)
                    }
                    else if loading { ProgressView() }
                    else if entries.isEmpty { Text("Nothing queued.").foregroundStyle(.secondary) }
                }
            }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewport = $0 }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting || phase == .tracking { following = false }
                }
                .onChange(of: editMode) { if editMode.isEditing { following = false } }
                .onChange(of: playback.state?.currentTrackId) { if following { proxy.scrollTo("current", anchor: .top) } }
                .safeAreaInset(edge: .bottom) {
                    if !following && !editMode.isEditing {
                        Button("Show playing song", systemImage: "speaker.wave.2.fill") { following = true; proxy.scrollTo("current", anchor: .top) }
                            .buttonStyle(.borderedProminent).tint(.green).foregroundStyle(.black).padding(8)
                    }
                }
                .environment(\.editMode, $editMode)
                .navigationTitle("Queue").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { if playback.queueControlsAvailable { EditButton() } }
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                }
                .task(id: playback.state?.queueRevision) { await load(preservingPages: true) }
                .refreshable { await load() }
                .disabled(editing)
            }
        }.presentationDetents([.large])
    }
    private func trackRow(_ track: Track, status: TrackPlaybackStatus? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(track.title).lineLimit(2).foregroundStyle(status == nil ? Color.primary : Color.green)
            Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            if let status { TrackPlaybackLabel(status: status) }
        }.accessibilityElement(children: .combine).accessibilityValue(status?.rawValue ?? "")
    }
    private func load(offset: Int = 0, preservingPages: Bool = false) async {
        guard offset == 0 || !loading else { return }
        let generation = UUID(); loadGeneration = generation; loading = true; error = nil
        defer { if loadGeneration == generation { loading = false } }
        do {
            let result = try await QueueWindow.load(api: playback.api, offset: offset, revision: revision,
                retaining: preservingPages ? entries.count : 0, valid: { loadGeneration == generation })
            guard loadGeneration == generation, !Task.isCancelled else { return }
            let page = result.page
            if offset == 0 { entries = result.items } else { entries += result.items }
            revision = page.revision; nextOffset = page.nextOffset; total = page.total
        } catch {
            if loadGeneration == generation, !Task.isCancelled { failedOffset = offset; self.error = "Queue changed or unavailable. Pull to refresh." }
        }
    }
    private func change(_ action: String, index: Int? = nil, from: Int? = nil, to: Int? = nil) async {
        guard !editing else { return }; editing = true
        defer { editing = false }
        await playback.send(action, index: index, from: from, to: to, revision: revision)
        await load(preservingPages: true)
    }
}

/// A clean foreground canvas for screen mirroring; audio routing remains system-owned.
struct ArtworkPresentationView: View {
    @Bindable var playback: PlaybackCoordinator
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                ArtworkView(image: playback.artwork, artwork: playback.artworkStore).frame(width: min(proxy.size.width, proxy.size.height), height: min(proxy.size.width, proxy.size.height))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack {
                    HStack { Button("Close artwork", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle()); Spacer() }
                    Spacer()
                }.padding()
            }.tint(.white)
        }.accessibilityIdentifier("artworkPresentation")
    }
}

struct AirPlayPicker: UIViewRepresentable {
    var enabled = true
    var onDismiss: () -> Void = {}
    var onPresent: () -> Void = {}
    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss, onPresent: onPresent) }
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onDismiss: () -> Void
        var onPresent: () -> Void
        init(onDismiss: @escaping () -> Void, onPresent: @escaping () -> Void) { self.onDismiss = onDismiss; self.onPresent = onPresent }
        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { onPresent() }
        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) { onDismiss() }
    }
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(); view.tintColor = .white; view.activeTintColor = .systemGreen
        view.prioritizesVideoDevices = false; view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        context.coordinator.onDismiss = onDismiss; context.coordinator.onPresent = onPresent
        uiView.isUserInteractionEnabled = enabled
        uiView.isAccessibilityElement = !enabled
        uiView.accessibilityLabel = enabled ? nil : "AirPlay unavailable"
        uiView.alpha = enabled ? 1 : 0.35
        uiView.accessibilityHint = enabled ? nil : "Play on this device to choose an AirPlay speaker"
        if enabled { uiView.accessibilityTraits.remove(.notEnabled) }
        else { uiView.accessibilityTraits.insert(.notEnabled) }
    }
}

struct PlaybackTakeoverBanner: View {
    @Bindable var playback: PlaybackCoordinator
    var actionIdentifier = "takeOverPlayback"
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 16))
        layout {
            Text(playback.showsPauseControl ? "Playing on another device" : "Playback on another device")
                .font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Button("Play here") { Task { await playback.send("takeover") } }
                .foregroundStyle(.green)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .accessibilityIdentifier(actionIdentifier)
        }
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct TabletPlayerBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var playback: PlaybackCoordinator
    let expand: () -> Void
    @State private var showQueue = false
    var body: some View {
        if let track = playback.track {
            TabletPlayerLayout(stacked: dynamicTypeSize.isAccessibilitySize) {
                Button(action: expand) {
                    HStack(spacing: 12) {
                        ArtworkView(image: playback.artwork, artwork: playback.artworkStore).frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title).font(.headline).lineLimit(2)
                            Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            Text(playback.contextName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Now playing, \(track.title), \(track.artist)").accessibilityIdentifier("expandPlayer")
                VStack(spacing: 8) {
                    HStack(spacing: 16) {
                        Button { Task { await playback.send("previous") } } label: { Image(systemName: "backward.end.fill").frame(width: 44, height: 44) }.accessibilityLabel("Previous song").disabled(playback.skipPending)
                        Button { Task { await playback.send(playback.showsPauseControl ? "pause" : "resume") } } label: {
                            Image(systemName: playback.showsPauseControl ? "pause.fill" : "play.fill").font(.title2).frame(width: 48, height: 48).background(.white.opacity(0.08), in: Circle()).padding(4).overlay { PlaybackProgressRing(progress: playback.progress) }
                        }.accessibilityLabel(playback.showsPauseControl ? "Pause" : "Play")
                        Button { Task { await playback.send("next") } } label: { Image(systemName: "forward.end.fill").opacity(playback.skipPending ? 0 : 1).overlay { if playback.skipPending { ProgressView().tint(.green) } }.frame(width: 44, height: 44) }.accessibilityLabel(playback.skipPending ? "Skipping" : "Next song").disabled(playback.skipPending)
                    }
                }.frame(width: 180)
                HStack(spacing: 12) {
                if !playback.hasOtherOutput {
                    SystemVolumeSlider(centersNativeHeight: true).frame(minWidth: 44, maxWidth: 130, minHeight: 44, maxHeight: 44)
                        .accessibilityIdentifier("localVolumeControl")
                }
                if !playback.serverConnection.connected || playback.serverConnection.degraded { ServerConnectionBadge(connection: playback.serverConnection) }
                AirPlayPicker(enabled: playback.controlsLocalOutput, onDismiss: { playback.outputSelectionChanged() }, onPresent: { playback.refreshOutput(trigger: "picker-presented") }).frame(width: 44, height: 44)
                Button { showQueue = true } label: { Image(systemName: "list.bullet").frame(width: 44, height: 44) }.accessibilityLabel("Up next")
                }
            }.padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 16).padding(.vertical, 8).foregroundStyle(.white)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("tabletPlayer")
                .sheet(isPresented: $showQueue) { UpNextView(playback: playback) }
        }
    }
}

struct CacheStatusView: View {
    @Bindable var cache: AudioCache
    let items: [BufferEntry]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(ByteCountFormatter.string(fromByteCount: Int64(cache.downloadedBytes), countStyle: .memory)) cached").font(.headline)
            ForEach(Array(items.prefix(4).enumerated()), id: \.offset) { offset, item in
                HStack {
                    Text(offset == 0 ? "Current song" : "Next \(offset)")
                    Spacer()
                    Text(item.state == "ready" ? "Ready" : item.state == "downloading" ? "Downloading…" : item.state.capitalized).foregroundStyle(.secondary)
                    if item.state == "ready" { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                }.font(.subheadline)
            }
            if items.count > 4 {
                Text("\(items.dropFirst(4).filter { $0.state == "ready" }.count) more songs ready ahead").font(.footnote)
            }
            Text("Temporary music for smoother listening. Your cache size, connection, and data preferences control how much is saved. Downloaded audiobooks are stored separately.").font(.footnote).foregroundStyle(.secondary)
        }.accessibilityIdentifier("cacheStatus")
    }
}


struct PlaybackProgressRing: View {
    let progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.15), lineWidth: 2)
            Circle().trim(from: 0, to: min(1, max(0, progress)))
                .stroke(.green, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ServerConnectionBadge: View {
    let connection: ServerConnection
    @State private var showDetails = false
    private var color: Color { !connection.connected ? .red : connection.degraded ? .yellow : .green }
    var body: some View {
        Button { showDetails = true } label: {
            Image(systemName: connection.home ? "wifi.router" : "globe")
                .font(.callout).foregroundStyle(color).frame(width: 44, height: 44)
        }.buttonStyle(.plain)
            .accessibilityLabel("Server connection: " + (!connection.connected ? "unreachable" : connection.degraded ? "slow or interrupted" : connection.home ? "local network" : "public"))
            .accessibilityIdentifier("serverConnection")
            .sheet(isPresented: $showDetails) {
                ServerConnectionDetails(connection: connection)
            }
    }
}

/// A live, informational sheet rather than an alert requiring acknowledgement.
private struct ServerConnectionDetails: View {
    let connection: ServerConnection
    @Environment(\.dismiss) private var dismiss
    private var status: String {
        !connection.connected ? "Unavailable" : connection.degraded ? "Slow or interrupted" : "Connected"
    }
    private var address: String {
        guard let raw = connection.address else { return "" }
        // Keep ports and paths visible, omitting only the redundant HTTPS scheme.
        return raw.hasPrefix("https://") ? String(raw.dropFirst(8)) : raw
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    row("Status", value: status)
                        .accessibilityIdentifier("connectionStatus")
                    if connection.address != nil {
                        row("Route", value: connection.home ? "Local network" : "Public address")
                            .accessibilityIdentifier("connectionRoute")
                    }
                }
                if connection.address != nil {
                    Section("Server address") {
                        ScrollView(.horizontal) {
                            Text(address).font(.subheadline.monospaced()).lineLimit(1)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("connectionAddress")
                        }
                        .accessibilityHint("Scroll horizontally to read the full address")
                    }
                }
                Section {
                    if !connection.connected || connection.degraded {
                        Text(connection.detail)
                    }
                    if let notice = connection.homeNotice { Text(notice) }
                    Text("The app checks your server while you browse, even when music is paused. It prefers a verified local address when available.")
                }.font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("Server connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(.green)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    private func row(_ title: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer()
                Text(value).foregroundStyle(.secondary).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(value).foregroundStyle(.secondary)
            }
        }.lineLimit(1).accessibilityElement(children: .combine)
    }
}

/// Measure controls at their final width within the layout pass. Never write a
/// measured size into view state: doing so can oscillate during keyboard/sheet
/// transitions and prevent the main run loop from servicing input or playback.
struct PortraitPlayerLayout: Layout {
    var availableHeight: CGFloat
    var maximumArtworkWidth: CGFloat
    var maximumControlsWidth: CGFloat
    private let spacing: CGFloat = 32

    private func dimensions(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (width: CGFloat, controlsWidth: CGFloat, controlsHeight: CGFloat, artwork: CGFloat) {
        let width = max(0, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? maximumControlsWidth)
        let controlsWidth = min(width, maximumControlsWidth)
        let controlsHeight = subviews[1].sizeThatFits(ProposedViewSize(width: controlsWidth, height: nil)).height
        let artwork = max(0, min(width, maximumArtworkWidth, max(160, availableHeight - controlsHeight - spacing)))
        return (width, controlsWidth, controlsHeight, artwork)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let d = dimensions(proposal, subviews)
        return CGSize(width: d.width, height: d.artwork + spacing + d.controlsHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let d = dimensions(ProposedViewSize(width: bounds.width, height: nil), subviews)
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                          proposal: ProposedViewSize(width: d.artwork, height: d.artwork))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY + d.artwork + spacing), anchor: .top,
                          proposal: ProposedViewSize(width: d.controlsWidth, height: d.controlsHeight))
    }
}


/// Reflows the existing controls using the proposed window width, never screen
/// bounds. Keeping the same children preserves native volume/control identity.
struct TabletPlayerLayout: Layout {
    var stacked = false
    private let spacing: CGFloat = 12

    private func arrangement(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (width: CGFloat, sizes: [CGSize], stacked: Bool) {
        let width = max(0, proposal.width ?? 800)
        let vertical = stacked || width < 700
        let widths: [CGFloat] = vertical ? [width, min(180, width), width] : [max(0, width - 464), 180, 260]
        let sizes = zip(subviews, widths).map { view, width in
            view.sizeThatFits(ProposedViewSize(width: width, height: nil))
        }
        return (width, sizes, vertical)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let value = arrangement(proposal, subviews)
        let height = value.stacked ? value.sizes.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, value.sizes.count - 1)) : value.sizes.map(\.height).max() ?? 0
        return CGSize(width: value.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let value = arrangement(ProposedViewSize(width: bounds.width, height: nil), subviews)
        var offset: CGFloat = 0
        for (view, size) in zip(subviews, value.sizes) {
            let point = value.stacked ? CGPoint(x: bounds.midX, y: bounds.minY + offset) : CGPoint(x: bounds.minX + offset, y: bounds.midY)
            view.place(at: point, anchor: value.stacked ? .top : .leading, proposal: ProposedViewSize(size))
            offset += (value.stacked ? size.height : size.width) + spacing
        }
    }
}
