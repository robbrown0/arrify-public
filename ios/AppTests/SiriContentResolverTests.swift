import XCTest
import ArrifyCore
@testable import Arrify

@MainActor final class SiriContentResolverTests: XCTestCase {
    private func fixture() async throws -> (SiriContentResolver, SiriCatalogTransport, SiriCatalogStore) {
        let transport = SiriCatalogTransport(), store = SiriCatalogStore()
        let api = APIClient(transport: transport, store: store)
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let resolver = try await SiriContentResolver(api: api, store: store, downloadsRoot: root)
        await transport.clearRequests()
        return (resolver, transport, store)
    }
    func testNamedKindsDisambiguateAndUseOnlyMetadataReads() async throws {
        let (resolver, transport, _) = try await fixture()
        let all = try await resolver.matching("Good")
        XCTAssertEqual(Set(all.map(\.kind)), Set(SiriContentKind.allCases))
        let albums = try await resolver.matching("album Good")
        XCTAssertEqual(albums.map(\.kind), [.album])
        let playlists = try await resolver.matching("playlist Good")
        XCTAssertEqual(Set(playlists.map(\.kind)), [.playlist, .collection])
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.1 == "GET" })
        XCTAssertFalse(requests.contains { $0.0.contains("playback") || $0.0.contains("stream") || $0.0.contains("/listen") })
    }
    func testResolutionRefreshesTitleAndRejectsDeletedAndForeignItems() async throws {
        let (resolver, transport, _) = try await fixture()
        let initial = try await resolver.matching("song Good")
        let original = try XCTUnwrap(initial.first)
        await transport.renameSong("New title")
        let renamed = try await resolver.resolve(original.id)
        XCTAssertEqual(renamed?.title, "New title"); XCTAssertEqual(renamed?.id, original.id)
        await transport.deleteSong()
        let removed = try await resolver.resolve(original.id)
        XCTAssertNil(removed)
        let foreign = try XCTUnwrap(SiriContentReference(scope: String(repeating: "f", count: 64), kind: .song, contentId: "17", title: "Foreign"))
        let invalid = try await resolver.resolve(foreign.id)
        XCTAssertNil(invalid)
    }
    func testKnownAccountDenialAndSignOutCannotPublishStaleCatalog() async throws {
        let (resolver, transport, store) = try await fixture()
        await transport.denyCatalog()
        do { _ = try await resolver.matching("Good"); XCTFail("A confirmed account denial cannot become an offline result") }
        catch APIError.rejected(let status, _, _) { XCTAssertEqual(status, 403) }
        await store.clear()
        do { _ = try await resolver.matching("Good"); XCTFail("Sign-out must invalidate an in-flight entity query") }
        catch is CancellationError {}
    }
}

private actor SiriCatalogStore: CredentialStore {
    private var value: Credential?
    func load() -> Credential? { value }
    func save(_ value: Credential) { self.value = value }
    func clear() { value = nil }
}
private actor SiriCatalogTransport: HTTPTransport {
    let fallback = UITestTransport()
    private(set) var requests: [(String, String)] = []
    private var title = "Good"
    private var deleted = false
    private var denied = false
    func clearRequests() { requests = [] }
    func renameSong(_ title: String) { self.title = title }
    func deleteSong() { deleted = true }
    func denyCatalog() { denied = true }
    private var song: [String: Any] { ["id": 17, "title": title, "artist": "Artist", "album": "Good"] }
    private func entry(_ kind: String) -> [String: Any] {
        ["id": kind, "kind": kind, "name": "Good", "subtitle": "Artist", "section": "", "track_count": 1]
    }
    private func response(_ value: Any, status: Int = 200) throws -> HTTPResult {
        HTTPResult(status: status, data: try JSONSerialization.data(withJSONObject: value))
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        requests.append((path, request.httpMethod ?? "GET"))
        if path == "/api/v1/native/catalog" {
            if denied { return try response(["error": ["code": "account_disabled", "message": "Account unavailable"]], status: 403) }
            let kind = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "kind" }?.value
            return try response(["items": kind.map { [entry($0)] } ?? [song], "revision": "fixture", "total": 1])
        }
        if path == "/api/v1/native/library" {
            return try response(["items": [entry("playlists"), entry("collections"), entry("channels")], "moods": [], "tracks": 1, "albums": 1, "artists": 1])
        }
        if path == "/api/v1/tracks/17" {
            if deleted { return try response(["error": ["code": "not_found", "message": "Unavailable"]], status: 404) }
            return try response(["track": song])
        }
        if path == "/api/v1/audiobooks/library" {
            return try response(["libraries": [], "items": [["id": "book", "library_id": "books", "title": "Good", "author": "Artist", "narrator": "", "series": "", "duration": 600, "cover": "/cover", "description": ""]], "total": 1])
        }
        return try await fallback.send(request)
    }
}
