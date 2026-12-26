import SwiftUI
import ArrifyCore

struct DownloadedUpNextView: View {
    @Bindable var playback: PlaybackCoordinator
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if let queue = playback.downloadedQueue {
                    if let song = queue.current {
                        Section {
                            songRow(song).foregroundStyle(.green)
                        } header: { Text("Current track") } footer: { Text(queue.item.name) }
                    }
                    Section("Up Next · \(queue.upcoming.count)") {
                        ForEach(Array(queue.upcoming.enumerated()), id: \.element.key) { offset, song in
                            Button { Task { await playback.send("queue_jump", index: queue.index + 1 + offset) } } label: {
                                HStack { songRow(song); Spacer(); Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                            }.buttonStyle(.plain).accessibilityLabel("Play queued \(song.track.playbackTitle)")
                                .contextMenu {
                                    Button("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                        Task { await playback.send("reorder", from: offset, to: 0) }
                                    }
                                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                        Task { await playback.send("remove", index: offset) }
                                    }
                                }
                        }.onDelete { offsets in
                            if let first = offsets.first { Task { await playback.send("remove", index: first) } }
                        }.onMove { offsets, destination in
                            guard let first = offsets.first else { return }
                            Task { await playback.send("reorder", from: first, to: destination > first ? destination - 1 : destination) }
                        }
                        if queue.upcoming.isEmpty { Text("Nothing queued.").foregroundStyle(.secondary) }
                    }
                }
            }.navigationTitle("Queue").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { EditButton() }
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                }
        }.presentationDetents([.large])
    }
    private func songRow(_ song: DownloadedSong) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(song.track.playbackTitle).lineLimit(2)
                .truncationMode(song.track.releaseYear == nil ? .tail : .middle)
            Text(song.track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }.accessibilityElement(children: .combine)
    }
}

struct MusicDownloadsView: View {
    let model: AppModel
    var body: some View {
        List {
            if model.musicDownloads.loading { ProgressView().frame(maxWidth: .infinity) }
            if model.musicDownloads.sortedCollections.isEmpty && !model.musicDownloads.loading {
                ContentUnavailableView("No downloaded music", systemImage: "arrow.down.circle",
                    description: Text("Choose Download from a song’s More menu, or download an album or playlist."))
                    .listRowSeparator(.hidden)
            }
            Section {
                ForEach(model.musicDownloads.sortedCollections) { collection in
                    let status = model.musicDownloads.status(collection)
                    NavigationLink {
                        MusicDownloadDetail(model: model, id: collection.id, placeholder: collection.item)
                    } label: {
                        HStack(spacing: 12) {
                            MusicDownloadArtwork(item: collection.item, artwork: model.artwork)
                                .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(collection.item.name).font(.headline).lineLimit(2)
                                Text(status.finished ? "\(status.total) \(status.total == 1 ? "song" : "songs") · \(status.sizeLabel)" : "\(status.title) · \(status.countLabel)")
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 8)
                            MusicDownloadIndicator(status: status)
                        }
                        .padding(.vertical, 6)
                    }.accessibilityIdentifier("musicDownloadCollection-\(collection.id)")
                }
            } footer: {
                if !model.musicDownloads.sortedCollections.isEmpty {
                    Text("\(ByteCountFormatter.string(fromByteCount: model.musicDownloads.storedBytes, countStyle: .file)) on this device. Downloads stay until you remove them.")
                }
            }
            if let error = model.musicDownloads.errors["storage"] { Text(error).foregroundStyle(.orange) }
        }.listStyle(.plain).navigationTitle("Downloads").scrollContentBackground(.hidden).background(Color.black)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Toggle("Use Cellular Data", isOn: Binding(get: { model.musicDownloads.allowCellular }, set: { model.musicDownloads.allowCellular = $0 }))
                            .accessibilityIdentifier("musicDownloadsCellular")
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Download settings")
                }
            }
            .task { await model.musicDownloads.configure() }
    }
}

struct MusicDownloadDetail: View {
    let model: AppModel
    let id: String
    let placeholder: LibraryEntry
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false
    var body: some View {
        List {
            if let collection = model.musicDownloads.collections[id] {
                let status = model.musicDownloads.status(collection)
                Section {
                    HStack(alignment: .center, spacing: 16) {
                        MusicDownloadArtwork(item: collection.item, artwork: model.artwork)
                            .frame(width: 80, height: 80).clipShape(RoundedRectangle(cornerRadius: 10))
                            .accessibilityIdentifier("musicDownloadArtwork")
                        VStack(alignment: .leading, spacing: 6) {
                            Text(collection.item.name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                            if !collection.item.subtitle.isEmpty {
                                Text(collection.item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Text("\(status.total) \(status.total == 1 ? "song" : "songs") · \(ByteCountFormatter.string(fromByteCount: status.totalBytes, countStyle: .file))")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }.padding(.vertical, 12)
                    if status.ready > 0 {
                        Button {
                            Task { await model.playback.playDownloaded(collection) }
                        } label: {
                            Label(model.musicDownloads.savedPlayback?.queue.collectionId == collection.id ? "Resume" : "Play", systemImage: "play.fill")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                        }.buttonStyle(.borderedProminent).tint(.green).foregroundStyle(.black)
                            .accessibilityIdentifier("playDownloadedMusic")
                            .accessibilityHint(status.finished ? "Play offline" : "Play the \(status.ready) downloaded \(status.ready == 1 ? "song" : "songs")")
                    }
                }.listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(status.title, systemImage: status.finished ? "checkmark.circle.fill" : "arrow.down.circle")
                                    .font(.headline).foregroundStyle(status.finished ? Color.green : Color.primary)
                                    .accessibilityElement(children: .combine).accessibilityIdentifier("musicDownloadStatus")
                                Text(status.finished ? "Available offline" : status.countLabel)
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            if status.canPause {
                                Button {
                                    Task { await model.musicDownloads.pause(id, paused: !status.needsResume) }
                                } label: {
                                    Image(systemName: status.needsResume ? "arrow.down" : "pause.fill")
                                        .font(.headline).frame(width: 44, height: 44)
                                        .background(.quaternary, in: Circle())
                                }.buttonStyle(.plain).foregroundStyle(.green)
                                    .accessibilityLabel(status.actionTitle)
                                    .accessibilityIdentifier("pauseResumeMusicDownload")
                            }
                        }
                        if !status.finished {
                            ProgressView(value: status.fraction).tint(.green)
                                .accessibilityLabel("Download progress")
                                .accessibilityValue(status.fraction.formatted(.percent.precision(.fractionLength(0))))
                            Text(status.sizeLabel).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            if let message = status.message {
                                Text(message).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.padding(16).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
                        .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
                        .listRowSeparator(.hidden)
                }
                if let error = model.musicDownloads.errors[id] {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
                if let error = model.favorites.error, error != FavoritesStore.refreshError {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
                Section("Songs") {
                    ForEach(Array(collection.songs.enumerated()), id: \.element.key) { index, song in
                        songRow(song, number: index + 1, status: status, collection: collection)
                    }
                }
            } else {
                Section {
                    if model.musicDownloads.preparing.contains(id) {
                        HStack(spacing: 12) { ProgressView(); Text("Preparing download").foregroundStyle(.secondary) }
                            .padding(.vertical, 16)
                    }
                    else {
                        Text(model.musicDownloads.errors[id] ?? "This music is not downloaded.").foregroundStyle(.secondary)
                        Button("Download", systemImage: "arrow.down.circle") { Task { await model.musicDownloads.download(placeholder.source) } }
                    }
                }
            }
        }.listStyle(.plain).navigationTitle("Downloads").navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden).background(Color.black)
            .toolbar {
                if model.musicDownloads.collections[id] != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("Remove Download…", systemImage: "trash", role: .destructive) { confirmingRemoval = true }
                                .accessibilityIdentifier("removeMusicDownload")
                        } label: { Image(systemName: "ellipsis.circle") }
                            .accessibilityLabel("More download options")
                    }
                }
            }
            .confirmationDialog("Remove this download?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("Remove download", role: .destructive) {
                    Task {
                        await model.musicDownloads.remove(id)
                        if model.musicDownloads.collections[id] == nil { dismiss() }
                    }
                }
            } message: { Text("Music already in your current downloaded queue stays available until you finish listening.") }
    }
    private func songRow(_ song: DownloadedSong, number: Int, status: MusicDownloadStatus, collection: MusicDownloadCollection) -> some View {
        HStack(spacing: 0) {
            if model.musicDownloads.isReady(song) {
                Button { Task { await model.playback.playDownloaded(collection, startingKey: song.key) } } label: {
                    songMetadata(song, number: number)
                }.buttonStyle(.plain).accessibilityLabel("Play \(song.track.playbackTitle), \(song.track.artist)")
                    .accessibilityValue("Downloaded")
            } else { songMetadata(song, number: number) }
            Group {
                if model.musicDownloads.isReady(song) { MusicDownloadedBadge(ready: true) }
                else if let progress = model.musicDownloads.progress[song.key] {
                    DownloadProgressRing(fraction: min(1, max(0, Double(progress.0) / Double(song.sizeBytes))), symbol: status.phase == .paused ? "pause.fill" : "arrow.down")
                        .modifier(MusicSongStatusColumn())
                } else {
                    Image(systemName: status.phase == .paused ? "pause.circle" : model.musicDownloads.errors[song.key] != nil ? "exclamationmark.circle" : "arrow.down.circle")
                        .font(.title3).foregroundStyle(.secondary).modifier(MusicSongStatusColumn())
                        .accessibilityLabel(status.phase == .paused ? "Paused" : model.musicDownloads.errors[song.key] != nil ? "Waiting to retry" : "Queued")
                }
            }.accessibilityIdentifier("downloadSongStatus-\(song.id)")
            FavoriteButton(favorites: model.favorites, track: song.track)
        }.padding(.vertical, 8).accessibilityElement(children: .contain)
            .accessibilityIdentifier("musicDownloadSong-\(song.id)")
    }
    private func songMetadata(_ song: DownloadedSong, number: Int) -> some View {
        HStack(spacing: 12) {
            Text(number, format: .number).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                .frame(minWidth: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(song.track.playbackTitle).foregroundStyle(.primary).lineLimit(2)
                    .truncationMode(song.track.releaseYear == nil ? .tail : .middle)
                if !song.track.artist.isEmpty { Text(song.track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

/// A stable status column beside Like; its symbol matches Like's title3 size.
struct MusicDownloadedBadge: View {
    let ready: Bool
    var body: some View {
        Image(systemName: "arrow.down.circle.fill").font(.title3).foregroundStyle(.green)
            .modifier(MusicSongStatusColumn()).opacity(ready ? 1 : 0)
            .accessibilityLabel("Downloaded").accessibilityHidden(!ready)
    }
}

private struct MusicSongStatusColumn: ViewModifier {
    @ScaledMetric(relativeTo: .title3) private var iconSize: CGFloat = 20
    func body(content: Content) -> some View {
        content.frame(width: max(28, iconSize + 8), height: max(44, iconSize + 16))
    }
}

private struct MusicDownloadArtwork: View {
    let item: LibraryEntry
    let artwork: ArtworkStore
    var body: some View {
        Group {
            if let path = item.artwork, !path.isEmpty {
                RemoteCover(path: path, title: "", artwork: artwork)
            } else {
                Rectangle().fill(.white.opacity(0.08))
                    .overlay { Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary) }
            }
        }.aspectRatio(1, contentMode: .fit).accessibilityHidden(true)
    }
}

struct MusicDownloadIndicator: View {
    let status: MusicDownloadStatus
    var body: some View {
        Group {
            if status.finished { Image(systemName: "arrow.down.circle.fill").font(.title3).foregroundStyle(.green) }
            else {
                DownloadProgressRing(fraction: status.fraction,
                    symbol: status.phase == .paused ? "pause.fill" : status.phase == .interrupted ? "exclamationmark" : "arrow.down")
            }
        }.frame(width: 26, height: 26)
            .accessibilityElement(children: .ignore).accessibilityLabel(status.title)
            .accessibilityValue(status.finished ? "Available offline" : status.fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

private struct DownloadProgressRing: View {
    let fraction: Double
    let symbol: String
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 2)
            Circle().trim(from: 0, to: fraction).stroke(.green, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.green)
        }.frame(width: 24, height: 24).accessibilityElement(children: .ignore)
            .accessibilityLabel("Download progress").accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}
