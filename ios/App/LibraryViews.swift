import SwiftUI
import UIKit
import ArrifyCore

private struct RemoteCoverRequest: Equatable {
    let path: String?
    let active: Bool
    let refresh: UUID?
}

struct RemoteCover: View {
    let path: String?
    let title: String
    @ObservedObject var artwork: ArtworkStore
    var channel = false
    var placeholderSymbol = "music.note"
    var active = true
    var refresh: UUID?
    @State private var image: UIImage?
    @State private var loadedPath: String?
    var body: some View {
        ZStack {
            Color.black
            if let image = path.flatMap({ artwork.cachedImage($0) }) ?? (loadedPath == path ? image : nil) {
                if channel {
                    GeometryReader { geometry in
                        Image(uiImage: image).resizable().scaledToFit()
                            .grayscale(1).colorInvert().contrast(1.5)
                            .padding(geometry.size.width * 0.14)
                    }
                } else { Image(uiImage: image).resizable().scaledToFit() }
            }
            else if let logo = artwork.placeholderImage {
                Image(uiImage: logo).resizable().scaledToFit()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: placeholderSymbol).font(.title).foregroundStyle(.green)
                    Text(title).font(.headline).multilineTextAlignment(.center).lineLimit(3).padding(.horizontal, 12)
                }
            }
        }.aspectRatio(1, contentMode: .fit)
        .task(id: RemoteCoverRequest(path:path, active:active, refresh:refresh)) {
            guard let path else { image = nil; loadedPath = nil; return }
            guard active else { return }
            if let cached = artwork.cachedImage(path) { image = cached; loadedPath = path; return }
            var retry = 0
            repeat {
                let result = await artwork.image(path)
                guard !Task.isCancelled else { return }
                image = result; loadedPath = path
                guard result == nil, artwork.shouldRetry(path) else { return }
                // Keep a visible cover recoverable after a longer outage. The
                // view task stops waiting as soon as this cell leaves the list.
                retry += 1
                do { try await Task.sleep(for: .seconds(artwork.retryDelay(path, attempt: retry))) }
                catch { return }
            } while !Task.isCancelled
        }.accessibilityHidden(true)
    }
}

struct RefreshStatus: View {
    let loading: Bool
    let updated: Date?
    let error: String?
    var body: some View {
        if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).font(.footnote) }
        else if loading { ProgressView("Updating…").font(.footnote) }
    }
}

struct LibraryHome: View {
    let model: AppModel
    var body: some View {
        NavigationStack {
            List {
                Section("Your library") {
                    NavigationLink { BrowseScreen(model: model) } label: { Label("Browse", systemImage: "square.grid.2x2") }
                    NavigationLink { LikedSongsView(model: model) } label: { Label("Liked songs", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    NavigationLink { BrowserScreen(model: model, title: "Songs", kind: "tracks") } label: { Label("Songs", systemImage: "music.note") }
                    NavigationLink { BrowserScreen(model: model, title: "Albums", kind: "albums") } label: { Label("Albums", systemImage: "square.stack") }
                    NavigationLink { BrowserScreen(model: model, title: "Artists", kind: "artists") } label: { Label("Artists", systemImage: "music.mic") }
                    NavigationLink { PlaylistLibraryView(model: model) } label: { Label("Playlists", systemImage: "music.note.list") }
                    NavigationLink { MusicDownloadsView(model: model) } label: { Label("Downloads", systemImage: "arrow.down.circle") }.accessibilityIdentifier("musicDownloadsLibrary")
                    NavigationLink { TaggedSongsView(model: model) } label: { Label("Tagged songs", systemImage: "shazam.logo") }.accessibilityIdentifier("taggedSongsLibraryLink")
                    if model.books.visible { NavigationLink { AudiobookShelf(model:model) } label: { Label("Audiobooks", systemImage:"book.closed") } }
                    NavigationLink { MoodScreen(model: model) } label: { Label("Moods", systemImage: "circle.lefthalf.filled") }
                }.font(.title3).listRowBackground(Color.white.opacity(0.04))
                if let overview = model.library.overview {
                    let featured = Array(overview.items.filter { $0.section == "playlists" }.prefix(8))
                    if !featured.isEmpty {
                        Section("Made for listening") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 18) {
                                    ForEach(featured, id: \.identity) { item in
                                        NavigationLink { DetailScreen(model: model, entry: item) } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                RemoteCover(path: item.artwork, title: item.name, artwork: model.artwork)
                                                    .frame(width: 160, height: 160).clipShape(RoundedRectangle(cornerRadius: 12))
                                                Text(item.name).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                                                Text("\(item.trackCount) songs").font(.caption).foregroundStyle(.secondary)
                                            }.frame(width: 160, alignment: .leading)
                                        }.buttonStyle(.plain)
                                    }
                                }.padding(.vertical, 8)
                            }
                        }.listRowBackground(Color.clear)
                    }
                    let personal = overview.items.filter { $0.section == "personal" }
                    if !personal.isEmpty {
                        Section("Your playlists") {
                            ForEach(personal, id: \.identity) { item in
                                NavigationLink { DetailScreen(model: model, entry: item) } label: { EntryRow(item: item, artwork: model.artwork) }
                                    .accessibilityIdentifier("libraryPersonal-" + item.id)
                            }
                        }
                    }
                }
                Section { RefreshStatus(loading: model.library.loading, updated: model.library.updated, error: model.library.error) }
            }
            .scrollContentBackground(.hidden).background(Color.black)
            .accessibilityIdentifier("libraryHome")
            .navigationTitle("Library")
            .toolbar { ToolbarItem(placement: .topBarLeading) {
                if let image = model.brandIcon { Image(uiImage: image).resizable().scaledToFit().frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 7)).accessibilityLabel("Server icon") }
            } }
            .task { if model.library.overview == nil { await model.library.refresh() } }
            .refreshable { await model.library.refresh() }
        }
    }
}

struct EntryRow: View {
    let item: LibraryEntry
    let artwork: ArtworkStore
    var body: some View {
        HStack(spacing: 12) {
            RemoteCover(path: item.artwork, title: item.name, artwork: artwork).frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).foregroundStyle(.primary)
                if !item.subtitle.isEmpty { Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                Text("\(item.trackCount) songs").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }
}

struct CollectionScreen: View {
    let model: AppModel
    let section: String
    let title: String
    var mood: MoodGroup? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    var items: [LibraryEntry] {
        let all = model.library.overview?.items ?? []
        if let mood { return mood.slugs.compactMap { slug in all.first { $0.id == slug && $0.kind == "collections" } } }
        return all.filter { section == "channels" ? $0.kind == "channels" : $0.kind != "channels" && $0.section != "moods" }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let mood { MoodCover(mood: mood).frame(height: 150).clipShape(RoundedRectangle(cornerRadius: 16)); Text(mood.description).foregroundStyle(.secondary) }
                RefreshStatus(loading: model.library.loading, updated: model.library.updated, error: model.library.error)
                if items.isEmpty && !model.library.loading {
                    ContentUnavailableView("Nothing here yet", systemImage: "music.note.list", description: Text("Your available \(title.lowercased()) appear here after the library updates."))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 260 : 150), spacing: 18)], spacing: 24) {
                    ForEach(items, id: \.identity) { item in CollectionCard(model: model, item: item) }
                }
            }.padding()
        }.background(Color.black).navigationTitle(title)
        .task { if model.library.overview == nil { await model.library.refresh() } }
        .refreshable { await model.library.refresh() }
    }
}

struct CollectionCard: View {
    let model: AppModel
    let item: LibraryEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                NavigationLink { DetailScreen(model: model, entry: item) } label: {
                    RemoteCover(path: item.artwork, title: item.name, artwork: model.artwork, channel: item.kind == "channels").clipShape(RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain).accessibilityLabel("Details for \(item.name)")
                Button { Task { await model.playback.toggleSource(item.source) } } label: {
                    Image(systemName: model.playback.sourceShowsPause(item.source) ? "pause.fill" : "play.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.black)
                        .frame(width: 34, height: 34).background(.green, in: Circle()).frame(width: 44, height: 44)
                }.padding(6).disabled(item.trackCount == 0).accessibilityLabel("\(model.playback.sourceShowsPause(item.source) ? "Pause" : "Play") \(item.name)")
            }
            .overlay {
                if item.kind == "channels" {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            if item.kind != "channels" {
                Text(item.name).font(.headline).lineLimit(2)
                if item.kind == "albums" { Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                else { Text("\(item.trackCount) songs").font(.caption).foregroundStyle(.secondary) }
            } else if item.trackCount == 0 { Text("Preparing songs…").font(.caption).foregroundStyle(.secondary) }
        }.accessibilityElement(children: .contain)
            .accessibilityIdentifier("collectionCard-" + item.kind + "-" + item.id)
    }
}

struct MoodScreen: View {
    let model: AppModel
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 20)], spacing: 20) {
                    ForEach(model.library.overview?.moods ?? []) { mood in
                        NavigationLink { CollectionScreen(model: model, section: "moods", title: mood.name, mood: mood) } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                MoodCover(mood: mood).frame(height: 160).clipShape(RoundedRectangle(cornerRadius: 14))
                                Text(mood.name).font(.title2.bold()).foregroundStyle(.primary)
                                Text(mood.description).font(.subheadline).foregroundStyle(.secondary)
                                Text("\(mood.slugs.count) playlists").font(.caption).foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.plain).accessibilityIdentifier("mood-" + mood.id)
                    }
                }.padding()
                RefreshStatus(loading: model.library.loading, updated: model.library.updated, error: model.library.error).padding()
                if model.library.overview?.moods.isEmpty == true { ContentUnavailableView("Moods are on their way", systemImage: "sparkles", description: Text("Playable mood playlists appear here as your library grows.")) }
            }.background(Color.black).navigationTitle("Moods")
            .task { if model.library.overview == nil { await model.library.refresh() } }
            .refreshable { await model.library.refresh() }
        }
    }
}

struct MoodCover: View {
    let mood: MoodGroup
    private var symbol: String {
        ["feel-good": "sun.max.fill", "unwind": "water.waves", "focus": "circle.hexagongrid.fill", "sleep": "moon.stars.fill", "romance": "heart.fill", "reflection": "sun.horizon.fill", "energy": "waveform", "on-the-road": "road.lanes"][mood.id] ?? "sparkles"
    }
    private var tint: Color {
        let n = UInt(mood.color.dropFirst(), radix: 16) ?? 0x243b46
        return Color(red: Double((n >> 16) & 255) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
    }
    var body: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(0.6), tint, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(.white.opacity(0.05)).frame(width: 240).offset(x: 80, y: 60)
            Image(systemName: symbol).font(.system(size: 66, weight: .light)).foregroundStyle(.white.opacity(0.85))
        }.clipped().accessibilityHidden(true)
    }
}

// Match the server's casefold-based title order. Inspect the first scalar
// after folding: a grapheme such as i + combining dot still sorts with I.
enum CatalogSectionTitle {
    static func initial(_ title: String) -> String {
        let folded = title.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        guard let first = folded.unicodeScalars.first else { return "#" }
        switch first.value {
        case 65...90: return String(first)
        case 97...122: return String(first).uppercased()
        default: return "#"
        }
    }
}

struct BrowserScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    let model: AppModel
    let title: String
    @State private var browser: LibraryBrowser
    @State private var query = ""
    @AppStorage private var sortOrder: String
    @AppStorage("albumGrid") private var albumGrid = true
    @State private var likedOnly = false
    @State private var loadedRequestKey: String?
    @State private var globalSearch = false
    @State private var selectedEntry: LibraryEntry?
    @State private var opening = true
    let externalQuery: String?
    let artist: String?
    let isGlobalSearch: Bool
    private var activeQuery: String { externalQuery ?? query }
    private var activeTrackID: Int? {
        guard let id = model.playback.state?.currentTrackId, model.playback.rowStatus(for: id) == .playing else { return nil }
        return id
    }
    private var effectiveSort: String { activeQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? sortOrder : "relevance" }
    private var requestKey: String { activeQuery + "|" + sortOrder + "|" + String(likedOnly) }
    init(model: AppModel, title: String, kind: String, externalQuery: String? = nil, artist: String? = nil, isGlobalSearch: Bool = false) {
        self.model = model; self.title = title; self.externalQuery = externalQuery; self.artist = artist; self.isGlobalSearch = isGlobalSearch
        _browser = State(initialValue: LibraryBrowser(api: model.api, kind: kind))
        _sortOrder = AppStorage(wrappedValue: "title", "librarySort-" + kind)
    }
    var body: some View {
        Group {
            if externalQuery != nil { results }
            else if UIDevice.current.userInterfaceIdiom == .pad {
                // The tablet shell owns the persistent search field, including
                // when this screen is reached through nested Library links.
                results
            } else { results.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(title.lowercased())") }
        }
    }
    private var results: some View {
        FollowingSongList(model: model, browser: browser, query: activeQuery, follows: browser.kind == "tracks" && activeQuery.isEmpty && !likedOnly && activeTrackID != nil, showsReturnControl: false, pagesBackward: true, gridLayout: browser.kind == "albums" && albumGrid) { suspendFollowing in
            Section {
                if let artist {
                    NavigationLink("All songs") {
                        DetailScreen(model: model, entry: LibraryEntry(id: artist, kind: "artists", name: title))
                    }
                }
                // The grid's paging status belongs at its boundary. Inserting
                // a status above already visible covers moves every card.
                if browser.kind != "albums" || !albumGrid || browser.entries.isEmpty {
                    RefreshStatus(loading: browser.loading, updated: browser.updated, error: browser.error)
                }
            }
            if browser.kind == "tracks" {
                ForEach(trackSections, id: \.id) { section in
                    Section(section.name) {
                        ForEach(section.rows) { row in
                            SongRow(track: row.track, model: model, onScroll: suspendFollowing) {
                                browser.resumeFollowingRequest += 1
                                Task { await model.playback.play(source: catalogSource, trackId: row.track.id) }
                            }.id("song-\(row.id)")
                        }
                    }
                }
            } else if browser.kind == "albums" && albumGrid {
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 240))], alignment: .leading, spacing: 20) {
                        ForEach(browser.entries, id: \.identity) { item in
                            Button { selectedEntry = item } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    RemoteCover(path: item.artwork, title: item.name, artwork: model.artwork)
                                        .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 10))
                                    Text(item.name).font(.headline).lineLimit(2)
                                    Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }.contentShape(.interaction, Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("catalogEntry-\(item.identity)").id("entry-\(item.identity)")
                        }
                    }
                }.listRowBackground(Color.clear)
            } else {
                ForEach(Array(entrySections.enumerated()), id: \.offset) { _, section in
                    Section(section.name) {
                        ForEach(section.rows, id: \.identity) { item in
                            Button { selectedEntry = item } label: {
                                EntryRow(item: item, artwork: model.artwork)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(.interaction, Rectangle())
                            }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("catalogEntry-\(item.identity)")
                            .id("entry-\(item.identity)")
                        }
                    }
                }
            }
            if !browser.loading && browser.tracks.isEmpty && browser.entries.isEmpty && browser.error == nil {
                ContentUnavailableView(activeQuery.isEmpty ? "No \(title.lowercased()) yet" : "No matching \(title.lowercased())", systemImage: "magnifyingglass", description: Text(activeQuery.isEmpty ? "Music added to your server will appear here." : "Try another name."))
            }
            if externalQuery == nil && !isGlobalSearch && !activeQuery.isEmpty {
                Button("Search entire library", systemImage: "magnifyingglass") { globalSearch = true }
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedEntry) { item in
            if item.kind == "artists" {
                BrowserScreen(model: model, title: item.name, kind: "albums", artist: item.id).id(item.identity)
            } else { DetailScreen(model: model, entry: item).id(item.identity) }
        }
        .sheet(isPresented: $globalSearch) { SearchScreen(model: model, initialQuery: activeQuery).presentationDragIndicator(.visible) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !activeQuery.isEmpty { Text("Best match") }
                    if activeQuery.isEmpty {
                        Picker("Sort", selection: $sortOrder) {
                            Text(browser.kind == "tracks" ? "Title" : "Name").tag("title")
                            if browser.kind != "artists" { Text("Artist").tag("artist"); Text("Recently added").tag("recent") }
                        }
                    }
                    if browser.kind == "tracks" { Toggle("Liked songs only", isOn: $likedOnly) }
                    if browser.kind == "albums" { Toggle("Album grid", isOn: $albumGrid) }
                    if sortOrder == "title" && activeQuery.isEmpty {
                        Menu("Jump to letter") {
                            ForEach(Array("#ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init), id: \.self) { letter in
                                Button(letter) { Task { await browser.load(query: activeQuery, letter: letter) } }
                            }
                        }
                    }
                } label: { Image(systemName: "line.3.horizontal.decrease") }
                .accessibilityLabel("Library options")
            }
        }
        .task(id: requestKey) {
            let isOpening = opening
            opening = false
            // Returning from a sheet is not a new catalog request. Replacing
            // rows here can dismiss a native menu or reset manual browsing.
            // New queries/navigation and explicit pull-to-refresh still load.
            if !isOpening, loadedRequestKey == requestKey, browser.updated != nil { return }
            // Keep the identity of the request being displayed, including when
            // its first read succeeds through Retry. A successful retry sets
            // browser.updated; returning from details must then retain its pages.
            loadedRequestKey = requestKey
            if !isOpening { browser.navigationRevision += 1 }
            browser.sort = effectiveSort; browser.likedOnly = likedOnly; browser.artist = artist
            browser.resetSearch()
            do { try await Task.sleep(for: .milliseconds(activeQuery.isEmpty ? 0 : 150)) } catch { return }
            await browser.load(query: activeQuery, around: isOpening && activeQuery.isEmpty && !likedOnly && browser.kind == "tracks" ? activeTrackID : nil)
        }
        .refreshable { await browser.load(query: activeQuery) }
        .task(id:browser.needsRecovery && scenePhase == .active) {
            guard scenePhase == .active else { return }
            var attempt = 0
            while browser.needsRecovery, !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(min(30,pow(2,Double(min(attempt + 1,5)))) * Double.random(in:0.8...1.2))) } catch { return }
                guard !Task.isCancelled else { return }
                if !browser.loading { await browser.retry() }; attempt += 1
            }
        }
    }
    private func initial(_ title: String) -> String { CatalogSectionTitle.initial(title) }
    private var trackSections: [(id: String, name: String, rows: [LibraryBrowser.TrackRow])] {
        guard effectiveSort == "title" else { return [("Songs", "Songs", browser.trackRows)] }
        // Keep server order, including punctuation and non-Latin titles. Use a
        // unique section identity even if several nonalphabetic runs exist.
        var groups: [(id: String, name: String, rows: [LibraryBrowser.TrackRow])] = []
        for row in browser.trackRows {
            let name = initial(row.track.title)
            if groups.last?.name == name {
                groups[groups.count - 1].rows.append(row)
                if name == "#" { groups[groups.count - 1].id = "#-\(row.id)" }
            }
            else { groups.append((name == "#" ? "#-\(row.id)" : name, name, [row])) }
        }
        return groups
    }
    private var entrySections: [(name: String, rows: [LibraryEntry])] {
        guard effectiveSort == "title" else { return [("Albums", browser.entries)] }
        var groups: [(name: String, rows: [LibraryEntry])] = []
        for row in browser.entries {
            let name = initial(row.name)
            if groups.last?.name == name { groups[groups.count - 1].rows.append(row) }
            else { groups.append((name, [row])) }
        }
        return groups
    }
    private var catalogSource: LibrarySource {
        let options: [String: Any] = ["q": activeQuery, "sort": effectiveSort, "liked": likedOnly]
        let data = (try? JSONSerialization.data(withJSONObject: options, options: .sortedKeys)) ?? Data()
        return LibrarySource(kind: "catalog", id: String(decoding: data, as: UTF8.self))
    }
}

// Observe the existing UIKit pan recognizer from a visible current-song row.
// No new recognizer, delegate replacement or hit-testing layer: native menus,
// row taps, swipe actions and queue reordering retain their input handling.
struct NativeListScrollObserver: UIViewRepresentable {
    var onScroll: () -> Void
    func makeUIView(context: Context) -> ObserverView { ObserverView() }
    func updateUIView(_ view: ObserverView, context: Context) { view.onScroll = onScroll; view.connect() }
    static func dismantleUIView(_ view: ObserverView, coordinator: ()) { view.disconnect() }
    final class ObserverView: UIView {
        var onScroll: (() -> Void)?
        private weak var pan: UIPanGestureRecognizer?
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { disconnect() } else { connect() } }
        override func didMoveToSuperview() { super.didMoveToSuperview(); connect() }
        override func layoutSubviews() { super.layoutSubviews(); connect() }
        func connect() {
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    let recognizer = scroll.panGestureRecognizer
                    guard pan !== recognizer else { return }
                    disconnect(); pan = recognizer
                    recognizer.addTarget(self, action: #selector(scrolled(_:)))
                    return
                }
                ancestor = view.superview
            }
        }
        func disconnect() { pan?.removeTarget(self, action: #selector(scrolled(_:))); pan = nil }
        @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
            if recognizer.state == .began { onScroll?() }
        }
    }
}

/// Keep geometry tied to the page that produced it. List may remove the old
/// footer after reporting the new footer, and may report visibility repeatedly
/// before a SwiftUI task starts. Neither event may erase or cancel pending work.
struct CatalogPageBoundary {
    private(set) var offset: Int?
    private(set) var frame = CGRect.zero
    private(set) var inFlight = false

    mutating func update(offset: Int, frame: CGRect, currentOffset: Int?) {
        guard offset == currentOffset else { return }
        self.offset = offset
        self.frame = frame
    }
    mutating func remove(offset: Int) {
        guard self.offset == offset else { return }
        self.offset = nil
        frame = .zero
    }
    mutating func begin(currentOffset: Int?, viewport: CGRect, loading: Bool, hasError: Bool) -> Bool {
        guard !inFlight, !loading, !hasError, let currentOffset,
              offset == currentOffset, !frame.isEmpty, !viewport.isEmpty,
              viewport.intersects(frame) else { return false }
        inFlight = true
        return true
    }
    mutating func finish() { inFlight = false }
}

/// Shared visibility boundary for Browse categories and the playback queue.
struct AutomaticCatalogPage: View {
    let offset: Int
    let loading: Bool
    let viewport: CGRect
    let load: @MainActor () async -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var boundary = CatalogPageBoundary()
    @State private var request = 0
    var body: some View {
        ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityLabel("Loading more items")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                boundary.update(offset: offset, frame: frame, currentOffset: offset); requestPage()
            }
            .onChange(of: viewport) { requestPage() }
            .onChange(of: loading) { if !loading { requestPage() } }
            .onChange(of: scenePhase) { if scenePhase == .active { requestPage() } }
            .onDisappear { boundary.remove(offset: offset) }
            .task(id: request) {
                guard request > 0, boundary.inFlight, !Task.isCancelled else { return }
                defer { boundary.finish() }
                await load()
            }
    }
    private func requestPage() {
        guard scenePhase == .active,
              boundary.begin(currentOffset: offset, viewport: viewport, loading: loading, hasError: false) else { return }
        request += 1
    }
}

/// User-driven scrolling always wins over playback following. Only the active
/// collection (or the unfiltered Songs view) follows, never a different playlist.
struct FollowingSongList<Content: View>: View {
    let model: AppModel
    let browser: LibraryBrowser
    var query = ""
    var follows: Bool
    var showsReturnControl = true
    var pagesBackward = false
    var gridLayout = false
    @ViewBuilder let content: (@escaping () -> Void) -> Content
    @State private var following = true
    @State private var jump = 0
    @State private var manuallyScrolled = false
    @State private var previousVisible = false
    @State private var previousRequest = 0
    @State private var pagingPrevious = false
    @State private var viewport = CGRect.zero
    @State private var nextBoundary = CatalogPageBoundary()
    @State private var nextRequest = 0
    @ScaledMetric(relativeTo: .footnote) private var gridFooterHeight: CGFloat = 88
    private var currentID: Int? { model.playback.state?.currentTrackId }
    var body: some View {
        ScrollViewReader { proxy in
            positionedList(observedList(pagedList), proxy: proxy)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewport = $0; requestNext() }
        }
    }
    private var songList: some View {
        Group {
            if gridLayout {
                // A cover grid must own its scroll content. Hosting the whole
                // LazyVGrid in one List row lets a page append remeasure that
                // row and return UICollectionView to the row's beginning.
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) { listRows }
                        .padding(24)
                }
                .accessibilityIdentifier("albumGridScroll")
                .modifier(ScrollPullRefresh(title: "Albums", identifier: "albumGridPullRefresh", event: "catalog-pull-refresh") {
                    await browser.load(query: query)
                })
            } else {
                List { listRows }
            }
        }
        .scrollContentBackground(.hidden).background(Color.black)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting || phase == .tracking { suspendFollowing() }
        }
    }
    @ViewBuilder private var listRows: some View {
        if pagesBackward, browser.previousOffset != nil {
            ProgressView().frame(maxWidth: .infinity)
                .accessibilityLabel(browser.kind == "tracks" ? "Loading previous songs" : "Loading previous items")
                .onGeometryChange(for: Bool.self) { geometry in
                    viewport.height > 0 && viewport.intersects(geometry.frame(in: .global))
                } action: { visible in previousVisible = visible; if visible { requestPrevious() } }
                .onDisappear { previousVisible = false }
                .id("previous-page-\(browser.previousOffset ?? 0)")
        }
        content { suspendFollowing() }
        if gridLayout {
            if browser.nextOffset != nil || browser.error != nil {
                // Keep the bottom boundary's height during Retry -> loading.
                // Shrinking it clamps a scroll view already at its bottom and
                // shifts the visible covers before the new page arrives.
                VStack(spacing: 8) { pageControls }
                    .frame(maxWidth: .infinity, minHeight: gridFooterHeight)
            }
        } else {
            pageControls
        }
    }
    @ViewBuilder private var pageControls: some View {
        if let offset = browser.nextOffset, browser.error == nil {
            ProgressView().frame(maxWidth: .infinity)
                .accessibilityLabel("Loading more items")
                // Geometry transforms must depend only on their proxy. Read
                // the current viewport in the action, after layout has updated
                // it, and publish only visibility changes to the long grid.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    let visibleFrame = !viewport.isEmpty && viewport.intersects(frame) ? viewport : .zero
                    guard nextBoundary.offset != offset || nextBoundary.frame != visibleFrame else { return }
                    nextBoundary.update(offset: offset, frame: visibleFrame, currentOffset: browser.nextOffset)
                    requestNext()
                }
                .onDisappear { nextBoundary.remove(offset: offset) }
                .id("next-page-\(offset)")
        }
        if browser.error != nil {
            if gridLayout, !browser.entries.isEmpty {
                RefreshStatus(loading: browser.loading, updated: browser.updated, error: browser.error)
            }
            Button("Retry") { Task { await browser.retry() } }.disabled(browser.loading)
        }
    }
    private var pagedList: some View {
        songList
            .task(id: previousRequest) {
                guard previousRequest > 0, manuallyScrolled, previousVisible,
                      !browser.loading, browser.previousOffset != nil else { return }
                pagingPrevious = true
                previousVisible = false
                defer { pagingPrevious = false }
                // Native List applies the insertion using stable row identities.
                // Do not issue scrollTo while its collection-view snapshot is
                // changing: the old index path can already be invalid, and a
                // forced top anchor would override an ongoing user drag.
                await browser.load(query: query, previous: true)
            }
            .task(id: nextRequest) {
                guard nextRequest > 0, nextBoundary.inFlight else { return }
                defer { nextBoundary.finish(); requestNext() }
                guard !Task.isCancelled else { return }
                await browser.load(query: query, more: true)
            }
            .onChange(of: browser.loading) { if !browser.loading { requestPrevious(); requestNext() } }
    }
    private func observedList<Base: View>(_ base: Base) -> some View {
        base
            .onChange(of: query) { following = false; cancelPrevious() }
            .onChange(of: browser.navigationRevision) { following = false; cancelPrevious() }
            .onChange(of: browser.sort) { if !pagesBackward { following = false } }
            .onChange(of: browser.likedOnly) { if !pagesBackward { following = false } }
            .onChange(of: follows) { if follows && following { jump += 1 } }
            .onChange(of: browser.resumeFollowingRequest) { following = true }
            .onChange(of: model.playback.state?.playId) { if following && follows { jump += 1 } }
            .onChange(of: currentID) { if following && follows { jump += 1 } }
    }
    private func positionedList<Base: View>(_ base: Base, proxy: ScrollViewProxy) -> some View {
        base
            .onChange(of: browser.updated) {
                if following && follows { center(proxy) }
            }
            .task(id: jump) {
                guard jump > 0, following, follows, let currentID else { return }
                if !browser.tracks.contains(where: { $0.id == currentID }) {
                    await browser.load(query: query, around: currentID)
                }
                guard !Task.isCancelled, following, self.currentID == currentID else { return }
                center(proxy)
            }
            .safeAreaInset(edge: .bottom) {
                if showsReturnControl && !following && follows && currentID != nil {
                    Button("Show playing song", systemImage: "speaker.wave.2.fill") { following = true; jump += 1 }
                        .buttonStyle(.borderedProminent).tint(.green).foregroundStyle(.black)
                        .padding(8).frame(maxWidth: .infinity).background(.bar)
                }
            }
    }
    private func requestNext() {
        guard nextBoundary.begin(currentOffset: browser.nextOffset, viewport: viewport,
                                 loading: browser.loading, hasError: browser.error != nil) else { return }
        nextRequest += 1
    }
    private func cancelPrevious() {
        manuallyScrolled = false
        previousRequest += 1
    }
    private func suspendFollowing() {
        following = false
        manuallyScrolled = true
        requestPrevious()
    }
    private func requestPrevious() {
        guard pagesBackward, manuallyScrolled, previousVisible, !pagingPrevious,
              !browser.loading, browser.error == nil, browser.previousOffset != nil else { return }
        previousRequest += 1
    }
    private func center(_ proxy: ScrollViewProxy) {
        guard let currentID, let row = browser.trackRows.first(where: { $0.track.id == currentID }) else { return }
        proxy.scrollTo("song-\(row.id)", anchor: .center)
    }
}

// Shared by catalog lists, recent songs, and the queue's current entry.
// Upcoming queue occurrences are deliberately never marked, even for the same ID.
enum TrackPlaybackStatus: String {
    case playing = "Now playing"
    case paused = "Paused"
    case preparing = "Starting playback"

    static func resolve(trackID: Int, currentTrackID: Int?,
                        playing: Bool, wantsPlayback: Bool) -> Self? {
        guard currentTrackID == trackID else { return nil }
        return playing ? .playing : (wantsPlayback ? .preparing : .paused)
    }
    var symbol: String {
        switch self {
        case .playing: "speaker.wave.2.fill"
        case .paused: "pause.fill"
        case .preparing: "speaker.fill"
        }
    }
}

extension PlaybackCoordinator {
    func rowStatus(for trackID: Int) -> TrackPlaybackStatus? {
        if selectingTrackID == trackID { return .preparing }
        return TrackPlaybackStatus.resolve(trackID: trackID, currentTrackID: currentTrackID,
            playing: hasOtherOutput ? state?.observed == "playing" && state?.playing == true : rowOutputIsPlaying,
            wantsPlayback: showsPauseControl)
    }
}

struct TrackPlaybackLabel: View {
    let status: TrackPlaybackStatus
    var body: some View {
        Label(status.rawValue, systemImage: status.symbol)
            .font(.caption.weight(.semibold)).foregroundStyle(.green)
            .lineLimit(1)
            .accessibilityHidden(true)
    }
}

struct SongRow: View {
    let track: Track
    let model: AppModel
    var onScroll: (() -> Void)? = nil
    private var playbackStatus: TrackPlaybackStatus? { model.playback.rowStatus(for: track.id) }
    private var artwork: ArtworkStore { model.artwork }
    private var favorites: FavoritesStore { model.favorites }
    @State private var showPopularity = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .title3) private var statusIconSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var minimumTextWidth: CGFloat = 132
    let play: () -> Void
    var body: some View {
        // One set of native controls and presentation state survives every
        // width proposal. Do not ask ViewThatFits to size two copies of the
        // same menu/sheet hierarchy while UIKit is rotating its list cells.
        SongRowLayout(minimumInformationWidth: minimumTextWidth + 56,
                      accessibility: typeSize.isAccessibilitySize,
                      rightToLeft: layoutDirection == .rightToLeft) {
            playButton
            HStack(spacing: 0) { popularityButton }
            HStack(spacing: 8) { downloadedBadge; likeAndMore }
        }
        .background {
            if track.id == model.playback.state?.currentTrackId, let onScroll {
                NativeListScrollObserver(onScroll: onScroll).accessibilityHidden(true)
            }
        }
        .listRowBackground(playbackStatus == nil ? nil : Color.green.opacity(0.12))
        .sheet(isPresented: $showPopularity) {
            NavigationStack {
                List {
                    Text("1–3 coins reflect streaming reach, charts and airplay. Blank means below threshold or insufficient evidence.")
                    ForEach(Array((track.popularity?.evidence ?? []).enumerated()), id: \.offset) { _, evidence in
                        if let value = evidence.url, let url = URL(string: value), ["https", "http"].contains(url.scheme ?? "") {
                            Link(evidence.source ?? "Source", destination: url)
                        } else { Text(evidence.source ?? "Popularity evidence") }
                    }
                }.navigationTitle("Popularity").toolbar { Button("Done") { showPopularity = false } }
            }
        }
    }
    private var playButton: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                RemoteCover(path: track.artwork ?? "/api/v1/artwork/\(track.id)", title: "", artwork: artwork).frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title).foregroundStyle(playbackStatus == nil ? Color.primary : Color.green)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text(track.artist).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    if let playbackStatus { TrackPlaybackLabel(status: playbackStatus) }
                }
                .frame(minWidth: typeSize.isAccessibilitySize ? nil : minimumTextWidth,
                       maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Play \(track.title) by \(track.artist)")
            // Use this button's bounds rather than a recycled artwork or text
            // descendant when assistive technologies resolve a list-row tap.
            .accessibilityActivationPoint(UnitPoint.center)
            .accessibilityValue([playbackStatus?.rawValue, model.musicDownloads.isDownloaded(track.id) ? "Downloaded" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("songRow-\(track.id)")
    }
    @ViewBuilder private var popularityButton: some View {
        if let popularity = track.popularity, popularity.doubloons > 0 {
            Button { showPopularity = true } label: {
                Text(String(repeating: "🟡", count: min(3, max(0, popularity.doubloons))) + (popularity.rising == true ? " ↗" : ""))
                    .font(.caption).frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    // Match the inset on Like's leading side, including Dynamic Type.
                    .padding(.trailing, max(8, (44 - statusIconSize) / 2))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Popularity: \(popularity.doubloons) of 3. View sources")
        }
    }
    private var downloadedBadge: some View {
        MusicDownloadedBadge(ready: model.musicDownloads.isDownloaded(track.id))
            .accessibilityIdentifier("downloadedSongBadge-\(track.id)")
    }
    private var likeAndMore: some View {
        HStack(spacing: 8) {
            FavoriteButton(favorites: favorites, track: track)
            SongActionsMenu(track: track, model: model, controlIconSize: statusIconSize).equatable()
        }
    }
}

/// A bounded layout pass chooses placement, without changing child identity or
/// publishing geometry into state. The three children are information,
/// popularity, and actions; only the final two use their small intrinsic sizes.
struct SongRowLayout: Layout {
    var minimumInformationWidth: CGFloat
    var accessibility = false
    var rightToLeft = false

    private struct Arrangement {
        var width: CGFloat
        var sizes: [CGSize]
        var origins: [CGPoint]
        var height: CGFloat
    }
    private func finite(_ size: CGSize) -> CGSize {
        CGSize(width: size.width.isFinite ? max(0, size.width) : 0,
               height: size.height.isFinite ? max(0, size.height) : 0)
    }
    private func arrangement(_ proposal: ProposedViewSize, _ subviews: Subviews) -> Arrangement {
        guard subviews.count == 3 else { return Arrangement(width: 0, sizes: [], origins: [], height: 0) }
        let popularity = finite(subviews[1].sizeThatFits(.unspecified))
        let actions = finite(subviews[2].sizeThatFits(.unspecified))
        let minimum = minimumInformationWidth.isFinite ? max(0, minimumInformationWidth) : 188
        let idealWidth = minimum + popularity.width + actions.width
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? idealWidth
        let stacked = accessibility || width < idealWidth
        let informationWidth = stacked ? width : max(0, width - popularity.width - actions.width)
        let information = finite(subviews[0].sizeThatFits(ProposedViewSize(width: informationWidth, height: nil)))
        if !stacked {
            let height = max(information.height, popularity.height, actions.height)
            return Arrangement(width: width, sizes: [CGSize(width: informationWidth, height: information.height), popularity, actions],
                origins: [CGPoint(x: 0, y: (height-information.height)/2),
                          CGPoint(x: informationWidth, y: (height-popularity.height)/2),
                          CGPoint(x: width-actions.width, y: (height-actions.height)/2)], height: height)
        }
        if accessibility {
            let hasPopularity = popularity.width > 0 && popularity.height > 0
            let popularityY = information.height + (hasPopularity ? 12 : 0)
            let actionsY = popularityY + (hasPopularity ? popularity.height : 0) + 12
            return Arrangement(width: width, sizes: [CGSize(width: width, height: information.height), popularity, actions],
                origins: [.zero, CGPoint(x: 0, y: popularityY), CGPoint(x: max(0, width-actions.width), y: actionsY)],
                height: actionsY + actions.height)
        }
        let secondaryHeight = max(popularity.height, actions.height)
        let secondaryY = information.height + 8
        return Arrangement(width: width, sizes: [CGSize(width: width, height: information.height), popularity, actions],
            origins: [.zero, CGPoint(x: 0, y: secondaryY+(secondaryHeight-popularity.height)/2),
                      CGPoint(x: max(0, width-actions.width), y: secondaryY+(secondaryHeight-actions.height)/2)],
            height: secondaryY + secondaryHeight)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let value = arrangement(proposal, subviews)
        return CGSize(width: value.width, height: value.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let value = arrangement(ProposedViewSize(width: bounds.width, height: nil), subviews)
        for (index, size) in value.sizes.enumerated() {
            let point = value.origins[index]
            let x = rightToLeft ? bounds.maxX-point.x-size.width : bounds.minX+point.x
            subviews[index].place(at: CGPoint(x: x, y: bounds.minY+point.y), anchor: .topLeading,
                                 proposal: ProposedViewSize(size))
        }
    }
}

/// UIKit owns the presented menu and its scroll position. SwiftUI updates only
/// the provider for the next opening, not UIButton.menu while it is onscreen.
struct StableSongMenu: UIViewRepresentable {
    let label: String
    var symbolSize: CGFloat = 20
    let actions: @MainActor () -> [UIMenuElement]
    @MainActor final class Coordinator {
        var actions: @MainActor () -> [UIMenuElement]
        init(actions: @escaping @MainActor () -> [UIMenuElement]) { self.actions = actions }
    }
    func makeCoordinator() -> Coordinator { Coordinator(actions: actions) }
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.adjustsImageSizeForAccessibilityContentSizeCategory = false
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .regular), forImageIn: .normal)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.clipsToBounds = true
        button.tintColor = .secondaryLabel
        button.showsMenuAsPrimaryAction = true
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in
            completion(coordinator.actions())
        }])
        button.accessibilityLabel = label
        return button
    }
    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.actions = actions
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .regular), forImageIn: .normal)
        button.accessibilityLabel = label
    }
}

// Browsing destinations use the available iPad window, with their own explicit
// dismissal control. iPhone retains its established sheet presentation.
private extension View {
    @ViewBuilder func musicBrowserPresentation<Item: Identifiable, Content: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            fullScreenCover(item: item, content: content)
        } else {
            sheet(item: item, content: content)
        }
    }
}

struct SongActionsMenu: View, Equatable {
    // Playback ticks must not rebuild an open menu. Local presentation state
    // and observed favorites still invalidate this view normally.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.track == rhs.track && lhs.model === rhs.model && lhs.includesSleepTimer == rhs.includesSleepTimer && lhs.controlIconSize == rhs.controlIconSize
    }
    let track: Track
    let model: AppModel
    var includesSleepTimer = false
    var controlIconSize: CGFloat = 20
    private var favorites: FavoritesStore { model.favorites }
    @State private var playlistTrack: Track?
    @State private var showQueue = false
    @State private var destination: LibraryEntry?
    @State private var originalAlbumTrack: Track?
    @State private var showSleepTimer = false
    @State private var removingSongDownload: Track?
    @State private var songDownloadError: String?
    @State private var preparingShare = false
    @State private var songShare: SongSharePresentation?
    @State private var shareError: String?
    private var buttonWidth: CGFloat {
        let configuration = UIImage.SymbolConfiguration(pointSize: controlIconSize, weight: .regular)
        return max(44, (UIImage(systemName: "ellipsis", withConfiguration: configuration)?.size.width ?? controlIconSize) + 16)
    }
    var body: some View {
        StableSongMenu(label: "More options for \(track.title)", symbolSize: controlIconSize) {
            // Evaluated once when the menu opens. Playback/metadata updates may
            // change the next menu, never the one the listener is scrolling.
            let selected = track
            @MainActor func action(_ title: String, _ image: String, _ perform: @escaping @MainActor () -> Void) -> UIAction {
                UIAction(title: title, image: UIImage(systemName: image)) { _ in perform() }
            }
            let liked = favorites.ids.contains(selected.id)
            let like = action(liked ? "Remove from Liked songs" : "Add to Liked songs", liked ? "checkmark.circle.fill" : "plus.circle") {
                Task { await favorites.toggle(selected.id) }
            }
            if favorites.pending.contains(selected.id) { like.attributes = .disabled }
            let share = action("Share song", "square.and.arrow.up") {
                guard !preparingShare else { return }
                preparingShare = true
                Task {
                    defer { preparingShare = false }
                    do {
                        let link = try await model.api.createSongShare(trackId: selected.id)
                        let cover = (model.playback.currentTrackID == selected.id ? model.playback.artwork : nil)
                            ?? selected.artwork.flatMap { model.artwork.cachedImage($0, pixels: 384) ?? model.artwork.cachedImage($0, pixels: 512) }
                        songShare = SongSharePresentation(share: link, cover: cover)
                    } catch { shareError = error.localizedDescription }
                }
            }
            if preparingShare { share.attributes = .disabled }
            var actions: [UIMenuElement] = [like,
                share,
                action("Add to playlist", "music.note.list") { playlistTrack = selected },
                action("Add to queue", "text.badge.plus") { Task { await model.playback.send("queue", ids: [selected.id]) } },
                action("Go to song radio", "dot.radiowaves.left.and.right") {
                    destination = LibraryEntry(id: String(selected.id), kind: "radio-track", name: selected.title + " Radio")
                }]
            if model.musicDownloads.hasIndividualDownload(selected.id) {
                actions.insert(action("Remove Download", "trash") { removingSongDownload = selected }, at: 2)
            } else {
                let download = action("Download", "arrow.down.circle") {
                    Task {
                        await model.musicDownloads.download(selected)
                        songDownloadError = model.musicDownloads.errors[MusicDownloads.key(MusicDownloads.individualSource)]
                    }
                }
                if model.musicDownloads.preparingSongs.contains(selected.id) { download.attributes = .disabled }
                actions.insert(download, at: 2)
            }
            if let id = selected.artistId {
                actions.append(action("Go to artist radio", "dot.radiowaves.left.and.right") { destination = LibraryEntry(id: id, kind: "radio-artist", name: selected.artist + " Radio") })
                actions.append(action("Go to artist", "person") { destination = LibraryEntry(id: id, kind: "artists", name: selected.artist) })
            }
            actions.append(action("Go to queue", "list.bullet") { showQueue = true })
            if let id = selected.albumId {
                actions.append(action("Go to album", "square.stack") { destination = LibraryEntry(id: id, kind: "albums", name: selected.album) })
            }
            actions.append(action("Browse original album", "square.stack") { originalAlbumTrack = selected })
            if includesSleepTimer || model.playback.currentTrackID == selected.id {
                let playback = model.playback
                let timer = playback.sleepTimer
                let title = timer.isActive ? "Sleep timer · \(timer.remaining())" : "Sleep timer"
                let timerAction = action(title, "moon.zzz") { showSleepTimer = true }
                if !playback.canSetSleepTimer { timerAction.attributes = .disabled }
                actions.append(timerAction)
            }
            return actions
        }.frame(width: buttonWidth, height: max(44, controlIconSize + 16))
        .confirmationDialog("Remove song download?", isPresented: Binding(get: { removingSongDownload != nil }, set: { if !$0 { removingSongDownload = nil } }), titleVisibility: .visible) {
            Button("Remove Download", role: .destructive) {
                guard let selected = removingSongDownload else { return }
                removingSongDownload = nil
                Task {
                    await model.musicDownloads.removeSong(selected.id)
                    songDownloadError = model.musicDownloads.errors[MusicDownloads.key(MusicDownloads.individualSource)]
                }
            }
        } message: { Text("The song stays in your library. Downloaded albums or playlists can also keep it on this device. Current playback continues.") }
        .alert("Couldn’t update download", isPresented: Binding(get: { songDownloadError != nil }, set: { if !$0 { songDownloadError = nil } })) {
            Button("OK") { songDownloadError = nil }
        } message: { Text(songDownloadError ?? "Try again.") }
        .sheet(item: $playlistTrack) { selected in AddToPlaylistView(model: model, track: selected) }
        .sheet(item: $songShare) { value in SongShareSheet(presentation: value) }
        .alert("Couldn’t share song", isPresented: Binding(get: { shareError != nil }, set: { if !$0 { shareError = nil } })) {
            Button("OK") { shareError = nil }
        } message: { Text(shareError ?? "Try again.") }
        .sheet(isPresented: $showQueue) { UpNextView(playback: model.playback) }
        .sheet(isPresented: $showSleepTimer) {
            PlaybackOptionsSheet(title: "Sleep timer", selected: model.playback.sleepTimer.selection,
                                 options: PlaybackOption.sleepOptions(end: "End of song")) { value in
                model.playback.setSleepTimer(value == "off" ? .off : value == "end" ? .endOfSong : .minutes(Int(value) ?? 0))
            }
        }
        .musicBrowserPresentation(item: $destination) { entry in
            NavigationStack { DetailScreen(model: model, entry: entry).toolbar { Button("Done") { destination = nil } } }
        }
        .musicBrowserPresentation(item: $originalAlbumTrack) { selected in OriginalAlbumView(model: model, track: selected) }
    }
}

struct DetailScreen: View {
    let model: AppModel
    let entry: LibraryEntry
    @State private var browser: LibraryBrowser
    @State private var editingPlaylist = false
    @State private var downloadOptions = false
    @Environment(\.dismiss) private var dismiss
    init(model: AppModel, entry: LibraryEntry) {
        self.model = model; self.entry = entry
        _browser = State(initialValue: LibraryBrowser(api: model.api, source: entry.source))
    }
    var body: some View {
        let item = browser.item ?? entry
        FollowingSongList(model: model, browser: browser, follows: model.playback.isCurrentSource(item.source)) { suspendFollowing in
            Section {
                VStack(spacing: 16) {
                    RemoteCover(path: item.artwork ?? entry.artwork, title: item.name, artwork: model.artwork, channel: item.kind == "channels").frame(maxWidth: 260).clipShape(RoundedRectangle(cornerRadius: 16))
                    Text(item.name).font(.title.bold()).multilineTextAlignment(.center)
                    if !item.subtitle.isEmpty { Text(item.subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                    Text("\(item.trackCount) songs").font(.subheadline).foregroundStyle(.secondary)
                    if let download = model.musicDownloads.collection(for: item.source) {
                        let status = model.musicDownloads.status(download)
                        Label(status.finished ? "Downloaded" : status.title, systemImage: status.finished ? "checkmark.circle.fill" : "arrow.down.circle")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("collectionDownloadStatus")
                    } else if model.musicDownloads.preparing.contains(MusicDownloads.key(item.source)) {
                        Text("Preparing download").font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier("collectionDownloadStatus")
                    } else if let error = model.musicDownloads.errors[MusicDownloads.key(item.source)] {
                        Text(error).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                    }
                    HStack(spacing: 16) {
                        Button { Task { await model.playback.toggleSource(item.source) } } label: { Label(model.playback.sourceShowsPause(item.source) ? "Pause" : "Play", systemImage: model.playback.sourceShowsPause(item.source) ? "pause.fill" : "play.fill").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.borderedProminent).tint(.green).foregroundStyle(.black).accessibilityIdentifier("playCollection")
                        if item.kind != "channels" {
                            let shuffled = model.playback.sourceShowsShuffle(item.source)
                            Button { browser.resumeFollowingRequest += 1; Task { await model.playback.shuffleSource(item.source) } } label: {
                                Label("Shuffle", systemImage: "shuffle")
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }.buttonStyle(.borderedProminent)
                                .tint(shuffled ? .green : .green.opacity(0.16))
                                .foregroundStyle(shuffled ? Color.black : Color.green)
                                .accessibilityValue(shuffled ? "on" : "off")
                                .accessibilityHint(shuffled ? (model.playback.sourceShowsPause(item.source) ? "Turn shuffle off" : "Resume shuffled playback") : "Start this collection in shuffle mode")
                                .accessibilityIdentifier("shuffleCollection")
                        }
                    }.disabled(item.trackCount == 0 || model.playback.isSourceActionPending(item.source))
                }.frame(maxWidth: .infinity).padding(.vertical)
            }.listRowBackground(Color.clear)
            Section {
                if browser.previousOffset != nil { Button("Earlier songs") { Task { await browser.load(previous: true) } }.disabled(browser.loading) }
                RefreshStatus(loading: browser.loading, updated: browser.updated, error: browser.error)
                ForEach(browser.trackRows) { row in
                    let track = row.track
                    SongRow(track: track, model: model, onScroll: suspendFollowing) { browser.resumeFollowingRequest += 1; Task { await model.playback.play(source: item.source, trackId: track.id) } }.id("song-\(row.id)")
                }
                if !browser.loading && browser.total == 0 && browser.error == nil { Text("No local songs yet.").foregroundStyle(.secondary) }
            }
        }.scrollContentBackground(.hidden).background(Color.black)
        .accessibilityIdentifier("libraryDetailScroll")
        .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if ["albums", "playlists", "collections"].contains(item.kind) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if model.musicDownloads.collection(for: item.source) != nil || model.musicDownloads.preparing.contains(MusicDownloads.key(item.source)) {
                            downloadOptions = true
                        } else {
                            Task { await model.musicDownloads.download(item.source) }
                        }
                    } label: {
                        if let collection = model.musicDownloads.collection(for: item.source) {
                            MusicDownloadIndicator(status: model.musicDownloads.status(collection))
                        } else if model.musicDownloads.preparing.contains(MusicDownloads.key(item.source)) {
                            ProgressView().frame(width: 26, height: 26)
                        } else { Image(systemName: "arrow.down.circle") }
                    }.accessibilityLabel(model.musicDownloads.collection(for: item.source) != nil ? "View download" : "Download")
                        .accessibilityIdentifier("downloadMusicCollection")
                }
            }
            if item.kind == "playlists", item.editable == true {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit playlist", systemImage: "ellipsis") { editingPlaylist = true }.accessibilityIdentifier("editPlaylist")
                }
            }
        }
        .sheet(isPresented: $editingPlaylist) {
            EditPlaylistView(model: model, entry: item, onDeleted: { dismiss() }, onChanged: { Task { await browser.load() } })
        }
        .sheet(isPresented: $downloadOptions) {
            NavigationStack {
                MusicDownloadDetail(model: model, id: MusicDownloads.key(item.source), placeholder: item)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { downloadOptions = false }
                                .labelStyle(.iconOnly).accessibilityLabel("Close downloads")
                                .accessibilityIdentifier("closeMusicDownloads")
                        }
                    }
            }
            .presentationSizing(.page).presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        .task { if browser.updated == nil { await browser.load(around: model.playback.isCurrentSource(item.source) ? model.playback.state?.currentTrackId : nil) }; await browser.refreshPopularity() }.refreshable { await browser.load() }
    }
}

struct SearchScopePicker: View {
    @Binding var kind: String
    var body: some View {
        Picker("Search category", selection: $kind) {
            Text("All").tag("all"); Text("Songs").tag("tracks")
            Text("Albums").tag("albums"); Text("Artists").tag("artists")
        }.pickerStyle(.segmented)
    }
}

struct AllSearchResults: View {
    let model: AppModel
    let query: String
    @State private var bookResults: [Audiobook] = []
    @State private var songs: LibraryBrowser
    @State private var albums: LibraryBrowser
    @State private var artists: LibraryBrowser
    init(model: AppModel, query: String) {
        self.model = model; self.query = query
        _songs = State(initialValue: LibraryBrowser(api: model.api))
        _albums = State(initialValue: LibraryBrowser(api: model.api, kind: "albums"))
        _artists = State(initialValue: LibraryBrowser(api: model.api, kind: "artists"))
    }
    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("Search your music", systemImage: "magnifyingglass", description: Text("Find songs, albums, and artists."))
            } else {
                Section("Songs") {
                    RefreshStatus(loading: songs.loading, updated: songs.updated, error: songs.error)
                    ForEach(songs.tracks.prefix(10)) { track in
                        SongRow(track: track, model: model) { Task { await model.playback.play(source: songSource, trackId: track.id) } }
                    }
                    NavigationLink("All matching songs") { BrowserScreen(model: model, title: "Songs", kind: "tracks", externalQuery: query) }
                }
                entitySection("Albums", browser: albums)
                entitySection("Artists", browser: artists)
                if !bookResults.isEmpty {
                    Section("Audiobooks") {
                        ForEach(bookResults) { book in
                            NavigationLink { AudiobookDetail(model:model, initial:book) } label: {
                                HStack(spacing:12) {
                                    RemoteCover(path:book.cover, title:book.title, artwork:model.artwork).frame(width:56, height:56).clipShape(RoundedRectangle(cornerRadius:8))
                                    VStack(alignment:.leading) { Text(book.title).font(.headline); Text(book.author).font(.subheadline).foregroundStyle(.secondary) }
                                }.frame(minHeight:60)
                            }
                        }
                    }
                }
                if !songs.loading && !albums.loading && !artists.loading && bookResults.isEmpty && songs.total + albums.total + artists.total == 0 && songs.error == nil && albums.error == nil && artists.error == nil {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try another name."))
                }
            }
        }.scrollContentBackground(.hidden).background(Color.black)
            .navigationTitle("Search").navigationBarTitleDisplayMode(.inline)
            .task(id: query) {
                songs.resetSearch(); albums.resetSearch(); artists.resetSearch(); bookResults = []
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                songs.sort = "relevance"; albums.sort = "relevance"; artists.sort = "relevance"
                async let s: Void = songs.load(query: query)
                async let a: Void = albums.load(query: query)
                async let r: Void = artists.load(query: query)
                async let b: [Audiobook] = searchBooks()
                _ = await (s, a, r)
                let books = await b
                if !Task.isCancelled { bookResults = books }
            }
    }
    private func searchBooks() async -> [Audiobook] {
        guard model.books.visible else { return [] }
        return (try? await model.api.audiobookLibrary(query:query).items) ?? []
    }
    private var songSource: LibrarySource {
        let options = ["q": query, "sort": "relevance"]
        let data = (try? JSONSerialization.data(withJSONObject: options, options: .sortedKeys)) ?? Data()
        return LibrarySource(kind: "catalog", id: String(decoding: data, as: UTF8.self))
    }
    private func entitySection(_ title: String, browser: LibraryBrowser) -> some View {
        Section(title) {
            RefreshStatus(loading: browser.loading, updated: browser.updated, error: browser.error)
            ForEach(browser.entries.prefix(5), id: \.identity) { item in
                NavigationLink { DetailScreen(model: model, entry: item) } label: { EntryRow(item: item, artwork: model.artwork) }
            }
            NavigationLink("All matching \(title.lowercased())") { BrowserScreen(model: model, title: title, kind: browser.kind, externalQuery: query) }
        }
    }
}

struct SearchScreen: View {
    let model: AppModel
    @State private var kind = "all"
    @State private var query: String
    init(model: AppModel, initialQuery: String = "") { self.model = model; _query = State(initialValue: initialQuery) }
    var body: some View {
        NavigationStack {
            Group {
                if kind == "all" { AllSearchResults(model: model, query: query) }
                else { BrowserScreen(model: model, title: kind == "tracks" ? "Songs" : kind.capitalized, kind: kind, externalQuery: query, isGlobalSearch: true).id(kind) }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search your music")
            .navigationTitle("Search").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { VoiceSearchButton(model: model) { query = $0 } } }
            .safeAreaInset(edge: .top) { SearchScopePicker(kind: $kind).padding().background(.bar) }
        }
        .onAppear { PlaybackDiagnostics.event("search-interface-appeared") }
        .onDisappear { PlaybackDiagnostics.event("search-interface-disappeared") }
    }
}

/// Pull to refresh for standalone scroll views, using the native scroll phases.
private struct ScrollPullRefresh: ViewModifier {
    var title = "Home"
    var identifier = "homePullRefresh"
    var event = "home-pull-refresh"
    let action: @MainActor () async -> Void
    @State private var gesture = PullRefreshGesture()
    @State private var refreshTask: Task<Void, Never>?
    @State private var generation = UUID()
    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Double.self) { geometry in
                Double(geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, offset in
                gesture.offsetChanged(offset)
            }
            .onScrollPhaseChange { _, newPhase in
                let phase: PullRefreshGesture.Phase
                switch newPhase {
                case .tracking: phase = .tracking
                case .interacting: phase = .dragging
                case .decelerating: phase = .settling
                case .idle: phase = .idle
                default: phase = .programmatic
                }
                guard gesture.phaseChanged(to:phase) else { return }
                let token = UUID(); generation = token
                PlaybackDiagnostics.event(event)
                refreshTask = Task { @MainActor in
                    await action()
                    guard generation == token, !Task.isCancelled else { return }
                    gesture.finish(); refreshTask = nil
                }
            }
            .overlay(alignment: .top) {
                if gesture.isRefreshing {
                    ProgressView().tint(.green).padding(.top, 8)
                        .accessibilityLabel("Refreshing " + title).accessibilityIdentifier(identifier).allowsHitTesting(false)
                } else if gesture.isArmed {
                    Image(systemName:"arrow.down").foregroundStyle(.green).padding(.top,8)
                        .accessibilityLabel("Release to refresh").allowsHitTesting(false)
                }
            }
            .onDisappear {
                generation = UUID(); refreshTask?.cancel(); refreshTask = nil; gesture.reset()
            }
    }
}

struct HomeScreen: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var cardWidth: CGFloat { sizeClass == .regular ? 210 : 165 }
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("On the record").font(.largeTitle.bold())
                        Spacer(minLength: 0)
                        if UIDevice.current.userInterfaceIdiom != .pad { IdentifySongIcon(model: model) }
                    }
                    if UIDevice.current.userInterfaceIdiom == .pad { IdentifySongButton(model: model) }
                    if UIDevice.current.userInterfaceIdiom != .pad {
                        HStack(spacing: 20) {
                            NavigationLink("Songs") { BrowserScreen(model: model, title: "Songs", kind: "tracks") }
                            NavigationLink("Albums") { BrowserScreen(model: model, title: "Albums", kind: "albums") }
                            NavigationLink("Artists") { BrowserScreen(model: model, title: "Artists", kind: "artists") }
                        }.frame(minHeight: 44)
                    }
                    if model.books.visible && !model.books.resumeBooks.isEmpty {
                        VStack(alignment:.leading, spacing:16) {
                            Text("Continue listening").font(.title2.bold())
                            ForEach(model.books.resumeBooks.prefix(4)) { book in
                                AudiobookContinueRow(model:model,initial:book)
                            }
                        }
                    }
                    if let overview = model.library.overview {
                        recentSongs(overview.recentTracks ?? [])
                        rail("Playlists", items: overview.items.filter { $0.section == "playlists" }, albums: false)
                        rail("Personal playlists", items: overview.items.filter { $0.section == "personal" }, albums: false)
                    }
                    RefreshStatus(loading: model.library.loading, updated: model.library.updated, error: model.library.error)
                    if model.library.error != nil {
                        Button("Retry") { Task { await model.refreshHome() } }.accessibilityIdentifier("retryHomeRefresh")
                    }
                }.padding(24)
            }.accessibilityIdentifier("homeContent").scrollBounceBehavior(.always)
                .background(Color.black).navigationTitle("").navigationBarTitleDisplayMode(.inline)
                .task { await model.library.refresh() }
                .onChange(of: scenePhase) { if scenePhase == .active { model.library.scheduleRefresh() } }
                .modifier(ScrollPullRefresh { await model.refreshHome() })
        }
    }
    private func recentSongs(_ tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Another spin").font(.title2.bold()); Spacer()
                NavigationLink("View all") { DetailScreen(model: model, entry: LibraryEntry(id: "played", kind: "recent", name: "Recently played")) }
                    .accessibilityIdentifier("recentlyPlayedAll")
            }
            if tracks.isEmpty { Text("Songs you listen to will appear here.").foregroundStyle(.secondary).font(.subheadline) }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(tracks.prefix(6)) { track in
                        Button { Task { await model.playback.play(track, in: tracks) } } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                RemoteCover(path: track.artwork ?? "/api/v1/artwork/\(track.id)", title: "", artwork: model.artwork)
                                    .frame(width: cardWidth, height: cardWidth).clipShape(RoundedRectangle(cornerRadius: 12))
                                Text(track.title).font(.headline).lineLimit(2)
                                    .foregroundStyle(model.playback.rowStatus(for: track.id) == nil ? Color.primary : Color.green)
                                Text(track.artist).foregroundStyle(.secondary).lineLimit(1)
                                if let status = model.playback.rowStatus(for: track.id) { TrackPlaybackLabel(status: status) }
                            }.frame(width: cardWidth, alignment: .leading)
                        }.buttonStyle(.plain).accessibilityLabel("Play recently played song \(track.title) by \(track.artist)")
                            .accessibilityIdentifier("homeRecentTrack-\(track.id)")
                            .accessibilityValue(model.playback.rowStatus(for: track.id)?.rawValue ?? "")
                    }
                }
            }
        }
    }
    private func rail(_ title: String, items: [LibraryEntry], albums: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).font(.title2.bold()); Spacer()
                if albums { NavigationLink("View all") { BrowserScreen(model: model, title: "Albums", kind: "albums") } }
                else { NavigationLink("View all") { PlaylistLibraryView(model: model) }.accessibilityIdentifier(title == "Personal playlists" ? "homePersonalPlaylistsAll" : "homePlaylistsAll") }
            }
            if items.isEmpty { Text(albums ? "Albums you listen to will appear here." : "Create a playlist to keep your favorite songs together.").foregroundStyle(.secondary).font(.subheadline) }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(Array(items.prefix(6)), id: \.identity) { item in
                        CollectionCard(model: model, item: item).frame(width: cardWidth)
                    }
                }
            }
        }
    }
}

struct OriginalAlbumView: View {
    let model: AppModel
    let track: Track
    @Environment(\.dismiss) private var dismiss
    @State private var result: OriginalAlbum?
    @State private var error: String?
    @State private var loading = false
    @State private var attempt = 0
    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView("Finding original album…") }
                if let error { Text(error); Button("Retry") { attempt += 1 }.disabled(loading) }
                if let result {
                    Section(result.album.title ?? result.album.name ?? "Original album") {
                        ForEach(Array(result.items.enumerated()), id: \.offset) { _, song in
                            Button {
                                if let id = song.localTrackId { Task { await model.playback.send("play", ids: [id]) } }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(song.title)
                                    Text(song.artist).font(.subheadline).foregroundStyle(.secondary)
                                    if song.localTrackId == nil { Text("Not in your library").font(.caption).foregroundStyle(.secondary) }
                                }
                            }.buttonStyle(.plain).disabled(song.localTrackId == nil)
                        }
                    }
                }
            }.navigationTitle("Original album").toolbar { Button("Done") { dismiss() } }
            .task(id: attempt) { await load() }
        }
    }
    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do { result = try await model.api.originalAlbum(trackId: track.id) }
        catch {
            guard !Task.isCancelled else { return }
            if case let APIError.rejected(_, _, message) = error {
                self.error = message
            } else {
                self.error = "The album service isn’t responding. Please try again; your music can keep playing."
            }
        }
    }
}
