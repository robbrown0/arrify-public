import Foundation
import CryptoKit
import ArrifyCore

/// Read-only catalog lookup. It owns no player, audio session, download worker
/// or AppModel, so entity suggestions cannot restore or start playback.
@MainActor final class SiriContentResolver {
    let api: APIClient
    let scope: String
    private let session: String
    private let store: (any CredentialStore)?
    private let downloadsRoot: URL
    private(set) var localCollections: [MusicDownloadCollection] = []
    private var localReferences: [SiriContentReference] = []
    private var loadedLocal = false

    init(api: APIClient, store: (any CredentialStore)? = nil,
         downloadsRoot: URL = URL.applicationSupportDirectory.appending(path: "MusicDownloads")) async throws {
        guard try await api.restore() != nil, let value = await api.musicCacheScope() else { throw SiriPlaybackError.signIn }
        self.api = api; self.store = store; self.scope = Self.digest(value)
        self.session = try await api.sessionScope(); self.downloadsRoot = downloadsRoot
        try await validateSession()
    }
    static func live() async throws -> SiriContentResolver {
        let store = KeychainStore()
        return try await SiriContentResolver(api: APIClient(store: store), store: store)
    }
    static func digest(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
    func validateSession() async throws {
        try Task.checkCancellation()
        guard (try await api.sessionScope()) == session else { throw CancellationError() }
        if let store {
            guard let credential = try await store.load(), credential.serverId + ":" + credential.tokens.sessionId == session else { throw CancellationError() }
        }
    }
    private func kind(_ entry: LibraryEntry) -> SiriContentKind? {
        switch entry.kind {
        case "albums": .album
        case "artists": .artist
        case "playlists": .playlist
        case "collections": .collection
        case "channels": .channel
        default: nil
        }
    }
    private func reference(_ entry: LibraryEntry) -> SiriContentReference? {
        guard let kind = kind(entry) else { return nil }
        return SiriContentReference(scope: scope, kind: kind, contentId: entry.id,
            title: String(entry.name.prefix(200)), subtitle: String(entry.subtitle.prefix(200)))
    }
    private func reference(_ song: Track) -> SiriContentReference? {
        SiriContentReference(scope: scope, kind: .song, contentId: String(song.id),
            title: String(song.title.prefix(200)), subtitle: String(song.artist.prefix(200)))
    }
    private func reference(_ book: Audiobook) -> SiriContentReference? {
        SiriContentReference(scope: scope, kind: .audiobook, contentId: book.id,
            title: String(book.title.prefix(200)), subtitle: String(book.author.prefix(200)))
    }
    private func loadLocal() async {
        guard !loadedLocal else { return }; loadedLocal = true
        let root = downloadsRoot.appending(path: scope)
        let files = MusicDownloadFiles(root: root, authority: MusicDownloadAuthority())
        if let loaded = try? await files.load(prepare: false) {
            localCollections = loaded.collections
            var songs: [Int: Track] = [:]
            for collection in loaded.collections.sorted(by: { $0.savedAt > $1.savedAt }) {
                let ready = collection.songs.filter { loaded.receipts[$0.key] != nil }
                for song in ready where songs[song.id] == nil { songs[song.id] = song.track }
                if ready.count == collection.songs.count, let item = reference(collection.item) { localReferences.append(item) }
            }
            localReferences += songs.values.compactMap(reference)
        }
        // Existing full-book records are scoped to the native session family.
        // Read metadata only; playback later verifies the selected edition/file.
        let booksRoot = URL.applicationSupportDirectory.appending(path: "Audiobooks/" + Self.digest(session))
        let records = (try? FileManager.default.contentsOfDirectory(at: booksRoot, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for file in records.prefix(256) where file.pathExtension == "json" {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024,
                  let bytes = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(AudiobookDownloads.Record.self, from: bytes),
                  file.deletingPathExtension().lastPathComponent == record.book.id, let item = reference(record.book) else { continue }
            localReferences.append(item)
        }
    }
    private func read(_ operation: @MainActor @Sendable () async throws -> [SiriContentReference]) async -> Result<[SiriContentReference], Error> {
        do { return .success(try await operation()) } catch { return .failure(error) }
    }
    func matching(_ input: String) async throws -> [SiriContentReference] {
        try await validateSession(); await loadLocal()
        let search = SiriContentSearch(input), query = search.serverQuery
        let local = search.rank(query.count < 2 ? Array(localReferences.prefix(64)) : localReferences)
        let fold: (String) -> String = { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) }
        if !query.isEmpty, local.contains(where: { fold($0.title) == fold(search.text) }) {
            try await validateSession(); return local
        }
        async let songs = read { query.count < 2 || (search.kind != nil && search.kind != .song) ? [] : try await self.api.catalog(query: query).items.compactMap(self.reference) }
        async let albums = read { query.count < 2 || (search.kind != nil && search.kind != .album) ? [] : try await self.api.entities(kind: "albums", query: query).items.compactMap(self.reference) }
        async let artists = read { query.count < 2 || (search.kind != nil && search.kind != .artist) ? [] : try await self.api.entities(kind: "artists", query: query).items.compactMap(self.reference) }
        async let library = read { try await self.api.library().items.compactMap(self.reference) }
        async let books = read { query.count < 2 || (search.kind != nil && search.kind != .audiobook) ? [] : try await self.api.audiobookLibrary(query: query).items.compactMap(self.reference) }
        let results = await [songs, albums, artists, library, books]
        var candidates: [SiriContentReference] = []
        for result in results {
            switch result {
            case .success(let entries): candidates += entries
            case .failure(let error):
                if Self.accessDenied(error) { throw error }
                if RequestCancellation.matches(error) { throw error }
            }
        }
        try await validateSession()
        return search.rank(candidates + local)
    }
    func resolve(_ identifier: String) async throws -> SiriContentReference? {
        try await validateSession()
        guard let stored = SiriContentReference(identifier: identifier, expectedScope: scope) else { return nil }
        await loadLocal()
        if let local = localReferences.first(where: { $0.kind == stored.kind && $0.contentId == stored.contentId }) {
            try await validateSession(); return local
        }
        let fresh: SiriContentReference?
        do {
            if stored.kind == .song, let id = Int(stored.contentId) { fresh = reference(try await api.track(id)) }
            else if stored.kind == .audiobook { fresh = reference(try await api.audiobook(stored.contentId)) }
            else if let source = stored.source { fresh = reference(try await api.detail(source).item) }
            else { fresh = nil }
        } catch {
            if Self.accessDenied(error) || RequestCancellation.matches(error) { throw error }
            fresh = localReferences.first { $0.id == identifier }
        }
        try await validateSession()
        return fresh?.id == identifier ? fresh : nil
    }
    private static func accessDenied(_ error: Error) -> Bool {
        if case APIError.signInRequired = error { return true }
        if case APIError.rejected(let status, _, _) = error { return [401, 403].contains(status) }
        return false
    }
}
