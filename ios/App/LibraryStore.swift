import SwiftUI
import ArrifyCore
import ImageIO
import CryptoKit

/// Retries only read operations. Mutations and rotating tokens retain their own replay rules.
@MainActor enum ReadRecovery {
    static func wait(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
    static func reason(_ error: Error) -> String {
        if let network = error as? URLError { return "network-\(network.code.rawValue)" }
        if case APIError.rejected(let status,_,_) = error { return "http-\(status)" }
        if case APIError.retryDeferred = error { return "cooldown" }
        if case APIError.invalidResponse = error { return "invalid-response" }
        if case APIError.signInRequired = error { return "authentication" }
        if case APIError.serverChanged = error { return "identity" }
        return "other"
    }
    static func delay(_ error: Error, attempt: Int) -> Double? {
        guard attempt < 3 else { return nil }
        if case APIError.retryDeferred(let until) = error {
            let delay = max(0.05, until.timeIntervalSinceNow)
            return delay <= 8 ? delay + 0.05 : nil
        }
        let transient: Bool
        if let network = error as? URLError {
            transient = [.notConnectedToInternet, .networkConnectionLost, .timedOut,
                         .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(network.code)
        } else if case APIError.rejected(let status, _, _) = error {
            transient = [500, 502, 503, 504].contains(status)
        } else if case APIError.invalidResponse = error { transient = true
        } else { transient = false }
        return transient ? [0.5, 1.5, 3.0][attempt] * Double.random(in: 0.8...1.2) : nil
    }
    static func load<Value: Sendable>(wait: @MainActor (Double) async throws -> Void,
                                      valid: @MainActor () -> Bool,
                                      operation: @MainActor () async throws -> Value) async throws -> Value {
        for attempt in 0..<4 {
            guard valid(), !Task.isCancelled else { throw CancellationError() }
            do { return try await operation() }
            catch {
                guard valid(), !Task.isCancelled else { throw CancellationError() }
                // A route change can replace an in-flight identity probe while the view stays active.
                if error is CancellationError, attempt < 3 { try await wait(0.05); continue }
                guard !RequestCancellation.matches(error) else { throw CancellationError() }
                guard let delay = delay(error, attempt: attempt) else { throw error }
                PlaybackDiagnostics.event("read-recovery-retry attempt=\(attempt + 1) reason=\(reason(error))")
                try await wait(delay)
            }
        }
        throw CancellationError()
    }
}

@MainActor @Observable final class LibraryStore {
    let api: APIClient
    var overview: LibraryOverview?
    var loading = false
    var error: String?
    var updated: Date?
    var needsRecovery = false
    private var generation = UUID()
    private let retryWait: @MainActor (Double) async throws -> Void
    init(api: APIClient, retryWait: @escaping @MainActor (Double) async throws -> Void = ReadRecovery.wait) {
        self.api = api; self.retryWait = retryWait
    }
    func refresh() async {
        let token = UUID(); generation = token; loading = true; error = nil
        defer { if generation == token { loading = false } }
        do {
            let result = try await ReadRecovery.load(wait: retryWait, valid: { self.generation == token }) { try await self.api.library() }
            guard generation == token, !Task.isCancelled else { return }
            overview = result; error = nil; updated = Date(); needsRecovery = false
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch {
            guard generation == token else { return }
            needsRecovery = ReadRecovery.delay(error, attempt: 0) != nil
            if case APIError.retryDeferred = error { needsRecovery = true }
            self.error = needsRecovery ? "Home couldn’t be updated. We’ll keep trying to reconnect." : error.localizedDescription
        }
    }
    func scheduleRefresh() {
        let token = generation
        Task { @MainActor [weak self] in
            guard let self, self.generation == token else { return }
            await self.refresh()
        }
    }
    func clear() { generation = UUID(); overview = nil; error = nil; updated = nil; loading = false; needsRecovery = false }
}

@MainActor @Observable final class LibraryBrowser {
    let api: APIClient
    let kind: String
    let source: LibrarySource?
    var tracks: [Track] = []
    var entries: [LibraryEntry] = []
    var item: LibraryEntry?
    var popularityPending = false
    var total = 0
    var nextOffset: Int?
    var previousOffset: Int?
    var startOffset = 0
    var sort = "title"
    var likedOnly = false
    var artist: String?
    var navigationRevision = 0
    var resumeFollowingRequest = 0
    struct TrackRow: Identifiable {
        let id: Int
        let track: Track
    }
    var trackRows: [TrackRow] { tracks.enumerated().map { TrackRow(id: startOffset + $0.offset, track: $0.element) } }
    var loading = false
    var error: String?
    var updated: Date?
    private var revision: String?
    var needsRecovery = false
    private let retryWait: @MainActor (Double) async throws -> Void
    private var failedRequest: (query: String, more: Bool, previous: Bool, around: Int?, letter: String?)?
    func retry() async {
        guard let request = failedRequest, !loading else { return }
        await load(query: request.query, more: request.more, previous: request.previous, around: request.around, letter: request.letter)
    }
    private var generation = UUID()
    init(api: APIClient, kind: String = "tracks", source: LibrarySource? = nil, retryWait: @escaping @MainActor (Double) async throws -> Void = ReadRecovery.wait) { self.api = api; self.kind = kind; self.source = source; self.retryWait = retryWait }
    func refreshPopularity(query: String = "") async {
        let token = generation
        for _ in 0..<4 {
            guard popularityPending, nextOffset == nil || tracks.count <= 50 else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard token == generation, !Task.isCancelled else { return }
            // Enrich existing rows without changing the selection or pagination.
            do {
                let values: [Track]
                let pending: Bool
                if let source {
                    let page = try await api.detail(source, offset: startOffset, revision: revision)
                    values = page.items; pending = page.popularityPending ?? false
                } else {
                    let page = try await api.catalog(query: query, offset: startOffset, revision: revision, sort: sort, liked: likedOnly)
                    values = page.items; pending = page.popularityPending ?? false
                }
                guard token == generation, !Task.isCancelled else { return }
                popularityPending = pending
                let byID = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                tracks = tracks.map { byID[$0.id] ?? $0 }
            } catch { return }
        }
    }
    func resetSearch() {
        generation = UUID(); tracks = []; entries = []; nextOffset = nil; previousOffset = nil; startOffset = 0
        revision = nil; updated = nil; error = nil; failedRequest = nil; loading = true; needsRecovery = false
    }
    func load(query: String = "", more: Bool = false, previous: Bool = false, around: Int? = nil, letter: String? = nil) async {
        if letter != nil { navigationRevision += 1 }
        if more && (loading || nextOffset == nil) { return }
        if previous && (loading || previousOffset == nil) { return }
        let token: UUID
        if more || previous { token = generation } else { token = UUID(); generation = token }
        loading = true; error = nil
        let started = ProcessInfo.processInfo.systemUptime
        PlaybackDiagnostics.event("library-load-start more=\(more)")
        defer {
            if generation == token { loading = false }
            PlaybackDiagnostics.event("library-load-finish ms=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) cancelled=\(Task.isCancelled)")
        }
        do {
            let offset = more ? nextOffset ?? 0 : previous ? previousOffset ?? 0 : 0
            let rev = more || previous ? revision : nil
            if let source {
                let page = try await ReadRecovery.load(wait:retryWait, valid:{ self.generation == token }) { try await self.api.detail(source, offset:offset, revision:rev, around:around) }
                guard token == generation, !Task.isCancelled else { return }
                tracks = more ? tracks + page.items : previous ? Array(page.items.prefix(max(0, startOffset - (page.offset ?? offset)))) + tracks : page.items
                if !more { startOffset = page.offset ?? offset; previousOffset = page.previousOffset }
                popularityPending = page.popularityPending ?? false
                item = page.item; total = page.total; revision = page.revision
                if !previous { nextOffset = page.nextOffset }
            } else if kind == "tracks" {
                let sort = sort, liked = likedOnly
                let page = try await ReadRecovery.load(wait:retryWait, valid:{ self.generation == token }) { try await self.api.catalog(query:query, offset:offset, revision:rev, sort:sort, liked:liked, around:around, letter:letter) }
                guard token == generation, !Task.isCancelled else { return }
                tracks = more ? tracks + page.items : previous ? Array(page.items.prefix(max(0, startOffset - (page.offset ?? offset)))) + tracks : page.items
                if !more { startOffset = page.offset ?? offset; previousOffset = page.previousOffset }
                popularityPending = page.popularityPending ?? false
                total = page.total ?? tracks.count; revision = page.revision
                if !previous { nextOffset = page.nextOffset }
            } else {
                let sort = sort, artist = artist
                let page = try await ReadRecovery.load(wait:retryWait, valid:{ self.generation == token }) { try await self.api.entities(kind:self.kind, query:query, offset:offset, revision:rev, sort:sort, artist:artist, letter:letter) }
                guard token == generation, !Task.isCancelled else { return }
                entries = more ? entries + page.items : previous ? Array(page.items.prefix(max(0, startOffset - (page.offset ?? offset)))) + entries : page.items
                if !more { startOffset = page.offset ?? offset; previousOffset = page.previousOffset }
                total = page.total; revision = page.revision
                if !previous { nextOffset = page.nextOffset }
            }
            error = nil; failedRequest = nil; updated = Date(); needsRecovery = false
        } catch where RequestCancellation.matches(error) || Task.isCancelled {} catch APIError.rejected(_, let code, _) where code == "catalog_changed" && (more || previous) {
            guard generation == token else { return }
            await load(query: query)
        } catch {
            if generation == token {
                failedRequest = (query, more, previous, around, letter)
                needsRecovery = ReadRecovery.delay(error, attempt:0) != nil
                if case APIError.retryDeferred = error { needsRecovery = true }
                self.error = needsRecovery ? "Reconnecting to your library…" : error.localizedDescription
                PlaybackDiagnostics.event("catalog-read-deferred reason=\(ReadRecovery.reason(error))")
            }
        }
    }
}

nonisolated enum ArtworkDecoder {
    static func image(_ data: Data, pixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0,
                [kCGImageSourceCreateThumbnailFromImageAlways: true,
                 kCGImageSourceThumbnailMaxPixelSize: pixels,
                 kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
    static func cacheData(_ image: UIImage) -> Data? {
        guard let alpha = image.cgImage?.alphaInfo else { return image.pngData() }
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast: return image.jpegData(compressionQuality: 0.85)
        default: return image.pngData()
        }
    }
}

@MainActor final class ArtworkStore: ObservableObject {
    @Published private(set) var placeholderImage: UIImage?
    private let api: APIClient
    private let disk: ArtworkDiskCache
    private let retryWait: @MainActor (Double) async throws -> Void
    private let cache = NSCache<NSString, UIImage>()
    private var pending: [String: Task<UIImage?, Never>] = [:]
    private var logoDownloads: [String: Task<Data?, Never>] = [:]
    private var cachedAt: [String: Date] = [:]
    private var fallbackPaths: [String: Date] = [:]
    private var branding: ServerBranding?
    private var generation = UUID()
    init(api: APIClient, disk: ArtworkDiskCache = ArtworkDiskCache(), retryWait: @escaping @MainActor (Double) async throws -> Void = ReadRecovery.wait) { self.api = api; self.disk = disk; self.retryWait = retryWait; cache.totalCostLimit = 24 * 1024 * 1024; cache.countLimit = 160 }
    private func logoData(_ path: String, scope: String?, token: UUID) async -> Data? {
        if let pending = logoDownloads[path] { return await pending.value }
        // Coalesce the file transfer across list/player sizes as well as songs.
        let task = Task<Data?, Never> { [api, disk, weak self] in
            if let scope, let data = await disk.read(scope: scope, path: path, maximumAge: nil),
               await Task.detached(priority: .utility, operation: { ArtworkDecoder.image(data, pixels: 2048) != nil }).value { return data }
            guard let data = try? await api.artwork(path: path),
                  await Task.detached(priority: .utility, operation: { ArtworkDecoder.image(data, pixels: 2048) != nil }).value else { return nil }
            if let scope, token == self?.generation, !Task.isCancelled { await disk.write(data, scope: scope, path: path) }
            return data
        }
        logoDownloads[path] = task
        let data = await task.value
        guard token == generation else { return nil }
        logoDownloads[path] = nil
        return data
    }
    private func restoreBranding(scope: String, token: UUID) async {
        guard branding == nil, let data = await disk.read(scope: scope, path: "/api/v1/branding", maximumAge: nil),
              let saved = try? JSONDecoder().decode(ServerBranding.self, from: data), saved.valid,
              branding == nil, token == generation else { return }
        branding = saved
    }
    /// Foreground checks fetch small version metadata. All missing covers use
    /// one versioned logo file, retained offline until that version changes.
    func refreshBranding() async -> (image: UIImage?, changed: Bool) {
        let token = generation
        let scope = await api.artworkCacheScope()
        if let scope { await restoreBranding(scope: scope, token: token) }
        let previous = branding?.revision
        if let current = try? await api.branding(), token == generation {
            branding = current
            if let scope, let data = try? JSONEncoder().encode(current) {
                await disk.write(data, scope: scope, path: "/api/v1/branding")
            }
        }
        guard token == generation, let branding else { return (nil, false) }
        let image = await self.image(branding.iconUrl, pixels: 384)
        guard token == generation else { return (nil, false) }
        if let image, placeholderImage !== image { placeholderImage = image }
        return (image, previous != nil && previous != branding.revision)
    }
    func cachedImage(_ path: String, pixels: Int = 384) -> UIImage? {
        if let date = fallbackPaths[path] {
            guard Date().timeIntervalSince(date) < 86400 else { fallbackPaths[path] = nil; return nil }
            if let branding { return cachedImage(branding.iconUrl, pixels: pixels) }
        }
        let path = "\(pixels):\(path)"
        guard let date = cachedAt[path], Date().timeIntervalSince(date) < 86400 else {
            cache.removeObject(forKey: path as NSString); cachedAt[path] = nil; return nil
        }
        return cache.object(forKey: path as NSString)
    }
    func image(_ path: String, pixels: Int = 384) async -> UIImage? {
        let key = "\(pixels):\(path)"
        if let image = cachedImage(path, pixels: pixels) { return image }
        if let task = pending[key] {
            let token = generation
            let image = await task.value
            return token == generation ? image : nil
        }
        let token = generation
        let task = Task<UIImage?, Never> { [api, disk, retryWait, weak self] in
            let scope = await api.artworkCacheScope()
            if let scope { await self?.restoreBranding(scope: scope, token: token) }
            let isLogo = URLComponents(string: path)?.path == "/api/v1/branding/icon"
            if isLogo {
                guard let data = await self?.logoData(path, scope: scope, token: token) else { return nil }
                return await Task.detached(priority: .utility) { ArtworkDecoder.image(data, pixels: pixels) }.value
            }
            if let scope, let data = await disk.read(scope: scope, path: path) {
                if let reference = try? JSONDecoder().decode(ArtworkBrandingReference.self, from: data), reference.branding.valid,
                   let self, token == self.generation {
                    self.fallbackPaths[path] = Date()
                    if self.branding == nil { self.branding = reference.branding }
                    return await self.image(self.branding!.iconUrl, pixels: pixels)
                }
                if let image = await Task.detached(priority: .utility, operation: { ArtworkDecoder.image(data, pixels: pixels) }).value { return image }
            }
            let requestedBranding = self?.branding
            var resource: ArtworkResource?
            for attempt in 0..<3 {
                guard token == self?.generation, !Task.isCancelled else { return nil }
                var delay = [0.4, 1.2, 0][attempt]
                do {
                    guard let value = try await api.artworkResource(path: path) else { return nil }
                    if case .deferred = value { resource = nil }
                    else { resource = value }
                }
                catch {
                    guard let retry = ReadRecovery.delay(error, attempt: attempt) else { return nil }
                    delay = max(delay, retry)
                }
                if resource != nil { break }
                guard attempt < 2 else { return nil }
                PlaybackDiagnostics.event("artwork-read-retry attempt=\(attempt + 1)")
                do { try await retryWait(delay) } catch { return nil }
            }
            guard let resource else { return nil }
            let data: Data
            switch resource {
            case .deferred: return nil
            case .branding(let value):
                guard let self, token == self.generation else { return nil }
                self.fallbackPaths[path] = Date()
                // A version check may have completed while this song request
                // was in flight. An older reference must not roll it back.
                if self.branding == requestedBranding { self.branding = value }
                let current = self.branding ?? value
                if let scope {
                    if let reference = try? JSONEncoder().encode(ArtworkBrandingReference(branding: value)) {
                        await disk.write(reference, scope: scope, path: path)
                    }
                    if let metadata = try? JSONEncoder().encode(current) {
                        await disk.write(metadata, scope: scope, path: "/api/v1/branding")
                    }
                }
                guard token == self.generation, !Task.isCancelled else { return nil }
                return await self.image(current.iconUrl, pixels: pixels)
            case .image(let bytes): self?.fallbackPaths[path] = nil; data = bytes
            }
            let image = await Task.detached(priority: .utility) { ArtworkDecoder.image(data, pixels: 2048) }.value
            if let scope, token == self?.generation, let image, let thumbnail = ArtworkDecoder.cacheData(image), !Task.isCancelled {
                await disk.write(thumbnail, scope: scope, path: path)
            }
            // Keep list thumbnails small in memory while retaining a player-sized disk cover.
            if pixels < 2048 {
                return await Task.detached(priority: .utility) { ArtworkDecoder.image(data, pixels: pixels) }.value
            }
            return image
        }
        pending[key] = task
        let image = await task.value
        guard token == generation else { return nil }
        pending[key] = nil
        if let image, fallbackPaths[path] == nil { cachedAt[key] = Date(); cache.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * 4)) }
        return image
    }
    func clearPersistentCache() async { clear(); await disk.clear() }
    func clear() { generation = UUID(); pending.values.forEach { $0.cancel() }; pending.removeAll(); logoDownloads.values.forEach { $0.cancel() }; logoDownloads.removeAll(); cachedAt.removeAll(); cache.removeAllObjects(); fallbackPaths.removeAll(); branding = nil; placeholderImage = nil }
}

/// Only requested thumbnails are retained. Library membership always comes from the server.
actor ArtworkDiskCache {
    private let root: URL
    private let limit = 100 * 1024 * 1024
    init(root: URL? = nil) {
        if root == nil {
            // v1 retained small thumbnails; v2 flattened alpha into JPEG.
            // Retire only artwork thumbnails, never downloaded audio or books.
            for version in [1, 2] {
                let legacy = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ArrifyArtwork-v\(version)", isDirectory: true)
                try? FileManager.default.removeItem(at: legacy)
            }
        }
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ArrifyArtwork-v3", isDirectory: true)
    }
    private func file(scope: String, path: String) -> URL {
        let key = SHA256.hash(data: Data((scope + "\n" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key)
    }
    func read(scope: String, path: String, maximumAge: TimeInterval? = 86400) -> Data? {
        let url = file(scope: scope, path: path)
        guard let values = try? url.resourceValues(forKeys: [.creationDateKey]),
              let created = values.creationDate, maximumAge == nil || Date().timeIntervalSince(created) < maximumAge!,
              let data = try? Data(contentsOf: url) else { try? FileManager.default.removeItem(at: url); return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }
    func write(_ data: Data, scope: String, path: String) {
        guard data.count <= limit else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = file(scope: scope, path: path)
        try? FileManager.default.removeItem(at: url)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let entries = files.compactMap { url -> (URL, Int, Date)? in
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var size = entries.reduce(0) { $0 + $1.1 }
        for entry in entries where size > limit { try? FileManager.default.removeItem(at: entry.0); size -= entry.1 }
    }
    func clear() { try? FileManager.default.removeItem(at: root) }
}
