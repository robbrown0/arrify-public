import SwiftUI
import ArrifyCore

struct EditPlaylistView: View {
    let model: AppModel
    let entry: LibraryEntry
    var onDeleted: () -> Void
    var onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var item: LibraryEntry?
    @State private var name = ""
    @State private var shared = false
    @State private var tracks: [Track] = []
    @State private var nextOffset: Int?
    @State private var pageRevision: String?
    @State private var session: String?
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var confirmingDelete = false
    var body: some View {
        NavigationStack {
            List {
                Section("Playlist") {
                    TextField("Playlist name", text: $name).accessibilityIdentifier("editPlaylistName")
                    Toggle("Share with other users", isOn: $shared)
                    Button("Save changes") { mutate(.details(name: name.trimmingCharacters(in: .whitespacesAndNewlines), shared: shared)) }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 120)
                        .accessibilityIdentifier("savePlaylistChanges")
                }
                Section {
                    ForEach(tracks) { track in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title).lineLimit(1)
                            Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }.contextMenu {
                            Button("Move to end", systemImage: "arrow.down.to.line") { mutate(.moveToEnd(track.id)) }
                            Button("Remove song", systemImage: "minus.circle", role: .destructive) { mutate(.remove(track.id)) }
                        }
                    }.onDelete { offsets in
                        guard offsets.count == 1, let index = offsets.first, tracks.indices.contains(index) else { return }
                        mutate(.remove(tracks[index].id))
                    }.onMove { offsets, destination in move(offsets, destination: destination) }
                    if nextOffset != nil { Button("Load more songs") { Task { await loadMore() } } }
                    if loading { ProgressView("Loading songs…") }
                    if !loading && tracks.isEmpty { Text("No songs in this playlist.").foregroundStyle(.secondary) }
                } header: { Text("Songs") } footer: { Text("Drag to reorder. Swipe left to remove a song from this playlist.") }
                if let error { Section { Text(error).foregroundStyle(.orange).accessibilityIdentifier("playlistEditError") } }
                Section { Button("Delete playlist", role: .destructive) { confirmingDelete = true }.accessibilityIdentifier("deletePlaylist") }
            }.disabled(loading || saving || item?.editable != true)
                .navigationTitle("Edit playlist").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(saving) }
                    ToolbarItem(placement: .primaryAction) { EditButton().disabled(loading || saving) }
                }
                .confirmationDialog("Delete this playlist?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete playlist", role: .destructive) { mutate(.delete) }
                } message: { Text("The songs in your library and current playback will stay available.") }
                .task { await reload() }
                .refreshable { await reload() }
        }.interactiveDismissDisabled(saving)
    }
    private func reload() async {
        guard !loading, !saving else { return }
        loading = true
        defer { loading = false }
        do {
            let scope = try await model.api.sessionScope()
            let page = try await model.api.detail(entry.source)
            guard scope == (try? await model.api.sessionScope()), !Task.isCancelled else { return }
            session = scope; item = page.item; name = page.item.name; shared = page.item.visibility == "shared"
            tracks = page.items; nextOffset = page.nextOffset; pageRevision = page.revision
            if page.item.editable != true { error = "Only the playlist owner can edit it." }
        } catch { self.error = "Couldn’t load this playlist. Pull down to retry." }
    }
    private func loadMore() async {
        guard !loading, !saving, let nextOffset, let session else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await model.api.detail(entry.source, offset: nextOffset, revision: pageRevision)
            guard session == (try? await model.api.sessionScope()), !Task.isCancelled else { return }
            // A rename can change edit authority without changing page order.
            guard page.item.editRevision == item?.editRevision else {
                self.error = "This playlist changed. Pull down to refresh before editing."; return
            }
            tracks += page.items; self.nextOffset = page.nextOffset
        } catch { self.error = "Couldn’t load more songs. Pull down to refresh this playlist." }
    }
    private func mutate(_ edit: PlaylistEdit) {
        guard !saving, !loading, item?.editable == true, let revision = item?.editRevision,
              let id = Int(entry.id), let session else { return }
        saving = true; error = nil
        Task {
            do {
                guard session == (try? await model.api.sessionScope()) else { saving = false; return }
                let changed = try await model.api.editPlaylist(id: id, revision: revision, edit: edit)
                guard session == (try? await model.api.sessionScope()), !Task.isCancelled else { saving = false; return }
                await model.library.refresh()
                guard session == (try? await model.api.sessionScope()), !Task.isCancelled else { saving = false; return }
                saving = false
                if changed == nil { onDeleted(); dismiss(); return }
                onChanged(); await reload()
            } catch {
                saving = false
                // Never replay a write with an ambiguous network outcome.
                await reload()
                self.error = "Couldn’t confirm the edit. The playlist was refreshed; check it before trying again."
            }
        }
    }
    private func move(_ offsets: IndexSet, destination: Int) {
        guard offsets.count == 1, let from = offsets.first, tracks.indices.contains(from) else { return }
        var reordered = tracks; let moved = reordered.remove(at: from)
        let target = max(0, min(reordered.count, destination > from ? destination - 1 : destination))
        reordered.insert(moved, at: target)
        guard reordered.map(\.id) != tracks.map(\.id) else { return }
        if target + 1 < reordered.count { mutate(.moveBefore(track: moved.id, anchor: reordered[target + 1].id)) }
        else if target > 0 { mutate(.moveAfter(track: moved.id, anchor: reordered[target - 1].id)) }
    }
}

struct CreatePlaylistView: View {
    let model: AppModel
    var track: Track? = nil
    var onCreated: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var shared = false
    @State private var saving = false
    @State private var error: String?
    @State private var created: LibraryEntry?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Playlist name", text: $name).accessibilityIdentifier("playlistName")
                    Toggle("Share with other users", isOn: $shared)
                    Text(shared ? "Other signed-in users on this server can listen. Only you can edit." : "Only you can see this playlist.").font(.footnote).foregroundStyle(.secondary)
                }
                if let track { Section("First song") { Text(track.title); Text(track.artist).foregroundStyle(.secondary) } }
                if let error { Section { Text(error).foregroundStyle(.orange) } }
            }.navigationTitle("Create playlist")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(saving ? "Creating…" : "Create") {
                            saving = true; error = nil
                            Task {
                                do {
                                    created = try await model.api.createPlaylist(name: name.trimmingCharacters(in: .whitespacesAndNewlines), shared: shared, trackId: track?.id)
                                    await model.library.refresh()
                                    onCreated?()
                                } catch {
                                    self.error = "Couldn’t confirm the save. Check your playlists before trying again; it may already have been created."
                                }
                                saving = false
                            }
                        }.disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 120)
                            .accessibilityIdentifier("savePlaylist")
                    }
                }
                .navigationDestination(item: $created) { item in
                    DetailScreen(model: model, entry: item)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                }
        }.interactiveDismissDisabled(saving)
    }
}

struct PlaylistLibraryView: View {
    let model: AppModel
    @State private var creating = false
    var body: some View {
        List {
            Section("Your playlists") {
                Button("Create playlist", systemImage: "plus") { creating = true }
                ForEach(model.library.overview?.items.filter { $0.section == "personal" } ?? [], id: \.identity) { item in
                    NavigationLink { DetailScreen(model: model, entry: item) } label: { EntryRow(item: item, artwork: model.artwork) }
                }
            }
            Section("Made for listening") {
                ForEach(model.library.overview?.items.filter { $0.section == "playlists" } ?? [], id: \.identity) { item in
                    NavigationLink { DetailScreen(model: model, entry: item) } label: { EntryRow(item: item, artwork: model.artwork) }
                }
            }
            RefreshStatus(loading: model.library.loading, updated: model.library.updated, error: model.library.error)
        }.navigationTitle("Playlists").scrollContentBackground(.hidden).background(Color.black)
            .task { await model.library.refresh() }.refreshable { await model.library.refresh() }
            .sheet(isPresented: $creating) { CreatePlaylistView(model: model) }
    }
}

struct AddToPlaylistView: View {
    let model: AppModel
    let track: Track
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var createdNewPlaylist = false
    @State private var saving = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            List {
                Button("Create playlist", systemImage: "plus") { creating = true }
                ForEach(model.library.overview?.items.filter { $0.section == "personal" } ?? [], id: \.identity) { item in
                    Button {
                        guard let id = Int(item.id) else { return }
                        saving = true
                        Task {
                            do { _ = try await model.api.addToPlaylist(id: id, trackId: track.id); await model.library.refresh(); dismiss() }
                            catch { self.error = "Couldn’t add this song. Please try again." }
                            saving = false
                        }
                    } label: { EntryRow(item: item, artwork: model.artwork) }
                }
                if let error { Text(error).foregroundStyle(.orange) }
            }.disabled(saving).navigationTitle("Add to playlist")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(saving) } }
                .task { await model.library.refresh() }
                .sheet(isPresented: $creating, onDismiss: { if createdNewPlaylist { dismiss() } }) { CreatePlaylistView(model: model, track: track, onCreated: { createdNewPlaylist = true }) }
        }.interactiveDismissDisabled(saving)
    }
}
