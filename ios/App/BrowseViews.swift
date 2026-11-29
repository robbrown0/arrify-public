import SwiftUI
import ArrifyCore

private struct BrowseCategoryDestination: Identifiable, Hashable {
    let id: String
    let title: String
    let decade: Bool
}

struct BrowseScreen: View {
    let model: AppModel
    @State private var overview: BrowseOverview?
    @State private var error: String?
    @State private var section = "All"
    @State private var categoryDestination: BrowseCategoryDestination?
    @State private var chartGenre = "overall"
    @State private var chart: BrowseChart?
    @State private var chartError: String?
    @State private var chartGeneration = UUID()
    @State private var loadedChartKey: String?
    private var chartRequestKey: String { section + ":" + chartGenre }
    var body: some View {
        List {
            Group {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(["All", "What’s New", "What’s Hot", "Decades", "Genres"], id: \.self) { name in
                        Button(name) { section = name }.buttonStyle(.bordered).tint(section == name ? .green : .gray)
                    } }
                }
                if let error { Text(error).foregroundStyle(.orange); Button("Retry") { Task { await load() } } }
                if let overview {
                    if overview.indexing { Text("Organizing your library in the background. Refresh to see new categories.").font(.footnote).foregroundStyle(.secondary) }
                    if section == "What’s New" {
                        BrowseChartView(model: model, genres: overview.genres, recent: true, genre: $chartGenre, chart: chart, error: chartError)
                    } else if section == "What’s Hot" {
                        BrowseChartView(model: model, genres: overview.genres, recent: false, genre: $chartGenre, chart: chart, error: chartError)
                    } else {
                        if section == "All" {
                            Text("Discover").font(.title2.bold())
                            Button { section = "What’s New" } label: { discovery("What’s New", "Recent releases in the charts · past 90 days", "sparkles") }
                            Button { section = "What’s Hot" } label: { discovery("What’s Hot", "U.S. Top 40 and genre rankings · refreshed daily", "flame") }
                        }
                        if section != "Genres" { categories("Decades", overview.decades, decade: true) }
                        if section != "Decades" { categories("Genres", overview.genres, decade: false) }
                    }
                } else if error == nil { ProgressView("Loading Browse…") }
            }.listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
        }.listStyle(.plain).buttonStyle(.borderless).scrollContentBackground(.hidden)
            .navigationTitle("Browse").refreshable { await load(); await loadChart() }
            .task { await load() }
            .task(id: chartRequestKey) { await loadChart() }
            .navigationDestination(item: $categoryDestination) { destination in
                BrowseCategoryView(model: model, title: destination.title,
                    initial: BrowseFilters(genre: destination.decade ? "" : destination.id,
                                           decade: destination.decade ? destination.id : ""))
                    .id(destination)
            }
    }
    private func loadChart() async {
        let token = UUID(); chartGeneration = token
        guard section == "What’s New" || section == "What’s Hot" else { chart = nil; chartError = nil; return }
        let recent = section == "What’s New"
        let key = chartRequestKey
        if loadedChartKey != key { chart = nil }
        chartError = nil
        do {
            let result = try await model.api.browseChart(genre: chartGenre, recent: recent)
            guard chartGeneration == token, !Task.isCancelled else { return }
            chart = result; loadedChartKey = key
        } catch where RequestCancellation.matches(error) {} catch {
            if chartGeneration == token { chartError = error.localizedDescription }
        }
    }
    private func discovery(_ name: String, _ description: String, _ icon: String) -> some View {
        HStack { Image(systemName: icon).font(.title); VStack(alignment: .leading) { Text(name).font(.headline); Text(description).font(.subheadline).foregroundStyle(.secondary) }; Spacer(); Image(systemName: "chevron.right") }
            .padding().frame(maxWidth: .infinity, alignment: .leading).background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }
    private func categories(_ title: String, _ values: [BrowseCategory], decade: Bool) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.title2.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12)], spacing: 12) {
                ForEach(Array(values.enumerated()), id: \.element.id) { index, item in
                    Button { categoryDestination = BrowseCategoryDestination(id: item.id, title: item.name, decade: decade) } label: {
                        VStack(alignment: .leading, spacing: 12) { Text(item.name).font(.headline); Text("\(item.count) songs").font(.subheadline); Spacer(); Image(systemName: decade ? "clock" : "music.note").font(.title) }
                            .frame(maxWidth: .infinity, minHeight: 110, alignment: .leading).padding()
                            .background([Color.teal, .purple, .blue, .orange, .pink, .indigo][index % 6].opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    private func load() async {
        do { let result = try await model.api.browse(); guard !Task.isCancelled else { return }; overview = result; error = nil }
        catch where RequestCancellation.matches(error) {} catch { self.error = error.localizedDescription }
    }
}

struct BrowseCategoryView: View {
    let model: AppModel
    let title: String
    @State private var filters: BrowseFilters
    @State private var page: BrowsePage?
    @State private var loading = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var viewport = CGRect.zero
    @State private var failedMore = false
    @State private var loadedFilters: BrowseFilters?
    init(model: AppModel, title: String, initial: BrowseFilters) { self.model = model; self.title = title; _filters = State(initialValue: initial) }
    var body: some View {
        List {
            if !filters.decade.isEmpty {
                Picker("Genre", selection: $filters.genre) { Text("All genres").tag(""); ForEach(page?.genreCounts ?? []) { Text($0.name).tag($0.id) } }
            }
            Picker("Content type", selection: $filters.kind) {
                Text("Essentials").tag("hits"); Text("Songs").tag("songs"); Text("Albums").tag("albums"); Text("Artists").tag("artists")
            }.pickerStyle(.segmented)
            if let page {
                Text("\(page.total) \(filters.kind == "albums" ? "albums" : filters.kind == "artists" ? "artists" : "songs")").font(.subheadline).foregroundStyle(.secondary)
                if filters.kind == "hits" { Text("Up to 200 familiar recordings, selected using curated appearances and available listen counts. This is not a historical chart.").font(.footnote).foregroundStyle(.secondary) }
                if let tracks = page.tracks, !tracks.isEmpty {
                    HStack { Button("Play", systemImage: "play.fill") { play() }; Spacer(); Button("Shuffle", systemImage: "shuffle") { play(shuffle: true) } }
                    ForEach(tracks) { track in SongRow(track: track, model: model) { play(track: track.id) } }
                } else if let items = page.items, !items.isEmpty {
                    ForEach(items) { item in NavigationLink { DetailScreen(model: model, entry: item.libraryEntry(kind: filters.kind)) } label: {
                        HStack { RemoteCover(path: item.artwork, title: "", artwork: model.artwork).frame(width: 54, height: 54); VStack(alignment: .leading) { Text(item.name); Text(item.artist ?? "").font(.subheadline).foregroundStyle(.secondary) } }
                    } }
                } else { ContentUnavailableView("No matching music yet", systemImage: "music.note", description: Text(page.indexing ? "Your library is still being organized. Refresh shortly." : "Try Songs or another category.")) }
                if error == nil, page.nextOffset < page.total {
                    AutomaticCatalogPage(offset: page.nextOffset, loading: loading, viewport: viewport) {
                        await load(more: true)
                    }.id(page.nextOffset)
                }
            }
            if let error { Text(error).foregroundStyle(.orange); Button("Retry") { Task { await load(more: failedMore) } }.disabled(loading) }
            if loading { ProgressView() }
        }.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewport = $0 }
            .navigationTitle(title).task(id: filters) {
                if loadedFilters == filters, page != nil { return }
                await load()
            }.refreshable { await load() }
    }
    private func play(track: Int? = nil, shuffle: Bool = false) { let source = filters.source; Task { await model.playback.send("play", source: source, trackId: track, shuffle: shuffle) } }
    private func load(more: Bool = false) async {
        if more && loading { return }
        let token = UUID(); generation = token; loading = true
        let previous = more ? page : nil
        if !more { page = nil }
        defer { if generation == token { loading = false } }
        do {
            var result = try await ReadRecovery.load(wait: ReadRecovery.wait, valid: { generation == token }) { try await model.api.browsePage(filters, offset: previous?.nextOffset ?? 0) }
            guard generation == token, !Task.isCancelled else { return }
            if let previous {
                guard result.nextOffset > previous.nextOffset || result.nextOffset >= result.total else { throw APIError.invalidResponse }
                if let tracks = result.tracks { let seen = Set((previous.tracks ?? []).map(\.id)); result.tracks = (previous.tracks ?? []) + tracks.filter { !seen.contains($0.id) } }
                if let items = result.items { let seen = Set((previous.items ?? []).map(\.id)); result.items = (previous.items ?? []) + items.filter { !seen.contains($0.id) } }
            }
            page = result; error = nil; failedMore = false; loadedFilters = filters
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch { if generation == token { failedMore = more; self.error = error.localizedDescription } }
    }
}

struct BrowseChartView: View {
    let model: AppModel
    let genres: [BrowseCategory]
    let recent: Bool
    @Binding var genre: String
    let chart: BrowseChart?
    let error: String?
    var body: some View {
        Group {
            Text(recent ? "What’s New" : "What’s Hot — Top 40").font(.title2.bold())
            Picker("Chart genre", selection: $genre) { Text("All genres · U.S.").tag("overall"); ForEach(genres.filter { $0.id != "other" }) { Text($0.name).tag($0.id) } }
                .pickerStyle(.menu).labelsHidden()
            if let error { Text(error).foregroundStyle(.orange) }
            if let chart {
                DisclosureGroup("Chart info") {
                    Text(chart.source ?? "Chart snapshot is being prepared.")
                    if let fetched = chart.fetched { Text("Updated \(Date(timeIntervalSince1970: fetched).formatted())") }
                    Text(recent ? "Songs released in the past 90 days appearing in these rankings, in chart order. Not a complete new-release catalog." : "U.S. rankings refreshed daily. Includes releases from any year.")
                    Text("Play songs in your library, or request their official album.")
                }.font(.footnote).foregroundStyle(.secondary)
                if chart.pending { ContentUnavailableView("Charts are being prepared", systemImage: "chart.bar", description: Text("Browse your library, then refresh the chart shortly.")) }
                else {
                    if chart.stale { Text("Showing the last available chart while updates retry.").font(.footnote) }
                    let ids = chart.items.compactMap { $0.track?.id }
                    if !ids.isEmpty { HStack { Button("Play available songs") { Task { await model.playback.send("play", ids: ids) } }; Spacer(); Button("Shuffle", systemImage: "shuffle") { Task { await model.playback.send("play", ids: ids.shuffled()) } } } }
                    ForEach(Array(chart.items.enumerated()), id: \.element.id) { index, item in
                        HStack(alignment: .top) {
                            Text("\(recent ? index + 1 : item.rank)").font(.caption).foregroundStyle(.secondary).frame(width: 28)
                            VStack(alignment: .leading) {
                                if let track = item.track { SongRow(track: track, model: model) { Task { await model.playback.send("play", ids: ids, trackId: track.id) } } }
                                else { BrowseRequestRow(model: model, entry: item, genre: genre) }
                                if recent { Text("Chart #\(item.rank)").font(.caption).foregroundStyle(.secondary) }
                            }
                        }.padding(.vertical, 4)
                            .overlay(alignment: .bottom) { Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 0.5).offset(y: 8) }
                    }
                    if chart.items.isEmpty { Text("No recent releases in this chart. Try another genre or the full Top 40.").foregroundStyle(.secondary) }
                }
            } else if error == nil { ProgressView("Loading chart…") }
        }
    }
}

private struct BrowseRequestRow: View {
    let model: AppModel
    let entry: BrowseChart.Entry
    let genre: String
    @State private var busy = false
    @State private var submitted = false
    @State private var message: String?
    var body: some View {
        VStack(alignment: .leading) {
            HStack { VStack(alignment: .leading) { Text(entry.title); Text(entry.artist).font(.subheadline).foregroundStyle(.secondary) }; Spacer()
                Button(submitted || entry.requested ? "Requested" : busy ? "Requesting…" : "Request") {
                    busy = true
                    Task {
                        do { let result = try await model.api.requestChartSong(genre: genre, entry: entry.requestKey); submitted = true; message = result.available == true ? "Already available in your library. Refresh the chart." : "Album requested." }
                        catch { message = error.localizedDescription }
                        busy = false
                    }
                }.disabled(busy || submitted || entry.requested)
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
