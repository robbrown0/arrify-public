import SwiftUI
import ArrifyCore

/// Nested bookshelf navigation uses the same persistent search as the sidebar.
struct TabletAudiobookSearchPreference: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// iPad keeps navigation and search outside the scrolling content and keyboard layout.
struct TabletShell: View {
    let model: AppModel
    let expandPlayer: () -> Void
    @State private var destination = "Home"
    @State private var searchRoot = UUID()
    @State private var libraryRoot = UUID()
    @State private var songsRoot = UUID()
    @State private var query = ""
    @State private var searchKind = "all"
    @State private var creatingPlaylist = false
    @State private var showingNavigation = false
    @State private var audiobookSearchActive = false
    @FocusState private var searching: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        GeometryReader { geometry in
        let compact = geometry.size.width < 700 || dynamicTypeSize.isAccessibilitySize
        let navigationExpanded = dynamicTypeSize.isAccessibilitySize && showingNavigation
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !compact {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            if let icon = model.brandIcon { Image(uiImage: icon).resizable().scaledToFit().frame(width: 34, height: 34) }
                            else { Image("BrandLogo").resizable().scaledToFit().frame(width: 34, height: 34) }
                            Text("Arrify").font(.title2.bold())
                        }.padding(.vertical, 24)
                        navigation("Home", "house")
                        navigation("Browse", "square.grid.2x2")
                        navigation("Songs", "music.note")
                        navigation("Albums", "square.stack")
                        navigation("Artists", "music.mic")
                        HStack {
                            Text("YOUR LIBRARY").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Button { creatingPlaylist = true } label: { Image(systemName: "plus").frame(width: 44, height: 44) }.accessibilityLabel("Create playlist")
                        }.padding(.top, 24)
                        navigation("Library", "books.vertical")
                        navigation("Liked songs", "checkmark.circle.fill")
                        navigation("Playlists", "music.note.list")
                        navigation("Tagged songs", "shazam.logo")
                        navigation("Moods", "circle.lefthalf.filled")
                        if model.books.visible { navigation("Audiobooks", "book.closed") }
                        navigation("Channels", "antenna.radiowaves.left.and.right")
                        ForEach(model.library.overview?.items.filter { $0.section == "personal" } ?? [], id: \.identity) { item in
                            navigation(item.name, "music.note.list", key: item.identity)
                        }
                        navigation("Settings", "gearshape")
                    }.padding(.horizontal, 12)
                }.frame(width: 190).background(Color.white.opacity(0.025)).accessibilityIdentifier("tabletSidebar")
                }
                VStack(spacing: 0) {
                    Group {
                        if compact {
                            VStack(spacing: 12) {
                                HStack(spacing: 16) {
                                    navigationControl
                                    Spacer(minLength: 16)
                                    createControl(compact: true)
                                }
                                searchField
                            }
                        } else {
                            HStack(spacing: 16) {
                                searchField
                                createControl(compact: false)
                            }
                        }
                    }.padding(16)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("tabletSearchHeader")
                    if !navigationExpanded && ["Search", "Songs", "Albums", "Artists"].contains(destination) {
                        SearchScopePicker(kind: Binding(get: { searchKind }, set: { searchKind = $0; searchRoot = UUID(); destination = "Search" }))
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    ZStack {
                        content
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(navigationExpanded ? 0 : 1)
                            .allowsHitTesting(!navigationExpanded)
                            .accessibilityHidden(navigationExpanded)
                        if navigationExpanded {
                            // Keep the destination mounted while the temporary
                            // sidebar supplies a full-height, scrollable list.
                            List {
                                Section("Navigation") { navigationDestinations }
                            }
                            .listStyle(.sidebar)
                            .accessibilityIdentifier("tabletNavigationList")
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // Keep navigation/scroll content from intercepting taps in the sidebar.
                .contentShape(.interaction, Rectangle())
            }
            if !model.books.active && model.playback.downloadedSyncConflict {
                DownloadedPlaybackConflictView(playback: model.playback).padding(.horizontal, 16).padding(.top, 8)
            }
            if !model.books.active && model.playback.offersTakeover {
                PlaybackTakeoverBanner(playback: model.playback)
                    .padding(.horizontal, 16).padding(.top, 8)
            }
            if !model.books.active, let message = RemoteControlPolicy.supplementaryMessage(model.playback.message, needsTakeover: model.playback.needsTakeover) {
                HStack {
                    Text(message).font(.footnote)
                        .accessibilityIdentifier("playbackStatusMessage")
                    Spacer()
                    Button("Retry") { model.playback.retry() }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("retryPlayback")
                }.padding(.horizontal, 16)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if model.books.active { AudiobookMiniPlayer(model:model).padding(.horizontal,16).padding(.vertical,8) }
            else if model.playback.track != nil {
                TabletPlayerBar(playback: model.playback, expand: expandPlayer)
            } else {
                EmptyPlayerView { showingNavigation = false; searching = false; libraryRoot = UUID(); destination = "Library" }
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }.background(Color.black)
            .onPreferenceChange(TabletAudiobookSearchPreference.self) { audiobookSearchActive = $0 }
            .onChange(of: query) { if searching && !searchesAudiobooks { showingNavigation = false; destination = "Search" } }
            .onChange(of: searching) { PlaybackDiagnostics.record("search-focused=\(searching)"); if searching && !searchesAudiobooks { showingNavigation = false; destination = "Search" } }
            .sheet(isPresented: $creatingPlaylist) { CreatePlaylistView(model: model) }
        }
        #if DEBUG
        .frame(width: layoutWidthForTesting)
        #endif
    }
    private var searchesAudiobooks: Bool { destination == "Audiobooks" || audiobookSearchActive }
    private var activeSearch: Binding<String> {
        Binding(get: { searchesAudiobooks ? model.books.shelf.query : query },
                set: { if searchesAudiobooks { model.books.shelf.query = $0 } else { query = $0 } })
    }
    private var searchPrompt: String {
        if searchesAudiobooks { return "Search audiobooks" }
        return searchKind == "all" ? (model.books.visible ? "Search music and audiobooks" : "Search your music") : "Search \(searchKind == "tracks" ? "songs" : searchKind)"
    }
    private func beginSearch() {
        showingNavigation = false
        if !searchesAudiobooks { searchRoot = UUID(); destination = "Search" }
    }
    private var searchField: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            TextField(searchPrompt, text: activeSearch).focused($searching)
                .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("tabletSearch")
                .accessibilityLabel(searchesAudiobooks ? "Search books, authors and narrators" : searchPrompt)
                .simultaneousGesture(TapGesture().onEnded { beginSearch() })
                .onSubmit { beginSearch(); searching = false }
            if !activeSearch.wrappedValue.isEmpty {
                Button { activeSearch.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("Clear search")
            }
            VoiceSearchButton(model: model) { text in
                beginSearch(); searching = false; activeSearch.wrappedValue = text
            }
        }.padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
    @ViewBuilder private var navigationControl: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Button { searching = false; showingNavigation.toggle() } label: {
                Image(systemName: "sidebar.left").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(showingNavigation ? "Hide navigation" : "Navigation")
            .accessibilityValue(showingNavigation ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("tabletNavigationMenu")
        } else {
            Menu { navigationDestinations } label: {
                Image(systemName: "sidebar.left").frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel("Navigation").accessibilityIdentifier("tabletNavigationMenu")
        }
    }
    private func createControl(compact: Bool) -> some View {
        Button { creatingPlaylist = true } label: {
            Group {
                if compact { Image(systemName: "plus") }
                else { Label("Create", systemImage: "plus") }
            }.frame(minWidth: 44, minHeight: 44)
        }.accessibilityLabel("Create playlist").accessibilityIdentifier("tabletCreatePlaylist")
    }
    #if DEBUG
    /// Exercise the real compact header at Split View's minimum width in UI tests.
    private var layoutWidthForTesting: CGFloat? {
        let environment=ProcessInfo.processInfo.environment
        guard environment["ARRIFY_UI_TESTING"] == "1",
              let text=environment["ARRIFY_UI_TABLET_WIDTH"], let width=Double(text),
              (320...1600).contains(width) else { return nil }
        return CGFloat(width)
    }
    #endif
    @ViewBuilder private var navigationDestinations: some View {
        ForEach(["Home", "Browse", "Songs", "Albums", "Artists", "Library", "Liked songs", "Playlists", "Tagged songs", "Moods", "Channels", "Settings"], id: \.self) { title in
            navigation(title, "")
        }
        if model.books.visible { navigation("Audiobooks", "") }
        ForEach(model.library.overview?.items.filter { $0.section == "personal" } ?? [], id: \.identity) { item in
            navigation(item.name, "", key: item.identity)
        }
    }
    private func navigation(_ title: String, _ icon: String, key: String? = nil) -> some View {
        let value = key ?? title
        return Button {
            showingNavigation = false
            searching = false
            audiobookSearchActive = false
            if value == "Library" { libraryRoot = UUID() }
            if value == "Songs" { songsRoot = UUID() }
            searchKind = ["Songs": "tracks", "Albums": "albums", "Artists": "artists"][value] ?? "all"
            query = ""
            destination = value
        } label: {
            Label { Text(title) } icon: { if !icon.isEmpty { Image(systemName: icon) } }
                .font(.subheadline.weight(.medium)).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal, 10)
                .contentShape(Rectangle())
                .foregroundStyle(destination == value ? Color.green : Color.secondary)
                .background(destination == value ? Color.green.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }
    @ViewBuilder private var content: some View {
        switch destination {
        case "Home": HomeScreen(model: model)
        case "Browse": NavigationStack { BrowseScreen(model: model) }
        case "Library": LibraryHome(model: model).id(libraryRoot)
        case "Moods": MoodScreen(model: model)
        case "Settings": SettingsView(model: model)
        case "Search":
            NavigationStack {
                if searchKind == "all" { AllSearchResults(model: model, query: query) }
                else {
                    BrowserScreen(model: model, title: searchKind == "tracks" ? "Songs" : searchKind.capitalized, kind: searchKind, externalQuery: query).id(searchKind)
                }
            }.id(searchRoot)

        default:
            NavigationStack {
                switch destination {
                case "Liked songs": LikedSongsView(model: model)
                case "Songs": BrowserScreen(model: model, title: "Songs", kind: "tracks", externalQuery: query).id(songsRoot)
                case "Albums": BrowserScreen(model: model, title: "Albums", kind: "albums", externalQuery: query)
                case "Artists": BrowserScreen(model: model, title: "Artists", kind: "artists", externalQuery: query)
                case "Audiobooks": AudiobookShelf(model:model)
                case "Channels": CollectionScreen(model: model, section: "channels", title: "Channels")
                case "Playlists": PlaylistLibraryView(model: model)
                case "Tagged songs": TaggedSongsView(model: model)
                default:
                    if let item = model.library.overview?.items.first(where: { $0.identity == destination }) { DetailScreen(model: model, entry: item) }
                }
            }.id(destination)
        }
    }
}
