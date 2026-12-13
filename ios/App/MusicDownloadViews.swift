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
                            }.buttonStyle(.plain).accessibilityLabel("Play queued \(song.track.title)")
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
            Text(song.track.title).lineLimit(2)
            Text(song.track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }.accessibilityElement(children: .combine)
    }
}

struct MusicDownloadsView: View {
    let model: AppModel
    var body: some View {
        List {
            Section {
                LabeledContent("Downloaded music", value: ByteCountFormatter.string(fromByteCount: model.musicDownloads.storedBytes, countStyle: .file))
                Toggle("Download over cellular", isOn: Binding(get: { model.musicDownloads.allowCellular }, set: { model.musicDownloads.allowCellular = $0 }))
                    .accessibilityIdentifier("musicDownloadsCellular")
            } footer: { Text("Downloads stay on this device until you remove them. Cellular downloads use your mobile data allowance.") }
            if model.musicDownloads.loading { ProgressView("Loading downloads…") }
            if model.musicDownloads.sortedCollections.isEmpty && !model.musicDownloads.loading {
                ContentUnavailableView("No downloaded music", systemImage: "arrow.down.circle",
                    description: Text("Open an album or playlist and tap Download."))
            }
            Section {
                ForEach(model.musicDownloads.sortedCollections) { collection in
                    NavigationLink {
                        MusicDownloadDetail(model: model, id: collection.id, placeholder: collection.item)
                    } label: {
                        HStack(spacing: 12) {
                            RemoteCover(path: collection.item.artwork, title: collection.item.name, artwork: model.artwork)
                                .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(collection.item.name).font(.headline).lineLimit(2)
                                Text("\(model.musicDownloads.readyCount(collection)) of \(collection.songs.count) songs downloaded")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            if model.musicDownloads.complete(collection) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                    }
                }
            }
            if let error = model.musicDownloads.errors["storage"] { Text(error).foregroundStyle(.orange) }
        }.navigationTitle("Downloads").scrollContentBackground(.hidden).background(Color.black)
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
                Section {
                    VStack(spacing: 14) {
                        RemoteCover(path: collection.item.artwork, title: collection.item.name, artwork: model.artwork)
                            .frame(maxWidth: 240).clipShape(RoundedRectangle(cornerRadius: 16))
                        Text(collection.item.name).font(.title2.bold()).multilineTextAlignment(.center)
                        Text("\(model.musicDownloads.readyCount(collection)) of \(collection.songs.count) songs downloaded")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button {
                            Task { await model.playback.playDownloaded(collection) }
                        } label: {
                            Label(model.musicDownloads.savedPlayback?.queue.collectionId == collection.id ? "Resume" : model.musicDownloads.complete(collection) ? "Play" : "Play downloaded songs", systemImage: "play.fill")
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }.buttonStyle(.borderedProminent).tint(.green).foregroundStyle(.black)
                            .disabled(model.musicDownloads.readyCount(collection) == 0)
                            .accessibilityIdentifier("playDownloadedMusic")
                    }.frame(maxWidth: .infinity).padding(.vertical)
                }.listRowBackground(Color.clear)
                if !model.musicDownloads.complete(collection) {
                    let failed = collection.songs.contains { model.musicDownloads.errors[$0.key] != nil }
                    let paused = collection.userPaused == true || failed
                    Section {
                        Button(paused ? "Resume download" : "Pause download", systemImage: paused ? "arrow.down.circle" : "pause.circle") {
                            Task { await model.musicDownloads.pause(id, paused: !paused) }
                        }.accessibilityIdentifier("pauseResumeMusicDownload")
                        if let error = collection.songs.compactMap({ model.musicDownloads.errors[$0.key] }).first { Text(error).font(.footnote).foregroundStyle(.orange) }
                    }
                }
                Section("Songs") {
                    ForEach(collection.songs) { song in
                        let ready = model.musicDownloads.isReady(song)
                        Button {
                            Task { await model.playback.playDownloaded(collection, startingKey: song.key) }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(song.track.title).foregroundStyle(.primary).lineLimit(1)
                                    Text(song.track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if ready { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                                else if let progress = model.musicDownloads.progress[song.key], progress.1 > 0 {
                                    ProgressView(value: Double(progress.0), total: Double(progress.1)).frame(width: 48)
                                } else { Image(systemName: "arrow.down.circle").foregroundStyle(.secondary) }
                            }
                        }.disabled(!ready)
                    }
                }
                Section { Button("Remove download", role: .destructive) { confirmingRemoval = true }.accessibilityIdentifier("removeMusicDownload") }
            } else {
                Section {
                    if model.musicDownloads.preparing.contains(id) { ProgressView("Preparing download…") }
                    else {
                        Text(model.musicDownloads.errors[id] ?? "This music is not downloaded.").foregroundStyle(.secondary)
                        Button("Download", systemImage: "arrow.down.circle") { Task { await model.musicDownloads.download(placeholder.source) } }
                    }
                }
            }
        }.navigationTitle(placeholder.name).navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden).background(Color.black)
            .confirmationDialog("Remove this download?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("Remove download", role: .destructive) {
                    Task {
                        await model.musicDownloads.remove(id)
                        if model.musicDownloads.collections[id] == nil { dismiss() }
                    }
                }
            } message: { Text("Music already in your current downloaded queue stays available until you finish listening.") }
    }
}
