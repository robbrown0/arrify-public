import SwiftUI
import ArrifyCore

struct IdentifySongIcon: View {
    let model: AppModel
    var inToolbar = false
    @ScaledMetric(relativeTo: .title2) private var iconSize: CGFloat = 32
    var body: some View {
        Button { model.songIdentification.start() } label: {
            Image(systemName: "shazam.logo").font(.system(size: inToolbar ? min(iconSize, 32) : iconSize))
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.foregroundStyle(.green).buttonStyle(.plain).disabled(model.voiceSearch.carPlayConnected)
            .accessibilityIdentifier("identifySong")
            .accessibilityLabel("Identify song")
            .accessibilityHint("Listens briefly and saves a match to Tagged songs")
    }
}

struct IdentifySongButton: View {
    let model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Button { model.songIdentification.start() } label: {
            HStack(spacing: 16) {
                Image(systemName: "shazam.logo").font(.system(size: 32)).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Identify song").font(.headline).foregroundStyle(.primary)
                    if !typeSize.isAccessibilitySize {
                        Text("Hear something you like? Tag it here.").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize { Image(systemName: "mic.fill").foregroundStyle(.green) }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain).disabled(model.voiceSearch.carPlayConnected).accessibilityIdentifier("identifySong")
            .accessibilityLabel("Identify song").accessibilityHint("Listens briefly and saves a match to Tagged songs")
    }
}

struct SongIdentificationView: View {
    let model: AppModel
    private var store: SongIdentificationStore { model.songIdentification }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    switch store.phase {
                    case .match(let song, let saved):
                        TaggedSongDetailContent(model: model, song: song, saved: saved)
                        Button("Identify another song", systemImage: "shazam.logo") { store.start() }.buttonStyle(.bordered)
                    default:
                        Image(systemName: "shazam.logo")
                            .font(.system(size: 80)).foregroundStyle(.green)
                            .symbolEffect(.pulse, options: .repeating, isActive: store.phase == .listening)
                            .accessibilityHidden(true).padding(.top, 36)
                        status
                    }
                    if let error = store.storageError { Text(error).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center) }
                }.frame(maxWidth: 620).padding(24).frame(maxWidth: .infinity)
            }.background(Color.black).navigationTitle("Identify song").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(store.phase == .listening ? "Cancel" : "Done") { store.close() }.accessibilityIdentifier("closeSongIdentification") } }
        }.preferredColorScheme(.dark).interactiveDismissDisabled(store.phase == .listening)
    }
    @ViewBuilder private var status: some View {
        switch store.phase {
        case .listening:
            Text("Listening…").font(.largeTitle.bold()).accessibilityIdentifier("songIdentificationListening")
            Text("Keep your device close to the music.").foregroundStyle(.secondary)
            ProgressView().accessibilityLabel("Identifying song")
            Text("A match is saved automatically. The microphone stops after this attempt.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .pending(let id):
            Text("Saved for later").font(.title.bold()).accessibilityIdentifier("songIdentificationPending")
            Text("We captured a song signature, but couldn’t complete the lookup. Find it in Library → Tagged songs and retry when you’re connected.").multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Retry saved tag", systemImage: "arrow.clockwise") { store.retryPending(id) }.disabled(store.retrying != nil)
            if store.retrying == id { ProgressView("Identifying saved tag…") }
        case .microphoneDenied:
            Text("Microphone access needed").font(.title.bold())
            Text("Allow microphone access in Settings to identify music around you.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let url = URL(string: UIApplication.openSettingsURLString) { Link("Open Settings", destination: url).buttonStyle(.borderedProminent) }
            identifyAgain.buttonStyle(.bordered)
        case .noMatch:
            Text("No song found").font(.title.bold())
            Text("Try again closer to the music. Some recordings may not be in Shazam’s catalog.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            retry
        case .failed:
            Text("Couldn’t identify this song").font(.title.bold())
            Text("Shazam couldn’t complete this attempt. Please try again. No tag was saved.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            retry
        case .timedOut:
            Text("Let’s try again").font(.title.bold())
            Text("The attempt took too long, so we stopped listening.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            retry
        case .idle, .cancelled:
            Text("Ready when you are").font(.title.bold())
            Text("Tap to identify music playing around you.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            retry
        case .match: EmptyView()
        }
    }
    private var retry: some View {
        identifyAgain.buttonStyle(.borderedProminent)
    }
    private var identifyAgain: some View {
        Button("Identify song", systemImage: "shazam.logo") { store.start() }.controlSize(.large)
            .accessibilityIdentifier("retrySongIdentification")
    }
}

struct TaggedSongsView: View {
    let model: AppModel
    private var store: SongIdentificationStore { model.songIdentification }
    @AppStorage("taggedSongsNewestFirst") private var newestFirst = true
    @State private var selectedSong: TaggedSong?
    private var months: [TaggedSongsMonth] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: store.songs) { song in
            calendar.dateInterval(of: .month, for: song.discovered)?.start ?? calendar.startOfDay(for: song.discovered)
        }
        return grouped.keys.sorted { newestFirst ? $0 > $1 : $0 < $1 }.map { date in
            TaggedSongsMonth(date: date, songs: (grouped[date] ?? []).sorted {
                if $0.discovered == $1.discovered { return $0.id < $1.id }
                return newestFirst ? $0.discovered > $1.discovered : $0.discovered < $1.discovered
            })
        }
    }
    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Tagged songs").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button { newestFirst.toggle() } label: {
                        TaggedSongsSortIcon(newestFirst: newestFirst)
                            .font(.title2).frame(minWidth: 44, minHeight: 44)
                            .background(.regularMaterial, in: Circle())
                    }.buttonStyle(.plain).foregroundStyle(.green)
                        .accessibilityLabel("Sort tagged songs")
                        .accessibilityValue(newestFirst ? "Newest first" : "Oldest first")
                        .accessibilityHint(newestFirst ? "Switches to oldest first" : "Switches to newest first")
                        .accessibilityIdentifier("sortTaggedSongs")
                }
                Text(store.songs.count == 1 ? "1 song" : "\(store.songs.count) songs")
                    .font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("taggedSongsCount")
            }.listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
            if let error = store.storageError { Section { Text(error).font(.footnote).foregroundStyle(.orange) } }
            if let error = store.syncError {
                Section {
                    HStack {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Retry") { store.refreshAccount() }.frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
            if !store.pending.isEmpty {
                Section("Waiting to be identified") {
                    ForEach(store.pending) { pending in
                        HStack(spacing: 12) {
                            Image(systemName: "waveform").foregroundStyle(.green).frame(width: 44, height: 44).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(pending.noMatch ? "No match found" : "Saved tag").font(.headline)
                                Text(pending.discovered, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                if store.retrying == pending.id { ProgressView("Identifying…") }
                                else { Text(pending.noMatch ? "Try again or remove this tag." : "Ready to retry when you’re connected.").font(.footnote).foregroundStyle(.secondary) }
                            }
                            Spacer(minLength: 0)
                            Button("Retry", systemImage: "arrow.clockwise") { store.retryPending(pending.id) }
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).disabled(store.retrying != nil)
                                .accessibilityLabel("Retry saved tag from \(pending.discovered.formatted())")
                        }.swipeActions { Button("Remove", role: .destructive) { Task { await store.removePending(pending.id) } } }
                    }
                }
            }
            if store.songs.isEmpty, store.pending.isEmpty {
                ContentUnavailableView("Your discoveries, kept here", systemImage: "shazam.logo", description: Text("Identify a song and it will be saved automatically. Come back when you have time to listen."))
                    .listRowBackground(Color.clear)
            } else if !store.songs.isEmpty {
                ForEach(months) { month in
                    Text(month.date, format: .dateTime.month(.wide).year())
                        .font(.title3.bold()).foregroundStyle(Color.primary)
                        .accessibilityAddTraits(.isHeader)
                        .listRowInsets(EdgeInsets(top: 24, leading: 20, bottom: 8, trailing: 20))
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    ForEach(month.songs) { song in
                        TaggedSongCard(model: model, song: song) { selectedSong = song }
                            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                            .listRowSeparator(.hidden).listRowBackground(Color.clear)
                            .swipeActions { Button("Remove", role: .destructive) { Task { await store.removeSong(song.id) } } }
                    }
                }
            }
        }.listStyle(.plain).navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden).background(Color.black)
            .accessibilityIdentifier("taggedSongsLibrary")
            .navigationDestination(isPresented: Binding(get: { selectedSong != nil }, set: { if !$0 { selectedSong = nil } })) {
                if let song = selectedSong { TaggedSongDetailView(model: model, song: song) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    IdentifySongIcon(model: model, inToolbar: true)
                }
            }
            .refreshable { await store.syncNow() }
            .task {
                store.retryPending()
                repeat {
                    await store.syncNow()
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                } while !Task.isCancelled
            }
    }
}

private struct TaggedSongsMonth: Identifiable {
    let date: Date
    let songs: [TaggedSong]
    var id: Date { date }
}

private struct TaggedSongsSortIcon: View {
    let newestFirst: Bool
    var body: some View {
        // Retain the paired SF Symbol's geometry while tinting only its
        // active half: up on the left, down on the right.
        Image(systemName: "arrow.up.arrow.down").symbolRenderingMode(.monochrome)
            .foregroundStyle(Color.secondary)
            .overlay {
                Image(systemName: "arrow.up.arrow.down").symbolRenderingMode(.monochrome)
                    .foregroundStyle(.green)
                    .mask {
                        HStack(spacing: 0) {
                            Color.white.opacity(newestFirst ? 0 : 1)
                            Color.white.opacity(newestFirst ? 1 : 0)
                        }
                    }
            }.accessibilityHidden(true)
    }
}

private struct TaggedSongCard: View {
    let model: AppModel
    let song: TaggedSong
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var menuIconSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var minimumTextWidth: CGFloat = 120
    var body: some View {
        ViewThatFits(in: .horizontal) {
            // Large text can still use the horizontal card on a wide window.
            // Keep both actions beside the metadata, without a badge-only row.
            HStack(alignment: .center, spacing: 12) {
                artworkButton
                metadata.frame(minWidth: minimumTextWidth, idealWidth: minimumTextWidth, maxWidth: .infinity)
                VStack(alignment: .trailing, spacing: 0) {
                    more
                    if song.appleMusicURL != nil {
                        Spacer(minLength: 0)
                        musicLink
                    }
                }.frame(maxHeight: .infinity)
            }.fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    artworkButton
                    Spacer(minLength: 0)
                    musicLink
                    more
                }
                metadata
            }
        }.padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
    }
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            titleButton
            date.lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
        }
    }
    @ViewBuilder private var musicLink: some View {
        if let url = song.appleMusicURL {
            AppleMusicSongLink(url: url, compact: true)
                .accessibilityIdentifier("tagAppleMusicLink-" + song.id)
        }
    }
    private var artworkButton: some View {
        Button(action: open) {
            TaggedSongArtwork(song: song).frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityHidden(true)
    }
    private var titleButton: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(.headline).foregroundStyle(.primary).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                Text(song.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("taggedSong-" + song.id)
            .accessibilityLabel("\(song.title) by \(song.artist)")
    }
    private var date: some View {
        Text(song.discovered, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("taggedSongDate-" + song.id)
    }
    private var more: some View {
        Menu {
            if let url = song.appleMusicURL { Link("Listen on Apple Music", destination: url) }
            if let url = song.shazamURL ?? song.appleMusicURL { ShareLink(item: url) }
            Button("Remove tag", role: .destructive) { Task { await model.songIdentification.removeSong(song.id) } }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: menuIconSize))
                .padding(8).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.foregroundStyle(.secondary).accessibilityLabel("More options for \(song.title)")
    }
}

private struct TaggedSongDetailView: View {
    let model: AppModel
    let song: TaggedSong
    var body: some View {
        ScrollView { TaggedSongDetailContent(model: model, song: song).frame(maxWidth: 620).padding(24).frame(maxWidth: .infinity) }
            .background(Color.black).navigationTitle("Tagged song").navigationBarTitleDisplayMode(.inline)
    }
}

private struct TaggedSongDetailContent: View {
    let model: AppModel
    let song: TaggedSong
    var saved = true
    @State private var tracks: [Track] = []
    @State private var loading = false
    @State private var lookupError = false
    @State private var lookupAttempt = 0
    var body: some View {
        VStack(spacing: 20) {
            TaggedSongArtwork(song: song).frame(maxWidth: 280).aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 20))
            VStack(spacing: 8) {
                Text(song.title).font(.title.bold()).multilineTextAlignment(.center).accessibilityIdentifier("identifiedSongTitle")
                Text(song.artist).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Label(saved ? "Saved to Tagged songs" : "Identified · Not saved", systemImage: saved ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.subheadline).foregroundStyle(saved ? Color.green : .orange)
                    .accessibilityIdentifier("identifiedSongSaveStatus")
                Text(song.discovered, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                if !saved { Button("Try saving again") { Task { await model.songIdentification.saveMatchAgain(song) } } }
            }
            if let url = song.appleMusicURL { AppleMusicSongLink(url: url) }
            VStack(alignment: .leading, spacing: 12) {
                Text("In your Arrify library").font(.headline)
                if loading { ProgressView("Looking for this song…") }
                else if !tracks.isEmpty {
                    ForEach(tracks) { track in
                        IdentifiedLibrarySongCard(track: track, model: model) {
                            Task { await model.playback.play(track, in: tracks) }
                        }
                    }
                } else if lookupError {
                    Text(saved ? "Your library is unavailable. Your tag is saved for later." : "Your library is unavailable. Try the lookup again later.").font(.subheadline).foregroundStyle(.secondary)
                    Button("Retry library lookup") { lookupAttempt += 1 }
                } else {
                    Text("No exact match found. You can search your library for other versions.").font(.subheadline).foregroundStyle(.secondary)
                }
                NavigationLink {
                    BrowserScreen(model: model, title: "Songs", kind: "tracks", externalQuery: song.title)
                } label: {
                    Label("Search your library", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 12) {
                if model.songIdentification.shazamSaved.contains(song.id) {
                    Label("Added to Shazam library", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Add to Shazam library", systemImage: "shazam.logo") { Task { await model.songIdentification.addToShazam(song) } }
                        .disabled(model.songIdentification.shazamSaving.contains(song.id)).buttonStyle(.bordered)
                        .accessibilityIdentifier("addTagToShazamLibrary")
                    if model.songIdentification.shazamSaving.contains(song.id) { ProgressView("Adding…") }
                }
                Text("Optional: also save this song to your Shazam/iCloud library. Arrify saves tags here without this step.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let error = model.songIdentification.shazamError { Text(error).font(.footnote).foregroundStyle(.orange) }
                if let url = song.shazamURL { Link("View on Shazam", destination: url).font(.footnote) }
            }
        }.task(id: "\(song.id)-\(lookupAttempt)") {
            loading = true; lookupError = false; tracks = []
            defer { if !Task.isCancelled { loading = false } }
            do {
                var offset = 0, revision: String?
                for _ in 0..<10 {
                    let page = try await model.api.catalog(query: song.title, offset: offset, revision: revision)
                    guard !Task.isCancelled else { return }
                    tracks.append(contentsOf: TaggedSongCatalog.candidates(for: song, in: page.items).filter { candidate in !tracks.contains { $0.id == candidate.id } })
                    guard let next = page.nextOffset, next > offset else { break }
                    revision = page.revision; offset = next
                }
            } catch { if !Task.isCancelled { lookupError = true } }
        }
    }
}

private struct IdentifiedLibrarySongCard: View {
    let track: Track
    let model: AppModel
    let play: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var minimumTextWidth: CGFloat = 120
    @ScaledMetric(relativeTo: .title3) private var menuIconSize: CGFloat = 20
    private var playbackStatus: TrackPlaybackStatus? { model.playback.rowStatus(for: track.id) }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                playButton {
                    HStack(spacing: 12) {
                        artwork
                        metadata.frame(minWidth: minimumTextWidth, maxWidth: .infinity, alignment: .leading)
                    }
                }
                actions
            }.fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    Button(action: play) { artwork }.buttonStyle(.plain).accessibilityHidden(true)
                    Spacer(minLength: 8)
                    actions
                }
                playButton { metadata }
            }
        }.padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("identifiedLibrarySong-\(track.id)")
    }
    private func playButton<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button(action: play) {
            content().frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("songRow-\(track.id)")
            .accessibilityLabel("Play \(track.title) by \(track.artist)")
            .accessibilityValue([playbackStatus?.rawValue,
                                 model.favorites.ids.contains(track.id) ? "Liked" : nil,
                                 model.musicDownloads.isDownloaded(track.id) ? "Downloaded" : nil].compactMap { $0 }.joined(separator: ", "))
    }
    private var artwork: some View {
        RemoteCover(path: track.artwork ?? "/api/v1/artwork/\(track.id)", title: "", artwork: model.artwork)
            .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(track.title).font(.headline).foregroundStyle(playbackStatus == nil ? Color.primary : .green)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            Text(track.artist).font(.subheadline).foregroundStyle(.secondary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            if let playbackStatus { TrackPlaybackLabel(status: playbackStatus) }
            else if !track.album.isEmpty {
                Text(track.album).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
    private var actions: some View {
        SongActionsMenu(track: track, model: model, controlIconSize: min(menuIconSize, 24)).equatable()
    }
}

private struct TaggedSongArtwork: View {
    let song: TaggedSong
    var body: some View {
        ZStack {
            Color.white.opacity(0.05)
            AsyncImage(url: song.artworkURL) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Image(systemName: "music.note").font(.system(size: 28)).foregroundStyle(.secondary) }
            }
        }.aspectRatio(1, contentMode: .fit).accessibilityHidden(true)
    }
}

private struct AppleMusicSongLink: View {
    let url: URL
    var compact = false
    var body: some View {
        Link(destination: url) {
            Image("ListenOnAppleMusic").resizable().scaledToFit().frame(width: compact ? 88 : 156)
                .padding(compact ? 2 : 5).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Listen on Apple Music").accessibilityIdentifier("tagAppleMusicLink")
    }
}
