import XCTest
import ArrifyCore
import Network
@testable import Arrify

final class CatalogRecoveryTests: XCTestCase {
    @MainActor private func client(_ transport: RecoveryTransport) async throws -> APIClient {
        let api = APIClient(transport:transport, store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        return api
    }
    @MainActor func testEveryCatalogKindRecoversBeforeShowingAnError() async throws {
        for kind in ["tracks","albums","artists"] {
            let transport = RecoveryTransport(); await transport.fail(1)
            let browser = LibraryBrowser(api:try await client(transport), kind:kind, retryWait:{ _ in })
            await browser.load()
            XCTAssertNil(browser.error); XCTAssertFalse(browser.needsRecovery)
            XCTAssertEqual(kind == "tracks" ? browser.tracks.count : browser.entries.count,1)
            let calls = await transport.reads; XCTAssertEqual(calls,2)
        }
    }
    @MainActor func testFailedCatalogRefreshKeepsRowsAndRecoversWithoutResettingThePage() async throws {
        let transport = RecoveryTransport(), api = try await client(transport)
        let browser = LibraryBrowser(api:api, retryWait:{ _ in })
        await browser.load(); await transport.fail(4)
        await browser.load(more:true)
        XCTAssertEqual(browser.tracks.map(\.id),[1]); XCTAssertTrue(browser.needsRecovery)
        await browser.retry()
        XCTAssertEqual(browser.tracks.map(\.id),[1,2]); XCTAssertFalse(browser.needsRecovery)
        let offsets = await transport.offsets; XCTAssertEqual(offsets,[0,1,1,1,1,1])
    }
    @MainActor func testShelfDoesNotBecomeEmptyOnTimeoutAndRetainsLastSuccessfulBooks() async throws {
        let transport = RecoveryTransport(), api = try await client(transport)
        let shelf = AudiobookShelfStore(api:api,wait:{ _ in })
        XCTAssertFalse(shelf.hasLoaded)
        await transport.fail(4); await shelf.load()
        XCTAssertFalse(shelf.hasLoaded); XCTAssertTrue(shelf.needsRecovery)
        await shelf.reconnect()
        XCTAssertTrue(shelf.hasLoaded); XCTAssertEqual(shelf.items.map(\.id),["book-one"])
        XCTAssertNil(shelf.message)
        await transport.fail(4); await shelf.load()
        XCTAssertEqual(shelf.items.map(\.id),["book-one"]); XCTAssertTrue(shelf.hasLoaded)
        XCTAssertTrue(shelf.needsRecovery)
        await shelf.reconnect(); XCTAssertFalse(shelf.needsRecovery); XCTAssertNil(shelf.message)
    }
    @MainActor func testOnlySuccessfulEmptyShelfResponsesShowAnEmptyLibrary() async throws {
        let transport = RecoveryTransport(), api = try await client(transport)
        let shelf = AudiobookShelfStore(api:api,wait:{ _ in })
        await transport.emptyShelf(); await shelf.load()
        XCTAssertTrue(shelf.hasLoaded); XCTAssertTrue(shelf.items.isEmpty)
        XCTAssertFalse(shelf.needsRecovery); XCTAssertNil(shelf.message)
    }
    @MainActor func testLateShelfResponseCannotRestoreBooksAfterAccountClear() async throws {
        let transport = RecoveryTransport(), api = try await client(transport)
        let shelf = AudiobookShelfStore(api:api,wait:{ _ in })
        await transport.hold()
        let request = Task { await shelf.load() }
        for _ in 0..<100 {
            if await transport.waiting { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        let waiting = await transport.waiting; XCTAssertTrue(waiting)
        shelf.clear(); await transport.release(); await request.value
        XCTAssertFalse(shelf.hasLoaded); XCTAssertTrue(shelf.items.isEmpty); XCTAssertFalse(shelf.loading)
    }
    @MainActor func testReopenedShelfRetriesAnInterruptedFirstLoad() async throws {
        let transport = RecoveryTransport(), api = try await client(transport)
        let shelf = AudiobookShelfStore(api:api,wait:{ _ in })
        await transport.hold()
        let old = Task { await shelf.load() }
        for _ in 0..<100 {
            if await transport.waiting { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        old.cancel()
        let reopened = Task { await shelf.load() }
        await transport.release(); await old.value; await reopened.value
        XCTAssertTrue(shelf.hasLoaded); XCTAssertEqual(shelf.items.map(\.id),["book-one"])
        XCTAssertFalse(shelf.loading); XCTAssertNil(shelf.message)
    }
    func testBlockedArtworkConnectionsDoNotQueueCatalogRequests() async throws {
        let fixture = try ArtworkConnectionFixture()
        defer { fixture.stop() }
        for _ in 0..<500 where fixture.port == nil { try await Task.sleep(for:.milliseconds(10)) }
        let port = try XCTUnwrap(fixture.port)
        let transport = SessionTransport()
        let images = (0..<6).map { index in Task { try? await transport.send(URLRequest(url:URL(string:"http://127.0.0.1:\(port)/api/v1/artwork/\(index)")!)) } }
        defer { images.forEach { $0.cancel() } }
        for _ in 0..<500 where fixture.imageCount < 3 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(fixture.imageCount,3)
        try await Task.sleep(for:.milliseconds(200))
        var request = URLRequest(url:URL(string:"http://127.0.0.1:\(port)/api/v1/native/catalog")!)
        request.timeoutInterval = 2
        let started = Date()
        let response = try await transport.send(request)
        XCTAssertEqual(response.status,200)
        XCTAssertLessThan(Date().timeIntervalSince(started),1.5,"Images must not hold up interactive catalog reads")
    }
}

private actor RecoveryTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var failures = 0, empty = false, held = false
    private var continuation: CheckedContinuation<Void,Never>?
    private(set) var reads = 0
    private(set) var offsets: [Int] = []
    var waiting: Bool { continuation != nil }
    func fail(_ count: Int) { failures = count }
    func emptyShelf() { empty = true }
    func hold() { held = true }
    func release() { held = false; continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        guard path.hasSuffix("/catalog") || path == "/api/v1/audiobooks/library" else { return try await fallback.send(request) }
        let query = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems ?? []
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        let offset = Int(value("offset") ?? "0") ?? 0
        reads += 1; offsets.append(offset)
        if held { await withCheckedContinuation { continuation = $0 } }
        if failures > 0 { failures -= 1; throw URLError(.timedOut) }
        let object: [String:Any]
        if path.hasSuffix("/catalog") {
            let kind = value("kind") ?? "tracks"
            let row: [String:Any] = kind == "tracks" ? ["id":offset+1,"title":"Song","artist":"Artist","album":"Album"] : ["id":String(offset+1),"kind":kind,"name":"Album","subtitle":"Artist","section":"","track_count":1]
            object = ["items":[row],"total":2,"offset":offset,"revision":"fixture","next_offset":offset == 0 ? 1 as Any : NSNull()]
        } else {
            let book: [String:Any] = ["id":"book-one","library_id":"books","title":"Story","author":"Author","narrator":"Reader","series":"","description":"","cover":"/api/v1/audiobooks/cover/book-one","duration":120,"source_revision":"fixture"]
            object = ["libraries":[["id":"books","name":"Books"]],"library_id":"books","items":empty ? [] : [book],"total":empty ? 0 : 1,"next_page":NSNull()]
        }
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:object))
    }
}

private final class ArtworkConnectionFixture: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label:"artwork-stall-test")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var count = 0
    private var readyPort: UInt16?
    var port: UInt16? { lock.lock(); defer { lock.unlock() }; return readyPort }
    var imageCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    init() throws {
        listener = try NWListener(using:.tcp,on:.any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state,
                  let port = self.listener.port?.rawValue, port != 0 else { return }
            self.lock.lock(); self.readyPort = port; self.lock.unlock()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.lock(); self.connections.append(connection); self.lock.unlock()
            connection.start(queue:self.queue)
            self.read(connection)
        }
        listener.start(queue:queue)
    }
    private func read(_ connection: NWConnection, bytes: Data = Data()) {
        connection.receive(minimumIncompleteLength:1,maximumLength:8192) { [weak self] data,_,done,error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let bytes = bytes + data
            guard bytes.count <= 8192 else { connection.cancel(); return }
            let request = String(decoding:bytes,as:UTF8.self)
            guard request.contains("\r\n\r\n") else { if !done { self.read(connection,bytes:bytes) }; return }
            if request.contains("/api/v1/artwork/") {
                self.lock.lock(); self.count += 1; self.lock.unlock(); return
            }
            connection.send(content:Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8), completion:.contentProcessed { _ in connection.cancel() })
        }
    }
    func stop() { listener.cancel(); lock.lock(); let all = connections; lock.unlock(); all.forEach { $0.cancel() } }
}


final class CatalogScrollTests: XCTestCase {
    @MainActor func testQueueRefreshRetainsTheLoadedExtentAndDuplicateOccurrences() async throws {
        let transport = LongQueueTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let window = try await QueueWindow.load(api: api, offset: 0, revision: nil, retaining: 250, wait: { _ in }, valid: { true })
        XCTAssertEqual(window.items.map(\.index), Array(0..<300))
        XCTAssertEqual(window.items.map { $0.track.id }, (0..<300).map { $0 % 12 + 1 })
        XCTAssertEqual(window.page.nextOffset, 300)
        let offsets = await transport.offsets
        XCTAssertEqual(offsets, [0,100,200], "Refreshing must retain loaded pages without draining the rest of the queue")
        let next = try await QueueWindow.load(api: api, offset: 300, revision: window.page.revision, retaining: 0, wait: { _ in }, valid: { true })
        XCTAssertEqual(next.items.map(\.index), Array(300..<350)); XCTAssertNil(next.page.nextOffset)
    }
    @MainActor func testLargePlaylistRebasesWithoutLosingRepeatedSongOccurrences() async throws {
        let transport = ChangingDetailTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let browser = LibraryBrowser(api: api, source: LibrarySource(kind: "playlists", id: "42"), retryWait: { _ in })
        await browser.load(); await browser.load(more: true)
        let before = browser.trackRows.map(\.id), tracks = browser.tracks.map(\.id)
        XCTAssertEqual(tracks.count, 100); XCTAssertLessThan(Set(tracks).count, 100)
        await transport.change()
        await browser.load(more: true)
        XCTAssertNil(browser.error)
        XCTAssertEqual(Array(browser.tracks.prefix(100)).map(\.id), tracks)
        XCTAssertEqual(Array(browser.trackRows.prefix(100)).map(\.id), before)
        while browser.nextOffset != nil, browser.error == nil { await browser.load(more: true) }
        XCTAssertEqual(browser.tracks.map(\.id), (0..<180).map { $0 % 12 + 1 })
        XCTAssertEqual(browser.trackRows.map(\.id), Array(0..<180))
    }
    @MainActor private func browser(_ transport: ChangingCatalogTransport, kind: String) async throws -> LibraryBrowser {
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        return LibraryBrowser(api: api, kind: kind, retryWait: { _ in })
    }
    @MainActor func testImportsDuringDeepScrollingKeepExistingRowsAndResumeAfterTheirLastID() async throws {
        for kind in ["tracks", "albums", "artists"] {
            let transport = ChangingCatalogTransport()
            let browser = try await self.browser(transport, kind: kind)
            browser.sort = "recent"; browser.artist = kind == "tracks" ? nil : "selected-artist"
            browser.likedOnly = kind == "tracks"
            await browser.load(query: "selection"); await browser.load(query: "selection", more: true)
            let first = ids(browser)
            XCTAssertEqual(first, (1...100).map(String.init))
            await transport.change()
            await browser.load(query: "selection", more: true)
            XCTAssertNil(browser.error, kind)
            XCTAssertEqual(Array(ids(browser).prefix(100)), first, "An import must not replace any previously loaded row")
            XCTAssertGreaterThan(ids(browser).count, 100)
            while browser.nextOffset != nil, browser.error == nil { await browser.load(query: "selection", more: true) }
            XCTAssertEqual(ids(browser), (1...170).map(String.init), "Moved rows must not appear twice after rebasing")
            let requests = await transport.requests
            XCTAssertEqual(requests.filter { $0["offset"] == "0" && $0["around"] == nil }.count, 1, "Only opening the screen starts at page one")
            let resumed = try XCTUnwrap(requests.first { $0["around"] == "100" })
            XCTAssertEqual(resumed["q"], "selection"); XCTAssertEqual(resumed["sort"], "recent")
            if kind == "tracks" { XCTAssertEqual(resumed["liked"], "true") }
            else { XCTAssertEqual(resumed["artist"], "selected-artist") }
        }
    }
    @MainActor func testRemovedResumeAnchorKeepsTheLoadedAlbumsAndRetryBoundary() async throws {
        let transport = ChangingCatalogTransport()
        let browser = try await self.browser(transport, kind: "albums")
        await browser.load(); await browser.load(more: true)
        let before = browser.entries
        await transport.change(removeAnchor: true)
        await browser.load(more: true)
        XCTAssertEqual(browser.entries, before)
        XCTAssertEqual(browser.nextOffset, 100)
        XCTAssertNotNil(browser.error, "A disappeared anchor must not silently return to the beginning")
        await browser.retry()
        XCTAssertEqual(browser.entries, before)
    }
    @MainActor func testLateRebaseCannotRestoreRowsAfterTheSearchChanges() async throws {
        let transport = ChangingCatalogTransport()
        let browser = try await self.browser(transport, kind: "albums")
        await browser.load(); await browser.load(more: true)
        await transport.change(holdRebase: true)
        let old = Task { await browser.load(more: true) }
        for _ in 0..<200 {
            if await transport.waiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await transport.waiting; XCTAssertTrue(waiting)
        await browser.load(query: "new search")
        let newRows = browser.entries
        await transport.release(); await old.value
        XCTAssertEqual(browser.entries, newRows)
        XCTAssertEqual(browser.entries.first?.id, "-1")
        XCTAssertFalse(browser.loading)
    }
    @MainActor private func ids(_ browser: LibraryBrowser) -> [String] {
        browser.kind == "tracks" ? browser.tracks.map { String($0.id) } : browser.entries.map(\.id)
    }
}

private actor ChangingCatalogTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var ids = Array(1...170)
    private var revision = "before"
    private var holdRebase = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var requests: [[String: String]] = []
    var waiting: Bool { continuation != nil }
    func release() { holdRebase = false; continuation?.resume(); continuation = nil }
    func change(removeAnchor: Bool = false, holdRebase: Bool = false) {
        // A new import is inserted before the viewport, and an already visited
        // row moves beyond it. Stable IDs keep the old browsing order intact.
        ids.removeAll { $0 == 20 || (removeAnchor && $0 == 100) }
        ids.insert(-1, at: 0); ids.insert(20, at: ids.count - 10)
        revision = "after"; self.holdRebase = holdRebase
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url!.path.hasSuffix("/catalog") else { return try await fallback.send(request) }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? []
        let values = Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        requests.append(values)
        if let supplied = values["revision"], supplied != revision {
            return HTTPResult(status:409, data:Data(#"{"error":{"code":"catalog_changed","message":"Restart paging from the first page."}}"#.utf8))
        }
        var offset = Int(values["offset"] ?? "0") ?? 0
        if let anchor = values["around"].flatMap(Int.init) {
            if holdRebase { await withCheckedContinuation { continuation = $0 } }
            offset = ids.firstIndex(of: anchor).map { max(0, $0 - 25) } ?? 0
        }
        let selected = Array(ids.dropFirst(offset).prefix(50))
        let kind = values["kind"] ?? "tracks"
        let rows: [[String: Any]] = selected.map { id in
            kind == "tracks" ? ["id": id, "title": "Song \(id)", "artist": "Artist", "album": "Album"] :
                ["id": String(id), "kind": kind, "name": "Album \(id)", "subtitle": "Artist", "section": "", "track_count": 1]
        }
        return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:
            ["items": rows, "offset": offset, "total": ids.count, "revision": revision,
             "next_offset": offset + rows.count < ids.count ? offset + rows.count as Any : NSNull()]))
    }
}

private actor ChangingDetailTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var revision = "before"
    func change() { revision = "after" }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url!.path.hasSuffix("/library/detail") else { return try await fallback.send(request) }
        let query = URLComponents(url:request.url!, resolvingAgainstBaseURL:false)!.queryItems ?? []
        let values = Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        if let supplied = values["revision"], supplied != revision {
            return HTTPResult(status:409, data:Data(#"{"error":{"code":"catalog_changed","message":"This list changed. Refresh to continue."}}"#.utf8))
        }
        let offset = Int(values["offset"] ?? "0") ?? 0
        let rows = (offset..<min(180, offset+50)).map { ["id": $0 % 12 + 1, "title": "Repeated song", "artist": "Artist", "album": "Album"] as [String: Any] }
        let item: [String: Any] = ["id":"42", "kind":"playlists", "name":"Large mix", "subtitle":"", "section":"", "track_count":180]
        return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:
            ["item":item, "items":rows, "offset":offset, "total":180, "revision":revision,
             "next_offset":offset+rows.count < 180 ? offset+rows.count as Any : NSNull()]))
    }
}

private actor LongQueueTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private(set) var offsets: [Int] = []
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url!.path.hasSuffix("/playback/queue") else { return try await fallback.send(request) }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? []
        let offset = Int(query.first { $0.name == "offset" }?.value ?? "0") ?? 0
        offsets.append(offset)
        let rows = (offset..<min(350, offset+100)).map { ["index": $0,
            "track": ["id":$0 % 12 + 1, "title":"Repeated song", "artist":"Artist", "album":"Album"]] as [String:Any] }
        return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:
            ["revision":2, "total":350, "items":rows, "next_offset":offset+rows.count < 350 ? offset+rows.count as Any : NSNull()]))
    }
}

final class ArtworkScrollingTests: XCTestCase {
    @MainActor private func store(_ transport: ScrollingArtworkTransport) async throws -> ArtworkStore {
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: UUID().uuidString, password: "fixture", deviceName: "Test")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ArtworkStore(api: api, disk: ArtworkDiskCache(root: root), retryWait: { _ in })
    }
    @MainActor func testRapidScrollingBoundsTransfersAndDiscardsOffscreenRequestsBeforeTheyStart() async throws {
        let transport = ScrollingArtworkTransport(), store = try await self.store(transport)
        let tasks = (1...12).map { id in Task { await store.image("/api/v1/artwork/\(id)") } }
        defer { tasks.forEach { $0.cancel() } }
        for _ in 0..<200 {
            if await transport.started.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await transport.started
        XCTAssertEqual(started.count, 2, "The app must bound requests even when HTTP/2 could multiplex every cover")
        // Keep the last two cells visible and remove all the earlier cells.
        for task in tasks.prefix(10) { task.cancel() }
        for _ in 0..<200 {
            if await transport.started.contains("/api/v1/artwork/12") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await transport.release("/api/v1/artwork/11"); await transport.release("/api/v1/artwork/12")
        let images = await [tasks[10].value, tasks[11].value]
        XCTAssertNotNil(images[0]); XCTAssertNotNil(images[1])
        let final = await transport.started, maximum = await transport.maximum
        XCTAssertLessThanOrEqual(maximum, 2)
        XCTAssertEqual(Set(final), Set(started + ["/api/v1/artwork/11", "/api/v1/artwork/12"]), "Offscreen queued covers must not delay the visible cells")
        for task in tasks.prefix(10) { let result = await task.value; XCTAssertNil(result) }
    }
    @MainActor func testCancellingOneVisibleCopyKeepsTheSharedCoverRequestForTheOther() async throws {
        let transport = ScrollingArtworkTransport(), store = try await self.store(transport)
        let path = "/api/v1/artwork/1"
        let first = Task { await store.image(path) }
        let second = Task { await store.image(path) }
        for _ in 0..<200 {
            if await transport.started.contains(path) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        first.cancel()
        try await Task.sleep(for: .milliseconds(20))
        await transport.release(path)
        let cancelled = await first.value, retained = await second.value
        XCTAssertNil(cancelled); XCTAssertNotNil(retained)
        let started = await transport.started, cancelledPaths = await transport.cancelled
        XCTAssertEqual(started, [path]); XCTAssertTrue(cancelledPaths.isEmpty)
        let cached = await store.image(path)
        XCTAssertTrue(cached === retained)
    }
    @MainActor func testTransientHttpFailureRemainsRecoverableButMissingCoverDoesNotRetry() async throws {
        let transport = ScrollingArtworkTransport(), store = try await self.store(transport)
        await transport.respond(503)
        let temporary = await store.image("/api/v1/artwork/1")
        XCTAssertNil(temporary); XCTAssertTrue(store.shouldRetry("/api/v1/artwork/1"))
        await transport.respond(404)
        let missing = await store.image("/api/v1/artwork/1")
        XCTAssertNil(missing); XCTAssertFalse(store.shouldRetry("/api/v1/artwork/1"))
        await transport.respond(429, retryAfter: 60)
        let limited = await store.image("/api/v1/artwork/2")
        XCTAssertNil(limited); XCTAssertTrue(store.shouldRetry("/api/v1/artwork/2"))
        XCTAssertGreaterThan(store.retryDelay("/api/v1/artwork/2", attempt: 1), 55, "Visible retries must honor Retry-After")
        let calls = await transport.started.count
        _ = await store.image("/api/v1/artwork/2")
        let afterRevisit = await transport.started.count
        XCTAssertEqual(afterRevisit, calls, "A newly visible copy must also honor the server's cooldown")
        store.clear(); XCTAssertFalse(store.shouldRetry("/api/v1/artwork/2"))
    }
}

final class AudiobookArtworkTests: XCTestCase {
    @MainActor private func fixture(_ transport: BookArtworkTransport) async throws -> (ArtworkStore, ArtworkDiskCache, String) {
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:UUID().uuidString,password:"fixture",deviceName:"Test")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        let disk = ArtworkDiskCache(root:root)
        let scope = await api.artworkCacheScope()
        return (ArtworkStore(api:api,disk:disk,retryWait:{ _ in }),disk,try XCTUnwrap(scope))
    }
    @MainActor func testUnreadableSuccessfulBookCoverRemainsRetryableAndNeverPoisonsDiskCache() async throws {
        let transport = BookArtworkTransport()
        await transport.corrupt(3)
        let (store,disk,scope) = try await fixture(transport)
        let path = "/api/v1/audiobooks/cover/book-one"
        let unavailable = await store.image(path)
        XCTAssertNil(unavailable)
        XCTAssertTrue(store.shouldRetry(path),"HTTP 200 with invalid image bytes must remain recoverable")
        XCTAssertNil(store.cachedImage(path))
        let saved = await disk.read(scope:scope,path:path)
        XCTAssertNil(saved,"Neither unreadable bytes nor a branding placeholder may be saved as this book's cover")
        let attempts = await transport.requests
        XCTAssertEqual(attempts,3,"The short read-recovery budget remains bounded")
        let recovered = await store.image(path)
        XCTAssertNotNil(recovered); XCTAssertFalse(store.shouldRetry(path))
        XCTAssertTrue(store.cachedImage(path) === recovered)
        let real = await disk.read(scope:scope,path:path)
        XCTAssertNotNil(real)
        let cached = await store.image(path)
        XCTAssertTrue(cached === recovered)
        let count = await transport.requests
        XCTAssertEqual(count,4,"A recovered row must reuse the real image")
    }
    @MainActor func testTruncatedBookCoverRecoversWithinInitialReadBudget() async throws {
        let transport = BookArtworkTransport()
        await transport.corrupt(2)
        let (store,_,_) = try await fixture(transport)
        let path = "/api/v1/audiobooks/cover/book-one"
        let image = await store.image(path)
        XCTAssertNotNil(image); XCTAssertFalse(store.shouldRetry(path))
        let requests = await transport.requests
        XCTAssertEqual(requests,3)
    }
    @MainActor func testMissingCoverDoesNotCreateANegativeCacheThatBlocksTheNextVisibleRead() async throws {
        let transport = BookArtworkTransport()
        await transport.respond(404)
        let (store,disk,scope) = try await fixture(transport)
        let path = "/api/v1/audiobooks/cover/book-one"
        let missing = await store.image(path)
        XCTAssertNil(missing); XCTAssertFalse(store.shouldRetry(path),"Missing images must not continuously poll")
        let saved = await disk.read(scope:scope,path:path)
        XCTAssertNil(saved)
        await transport.respond(200)
        let recovered = await store.image(path)
        XCTAssertNotNil(recovered)
        let requests = await transport.requests
        XCTAssertEqual(requests,2,"Foreground, refresh or visibility can recheck a previously unavailable cover")
    }
    @MainActor func testVisibleBookCopiesShareOneReadAndLeavingOneRowDoesNotCancelTheOther() async throws {
        let transport = ScrollingArtworkTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:UUID().uuidString,password:"fixture",deviceName:"Test")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = ArtworkStore(api:api,disk:ArtworkDiskCache(root:root))
        let path = "/api/v1/audiobooks/cover/book-one"
        let first = Task { await store.image(path) }, second = Task { await store.image(path) }
        defer { first.cancel(); second.cancel() }
        for _ in 0..<200 {
            if await transport.started.contains(path) { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        first.cancel(); try await Task.sleep(for:.milliseconds(20))
        await transport.release(path)
        let removed = await first.value, retained = await second.value
        XCTAssertNil(removed); XCTAssertNotNil(retained)
        let started = await transport.started, cancelled = await transport.cancelled
        XCTAssertEqual(started,[path]); XCTAssertTrue(cancelled.isEmpty)
        XCTAssertTrue(store.cachedImage(path) === retained)
    }
}

private actor BookArtworkTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var corruptReads = 0, status = 200
    private(set) var requests = 0
    func corrupt(_ count: Int) { corruptReads = count }
    func respond(_ status: Int) { self.status = status }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url?.path.hasPrefix("/api/v1/audiobooks/cover/") == true else { return try await fallback.send(request) }
        requests += 1
        if corruptReads > 0 { corruptReads -= 1; return HTTPResult(status:200,data:Data("truncated image".utf8)) }
        return HTTPResult(status:status,data:status == 200 ? UITestSeriesCovers.image(1) : Data())
    }
}

private actor ScrollingArtworkTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var pending: [String: CheckedContinuation<HTTPResult, any Error>] = [:]
    private var active = 0
    private(set) var maximum = 0
    private(set) var started: [String] = []
    private(set) var cancelled: [String] = []
    private var response: Int?
    private var retryAfter: Double?
    func respond(_ status: Int, retryAfter: Double? = nil) { response = status; self.retryAfter = retryAfter }
    func release(_ path: String) {
        let image = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
        pending.removeValue(forKey: path)?.resume(returning: HTTPResult(status: 200, data: image))
    }
    private func cancel(_ path: String) {
        guard let continuation = pending.removeValue(forKey: path) else { return }
        cancelled.append(path); continuation.resume(throwing: CancellationError())
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        guard path.hasPrefix("/api/v1/artwork/") || path.hasPrefix("/api/v1/audiobooks/cover/") else { return try await fallback.send(request) }
        try Task.checkCancellation()
        started.append(path); active += 1; maximum = max(maximum, active)
        defer { active -= 1 }
        if let response { return HTTPResult(status: response, data: Data(), retryAfterSeconds: retryAfter) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in pending[path] = continuation }
        } onCancel: { Task { await self.cancel(path) } }
    }
}
