import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ContractTests: XCTestCase {
    func testPlaybackYearSurvivesCachingWithoutChangingTheSongTitle() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = Data(#"{"track_id":9,"profile":"original","state":"ready","track":{"id":9,"title":"Everybody Wants to Rule the World","artist":"Tears for Fears","album":"Songs from the Big Chair","release_year":1985}}"#.utf8)
        let item = try decoder.decode(MediaItem.self, from: data)
        let track = try XCTUnwrap(item.track)
        XCTAssertEqual(track.playbackTitle, "Everybody Wants to Rule the World (1985)")
        XCTAssertEqual(track.activityTitle, track.playbackTitle)
        XCTAssertEqual(track.title, "Everybody Wants to Rule the World")
        let cached = item.localCacheMetadata()
        XCTAssertEqual(cached.track?.playbackTitle, track.playbackTitle)
        XCTAssertEqual(cached.track?.title, track.title)
        let restored = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(cached))
        XCTAssertEqual(restored.track?.playbackTitle, track.playbackTitle)
        let downloaded = DownloadedSong(track: track, sourceRevision: String(repeating: "a", count: 64),
                                        sizeBytes: 100, mimeType: "audio/mpeg")
        let restoredDownload = try JSONDecoder().decode(DownloadedSong.self, from: JSONEncoder().encode(downloaded))
        XCTAssertEqual(restoredDownload.media.track?.playbackTitle, track.playbackTitle)
        XCTAssertEqual(restoredDownload.track.title, track.title)
    }

    func testPlaybackTitleOmitsUnavailableInvalidOrRepeatedYear() throws {
        let legacy = Data(#"{"id":9,"title":"Song (Live)","artist":"Artist","album":"Album"}"#.utf8)
        var track = try JSONDecoder().decode(Track.self, from: legacy)
        XCTAssertEqual(track.playbackTitle, track.title)
        for year in [0, 1899, Calendar(identifier: .gregorian).component(.year, from: Date()) + 1, 9999] {
            track.releaseYear = year
            XCTAssertEqual(track.playbackTitle, track.title)
        }
        track.releaseYear = 1985
        XCTAssertEqual(track.playbackTitle, "Song (Live) (1985)")
        for title in ["Song (1985)", "Song (1985) ", "Song (1984)", "Song (1984) ", ""] {
            let labeled = Track(id: 9, title: title, artist: "Artist", album: "Album", artwork: nil, releaseYear: 1985)
            XCTAssertEqual(labeled.playbackTitle, title)
        }
        let long = Track(id: 9, title: String(repeating: "x", count: 97), artist: "Artist", album: "Album", artwork: nil, releaseYear: 1985)
        XCTAssertEqual(long.activityTitle.count, 100)
        XCTAssertTrue(long.activityTitle.hasSuffix("… (1985)"))
        XCTAssertEqual(long.title.count, 97)
    }

    func testCarPlayArtworkIsOptionalForOldServersAndDecodesVersionedServerPaths() throws {
        let decoder=JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let legacy=try decoder.decode(LibraryEntry.self,from:Data(#"{"id":"demo","kind":"channels","name":"Demo channel","subtitle":"","section":"channels","artwork":"/api/v1/stations/artwork/demo","track_count":2}"#.utf8))
        XCTAssertNil(legacy.carplayArtwork)
        XCTAssertEqual(legacy.artwork,"/api/v1/stations/artwork/demo")
        let custom=try decoder.decode(LibraryEntry.self,from:Data(#"{"id":"custom","kind":"channels","name":"Custom channel","subtitle":"","section":"channels","artwork":null,"carplay_artwork":"/api/v1/stations/carplay-artwork/custom?v=revision","track_count":0}"#.utf8))
        XCTAssertEqual(custom.carplayArtwork,"/api/v1/stations/carplay-artwork/custom?v=revision")
        XCTAssertEqual(custom.id,"custom")
        XCTAssertNil(LibraryEntry(id:"local",kind:"channels",name:"Local").carplayArtwork)
    }

    func testCarPlayArtworkUsesAuthenticatedServerOriginAndPreservesVersion() async throws {
        let transport=BrandingContractTransport()
        let client=APIClient(transport:transport,store:MemoryStore())
        try await client.login(endpoint:"https://custom-server.example",username:"test",password:"test",deviceName:"test")
        let path="/api/v1/stations/carplay-artwork/custom?v=revision"
        guard case .image(let data)? = try await client.artworkResource(path:path) else { return XCTFail("Expected server artwork") }
        XCTAssertEqual(data,Data("channel-image".utf8))
        let request=await transport.lastChannelRequest
        XCTAssertEqual(request?.url?.host,"custom-server.example")
        XCTAssertEqual(request?.url?.query,"v=revision")
        XCTAssertTrue(request?.value(forHTTPHeaderField:"Authorization")?.hasPrefix("Bearer ") == true)
        let direct=try await client.artwork(path:path)
        XCTAssertEqual(direct,data)
        for invalid in ["https://untrusted.invalid"+path,"//untrusted.invalid"+path,"/assets/channel.jpg"] {
            let resource=try await client.artworkResource(path:invalid)
            let image=try await client.artwork(path:invalid)
            XCTAssertNil(resource); XCTAssertNil(image)
        }
        let requests=await transport.channelRequests
        XCTAssertEqual(requests,2,"Rejected paths must never reach transport")
    }

    func testDeferredCoversAreRetryableAcrossMusicArtistsAndAudiobooks() async throws {
        let transport = BrandingContractTransport()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let paths = ["/api/v1/artwork/1", "/api/v1/artist-artwork/artist", "/api/v1/audiobooks/cover/book"]
        await transport.setArtworkStatus(204)
        for path in paths {
            guard case .deferred? = try await client.artworkResource(path: path) else { return XCTFail("Expected a retryable response for \(path)") }
        }
        await transport.setArtworkStatus(404)
        for path in paths {
            let result = try await client.artworkResource(path: path)
            XCTAssertNil(result, "A missing endpoint must not create an endless retry")
        }
    }
    func testArtworkReferencesPreserveVersionAndOnlyAcceptTheVersionedServerLogo() async throws {
        let transport = BrandingContractTransport()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let metadata = try await client.branding()
        XCTAssertTrue(metadata.valid)
        let result = try await client.artworkResource(path: "/api/v1/artwork/1?v=album&placeholder=old")
        guard case .branding(let value)? = result else { return XCTFail("Expected a shared branding reference") }
        XCTAssertEqual(value, metadata)
        let query = await transport.lastQuery
        XCTAssertEqual(query?.filter { $0.name == "placeholder" }, [.init(name:"placeholder", value:"reference")])
        XCTAssertTrue(query?.contains(.init(name:"v", value:"album")) == true)
        for path in ["https://untrusted.invalid/icon.png", "/api/v1/branding/icon", "/api/v1/branding/icon?v=other"] {
            await transport.setIconPath(path)
            do { _ = try await client.artworkResource(path: "/api/v1/artwork/1"); XCTFail("Accepted an invalid branding URL") }
            catch APIError.invalidResponse {} catch { XCTFail("Unexpected error: \(error)") }
        }
    }
    func testArtworkReferencesRemainCompatibleWithImageResponsesFromOlderServers() async throws {
        let transport = BrandingContractTransport()
        await transport.useImageResponse()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let result = try await client.artworkResource(path: "/api/v1/artwork/1")
        guard case .image(let data)? = result else { return XCTFail("Expected existing image response") }
        XCTAssertEqual(data, Data("legacy-image".utf8))
    }
    func testPlaybackContextMatchesIdentityNotDisplayName() throws {
        let decoder = JSONDecoder()
        let context = try decoder.decode(PlaybackContext.self, from: Data(#"{"kind":"playlists","id":"42","name":"Favorites"}"#.utf8))
        XCTAssertTrue(context.matches(LibrarySource(kind: "playlists", id: "42")))
        XCTAssertFalse(context.matches(LibrarySource(kind: "playlists", id: "43")))
        XCTAssertFalse(context.matches(LibrarySource(kind: "collections", id: "42")))
        let legacy = try decoder.decode(PlaybackContext.self, from: Data(#"{"kind":"playlists","name":"Favorites"}"#.utf8))
        XCTAssertFalse(legacy.matches(LibrarySource(kind: "playlists", id: "42")))
    }

    func testBrowseChartHandlesRequestedObjectsAndMissingLocalSongs() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let chart = try decoder.decode(BrowseChart.self, from: Data(#"{"items":[{"title":"Song","artist":"Artist","rank":1,"request_key":"key","requested":{"id":42},"track":null}],"pending":false,"stale":true}"#.utf8))
        XCTAssertTrue(chart.items[0].requested)
        XCTAssertNil(chart.items[0].track)
        XCTAssertTrue(chart.stale)
        let filters = BrowseFilters(genre: "r&b", decade: "1990", kind: "songs")
        let decoded = try JSONDecoder().decode(BrowseFilters.self, from: Data(filters.source.id.utf8))
        XCTAssertEqual(decoded, filters)
    }

    func testTrackPopularityAndNavigationRemainBackwardCompatible() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let legacy = try decoder.decode(Track.self, from: Data(#"{"id":1,"title":"Song","artist":"Artist","album":"Album"}"#.utf8))
        XCTAssertNil(legacy.popularity)
        let enriched = try decoder.decode(Track.self, from: Data(#"{"id":1,"title":"Song","artist":"Artist","album":"Album","artist_id":"artist","album_id":"album","popularity":{"doubloons":2,"rising":true,"evidence":[{"source":"Chart","url":"https://example.com"}]}}"#.utf8))
        XCTAssertEqual(enriched.popularity?.doubloons, 2)
        XCTAssertEqual(enriched.artistId, "artist")
        XCTAssertEqual(enriched.albumId, "album")
    }

    func testEndpointRejectsCredentialAndCrossOriginPaths() throws {
        for address in ["http://home.local", "https://user:pass@example.com", "https://example.com/path", "https://example.com?token=secret"] {
            XCTAssertThrowsError(try Endpoint(address))
        }
        let endpoint = try Endpoint("https://arrify-home.robnets.com")
        XCTAssertEqual(try endpoint.mediaURL("/api/v1/stream/12?native_grant=test").host, "arrify-home.robnets.com")
        for path in ["https://evil.test/api/v1/stream/1", "//evil.test/api/v1/stream/1", "/api/v1/native/sessions"] {
            XCTAssertThrowsError(try endpoint.mediaURL(path))
        }
    }
    func testManifestToleratesFutureStatesAndFields() throws {
        let data = Data(#"{"owner_epoch":3,"queue_revision":8,"retry_after_seconds":2,"future":true,"items":[{"track_id":5,"profile":"original","state":"new-state"}]}"#.utf8)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(Manifest.self, from: data)
        XCTAssertEqual(manifest.items.first?.trackId, 5)
        XCTAssertEqual(manifest.items.first?.state, "new-state")
    }
    func testConcurrentRefreshIsSingleFlight() async throws {
        let transport = FakeTransport()
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        async let one = client.catalog(query: "")
        async let two = client.catalog(query: "Pink")
        _ = try await (one, two)
        let count = await transport.refreshes
        XCTAssertEqual(count, 1)
        let saved = try await store.load()
        XCTAssertEqual(saved?.tokens.refreshToken, "rotated")
    }
    func testConcurrentRefreshRouteFailureUnwrapsForEveryWaiter() async throws {
        let entered = XCTestExpectation(description: "Identity probe is held")
        let joined = XCTestExpectation(description: "Second caller joined refresh")
        let transport = HeldIdentityFailureTransport(entered: entered)
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        await client.setAuthEvents { if $0 == "refresh-joined" { joined.fulfill() } }
        await transport.holdProbe()
        await client.networkChanged()
        let first = Task { try await client.catalog(query: "") }
        await fulfillment(of: [entered], timeout: 3)
        let second = Task { try await client.catalog(query: "second") }
        await fulfillment(of: [joined], timeout: 3)
        await transport.failProbe()
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("Expected identity transport failure") }
            catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
            catch { XCTFail("Internal routing wrapper escaped: \(type(of: error))") }
        }
        let saved = try await store.load()
        XCTAssertNotNil(saved, "A route failure must not sign the user out")
    }
    func testNetworkReplacementDuringRefreshProbeDoesNotCreateAuthenticationCooldown() async throws {
        let entered = XCTestExpectation(description: "Identity probe held across path replacement")
        let transport = HeldIdentityFailureTransport(entered: entered)
        let client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        await transport.holdProbe()
        await client.networkChanged()
        let pending = Task { try await client.catalog(query: "before-path-change") }
        await fulfillment(of: [entered], timeout: 3)
        await client.networkChanged()
        await transport.releaseProbe()
        do { _ = try await pending.value; XCTFail("The replaced probe must cancel") }
        catch { XCTAssertTrue(RequestCancellation.matches(error)) }
        // No additional networkChanged() or sleep may erase a false cooldown.
        _ = try await client.catalog(query: "immediate-retry")
        let connected = await client.connection()
        XCTAssertTrue(connected.connected)
    }
    func testCancelledRefreshPreservesAttemptAndAllowsImmediateRetry() async throws {
        for urlCancellation in [false, true] {
            let transport = CancelledRefreshTransport(urlCancellation: urlCancellation)
            let store = MemoryStore(), client = APIClient(transport: transport, store: store)
            try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
            do { _ = try await client.catalog(query: "cancel"); XCTFail("Expected cancelled refresh") }
            catch { XCTAssertTrue(RequestCancellation.matches(error)) }
            let saved = try await store.load()
            XCTAssertNotNil(saved?.refreshAttemptId)
            _ = try await client.catalog(query: "immediate-retry")
            let attempts = await transport.attempts
            XCTAssertEqual(attempts.count, 2)
            XCTAssertEqual(attempts.first, attempts.last, "Retry the durable refresh attempt, never a new rotating-token mutation")
        }
    }
    func testCancelledRefreshInitiatorCannotSuppressDefinitiveCredentialRevocation() async throws {
        let entered = expectation(description: "Shared refresh held before rejection")
        let revoked = expectation(description: "Definitive revocation is delivered despite caller cancellation")
        let transport = RejectedSharedRefreshTransport(entered: entered)
        let store = MemoryStore(), client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        await client.setAuthEvents { if $0 == "sign-in-required" { revoked.fulfill() } }
        let pending = Task { try await client.catalog(query: "cancelled-initiator") }
        await fulfillment(of: [entered], timeout: 3)
        pending.cancel(); await transport.release()
        do { _ = try await pending.value; XCTFail("Rejected credentials cannot authorize a request") } catch {}
        await fulfillment(of: [revoked], timeout: 3)
        let saved = try await store.load()
        XCTAssertNil(saved)
    }
    func testRefreshJoinCannotSendOldCredentialAfterSessionReplacement() async throws {
        for replaceWithLogin in [false, true] {
            let refreshEntered = XCTestExpectation(description: "Old refresh is held")
            let joinEntered = XCTestExpectation(description: "Joining caller holds completed old credential")
            let transport = HeldSuccessfulRefreshTransport(entered: refreshEntered)
            let join = RefreshJoinGate(entered: joinEntered)
            let client = APIClient(transport: transport, store: MemoryStore())
            try await client.login(endpoint: "https://old.example", username: "old", password: "fixture", deviceName: "test")
            await client.setAuthEvents { event in if event == "refresh-joined" { await join.wait() } }
            let first = Task { try await client.catalog(query: "first") }
            await fulfillment(of: [refreshEntered], timeout: 3)
            let second = Task { try await client.catalog(query: "stale-waiter") }
            await fulfillment(of: [joinEntered], timeout: 3)
            await transport.releaseRefresh()
            _ = try await first.value
            // The joined refresh has successfully completed, but its waiter has
            // not resumed. Replacing the account now must fence dispatch itself.
            await client.logout()
            if replaceWithLogin {
                try await client.login(endpoint: "https://new.example", username: "new", password: "fixture", deviceName: "test")
            }
            await join.release()
            do { _ = try await second.value; XCTFail("Expected obsolete waiter cancellation") }
            catch { XCTAssertTrue(error is CancellationError) }
            let requests = await transport.authorizedCatalogHosts
            XCTAssertEqual(requests, ["old.example"], "Old credentials must not be sent after logout or to the new server")
        }
    }
    func testFailedRefreshPreservesCredentialsAndBacksOff() async throws {
        let transport = FakeTransport(failRefresh: true)
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        do { _ = try await client.catalog(query: ""); XCTFail("Expected refresh failure") } catch {}
        do { _ = try await client.catalog(query: ""); XCTFail("Expected sign-in requirement") } catch {}
        let count = await transport.refreshes
        XCTAssertEqual(count, 1)
        let saved = try await store.load()
        XCTAssertNotNil(saved)
        XCTAssertNotNil(saved?.refreshAttemptId)
    }
}
private actor BrandingContractTransport: HTTPTransport {
    private let fallback = FakeTransport()
    private let revision = "0123456789abcdef0123"
    private var iconPath = "/api/v1/branding/icon?v=0123456789abcdef0123"
    private var legacyImage = false
    private var artworkStatus = 200
    private(set) var lastQuery: [URLQueryItem]?
    private(set) var lastChannelRequest: URLRequest?
    private(set) var channelRequests=0
    func setIconPath(_ value: String) { iconPath = value }
    func useImageResponse() { legacyImage = true }
    func setArtworkStatus(_ value: Int) { artworkStatus = value }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasPrefix("/api/v1/stations/carplay-artwork/") {
            channelRequests += 1; lastChannelRequest=request
            return HTTPResult(status:200,data:Data("channel-image".utf8))
        }
        let value = ["revision":revision, "icon_url":iconPath]
        if path == "/api/v1/branding" { return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:value)) }
        if artworkStatus != 200, path.contains("artwork/") || path.hasPrefix("/api/v1/audiobooks/cover/") {
            return HTTPResult(status:artworkStatus, data:Data())
        }
        if path.hasPrefix("/api/v1/artwork/") {
            lastQuery = URLComponents(url:request.url!, resolvingAgainstBaseURL:false)?.queryItems
            let data: Data
            if legacyImage { data = Data("legacy-image".utf8) }
            else { data = try JSONSerialization.data(withJSONObject:["branding":value]) }
            return HTTPResult(status:200, data:data)
        }
        return try await fallback.send(request)
    }
}
actor MemoryStore: CredentialStore {
    var value: Credential?
    func load() throws -> Credential? { value }
    func save(_ credential: Credential) { value = credential }
    func clear() { value = nil }
}
private actor HeldIdentityFailureTransport: HTTPTransport {
    let entered: XCTestExpectation
    let fallback = FakeTransport()
    var held = false
    var continuation: CheckedContinuation<HTTPResult, any Error>?
    init(entered: XCTestExpectation) { self.entered = entered }
    func holdProbe() { held = true }
    func failProbe() { continuation?.resume(throwing: URLError(.timedOut)); continuation = nil }
    func releaseProbe() {
        held = false
        continuation?.resume(returning: HTTPResult(status: 200, data: Data(#"{"server_id":"test"}"#.utf8)))
        continuation = nil
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if held, request.url?.path.hasSuffix("capabilities") == true {
            return try await withCheckedThrowingContinuation {
                continuation = $0
                entered.fulfill()
            }
        }
        return try await fallback.send(request)
    }
}

private actor CancelledRefreshTransport: HTTPTransport {
    let fallback = FakeTransport()
    let urlCancellation: Bool
    private(set) var attempts: [String] = []
    init(urlCancellation: Bool) { self.urlCancellation = urlCancellation }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/refresh") == true {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
            attempts.append(try XCTUnwrap(body["attempt_id"]))
            if attempts.count == 1 {
                if urlCancellation { throw URLError(.cancelled) }
                throw CancellationError()
            }
        }
        return try await fallback.send(request)
    }
}
private actor RejectedSharedRefreshTransport: HTTPTransport {
    let fallback = FakeTransport()
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    init(entered: XCTestExpectation) { self.entered = entered }
    func release() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/refresh") == true {
            await withCheckedContinuation { continuation = $0; entered.fulfill() }
            return HTTPResult(status: 401, data: Data(#"{"error":{"code":"invalid_refresh","message":"Sign in again."}}"#.utf8))
        }
        return try await fallback.send(request)
    }
}

private actor RefreshJoinGate {
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    init(entered: XCTestExpectation) { self.entered = entered }
    func wait() async {
        await withCheckedContinuation { continuation = $0; entered.fulfill() }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor HeldSuccessfulRefreshTransport: HTTPTransport {
    let entered: XCTestExpectation
    private let fallback = FakeTransport()
    private var continuation: CheckedContinuation<Void, Never>?
    private var holdRefresh = true
    private(set) var authorizedCatalogHosts: [String] = []
    init(entered: XCTestExpectation) { self.entered = entered }
    func releaseRefresh() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url?.path ?? ""
        if path.hasSuffix("refresh"), holdRefresh {
            holdRefresh = false
            await withCheckedContinuation { continuation = $0; entered.fulfill() }
        }
        if path.contains("catalog"), request.value(forHTTPHeaderField: "Authorization") != nil {
            authorizedCatalogHosts.append(request.url?.host ?? "")
        }
        return try await fallback.send(request)
    }
}

actor FakeTransport: HTTPTransport {
    var refreshes = 0
    let failRefresh: Bool
    init(failRefresh: Bool = false) { self.failRefresh = failRefresh }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("capabilities") {
            return result(#"{"server_id":"test","features":["rotating_refresh","refresh_recovery_v1","native_media_manifest_v1","native_catalog_v1","native_playback_v1"]}"#)
        }
        if path.hasSuffix("sessions") {
            return result(#"{"access_token":"first","refresh_token":"first","expires_in":1,"refresh_expires_in":1000,"session_id":"test"}"#)
        }
        if path.hasSuffix("refresh") {
            refreshes += 1
            try await Task.sleep(for: .milliseconds(40))
            if failRefresh { throw URLError(.networkConnectionLost) }
            return result(#"{"access_token":"rotated","refresh_token":"rotated","expires_in":900,"refresh_expires_in":1000,"session_id":"test"}"#)
        }
        return result(#"{"revision":"v1","items":[],"next_offset":null}"#)
    }
    private func result(_ text: String) -> HTTPResult { HTTPResult(status: 200, data: Data(text.utf8)) }
}

extension ContractTests {
    private func snapshot(epoch: Int = 2, revision: Int = 4, intent: Int = 3, time: Double = 100, partial: Bool = false, upcoming: [Int]? = [8, 9]) -> PlaybackState {
        PlaybackState(partial: partial, currentTrackId: 7, positionSeconds: 20, serverTime: time,
                      queueRevision: revision, ownerDeviceId: "device", ownerEpoch: epoch, intent: intent,
                      playing: true, observed: "playing", seekTargetSeconds: 0, seekIntent: 0, playId: 1,
                      upcomingTrackIds: upcoming)
    }
    func testPartialHeartbeatPreservesShuffleUntilAuthoritativeToggle() {
        var current = snapshot(); current.shuffle = true
        let merged = PlaybackState.merging(snapshot(time: 101, partial: true, upcoming: nil), into: current)
        XCTAssertEqual(merged.shuffle, true)
        var off = snapshot(time: 102); off.shuffle = false
        XCTAssertEqual(PlaybackState.merging(off, into: merged).shuffle, false)
    }
    func testPartialHeartbeatPreservesUpcomingQueue() {
        let merged = PlaybackState.merging(snapshot(time: 101, partial: true, upcoming: nil), into: snapshot())
        XCTAssertEqual(merged.upcomingTrackIds, [8, 9])
    }
    func testStaleSnapshotCannotRestoreOldOwnerOrIntent() {
        let current = snapshot()
        for stale in [snapshot(epoch: 1), snapshot(revision: 3), snapshot(intent: 2), snapshot(time: 99)] {
            let merged = PlaybackState.merging(stale, into: current)
            XCTAssertEqual(merged.ownerEpoch, 2)
            XCTAssertEqual(merged.queueRevision, 4)
            XCTAssertEqual(merged.intent, 3)
            XCTAssertEqual(merged.serverTime, 100)
        }
    }
    func testLogoutDuringRefreshCannotResurrectCredentials() async throws {
        let transport = FakeTransport()
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let work = Task { try await client.catalog(query: "") }
        while await transport.refreshes == 0 { await Task.yield() }
        await client.logout()
        _ = try? await work.value
        let saved = try await store.load()
        XCTAssertNil(saved)
    }
}


extension ContractTests {
    func testListeningInvalidationsIgnoreKeepalivesAndDuplicateVersions() {
        var parser = ListeningEventParser()
        XCTAssertFalse(parser.line("retry: 2000")); XCTAssertFalse(parser.line(""))
        XCTAssertFalse(parser.line("event: session")); XCTAssertFalse(parser.line("data: 1"))
        XCTAssertTrue(parser.line(""))
        XCTAssertFalse(parser.line(": keepalive")); XCTAssertFalse(parser.line(""))
        XCTAssertFalse(parser.line("event: session")); XCTAssertFalse(parser.line("data: 1"))
        XCTAssertFalse(parser.line(""))
        XCTAssertFalse(parser.line("event: session")); XCTAssertFalse(parser.line("data: 2"))
        XCTAssertTrue(parser.line(""))
        XCTAssertFalse(parser.line("event: other")); XCTAssertFalse(parser.line("data: 3"))
        XCTAssertFalse(parser.line(""))
    }
    func testLiveUpdatesUseBearerHeaderAndRenewBeforeConnecting() async throws {
        let transport = EventTransport()
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        try await api.listeningEvents(changed: {})
        let request = await transport.eventRequest
        XCTAssertEqual(request?.url?.path, "/api/v1/listening/events")
        XCTAssertNil(request?.url?.query)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer rotated")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept"), "text/event-stream")
    }

    func testListeningStreamPolicyPreservesOrdinaryReadAndMutationDeadlines() async throws {
        let transport = EventPolicyTransport()
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        _ = try await api.catalog(query: "")
        _ = try await api.command(PlaybackCommand(action: "pause", deviceId: "test-device"))
        try await api.listeningEvents(changed: {})
        let requests = await transport.requests
        let catalog = try XCTUnwrap(requests.first { $0.url?.path == "/api/v1/native/catalog" })
        let mutation = try XCTUnwrap(requests.first { $0.url?.path == "/api/v1/native/playback" })
        let events = await transport.eventRequests
        XCTAssertEqual(catalog.timeoutInterval, 8)
        XCTAssertEqual(mutation.httpMethod, "POST")
        XCTAssertEqual(mutation.timeoutInterval, URLRequest(url: try XCTUnwrap(mutation.url)).timeoutInterval)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.timeoutInterval, 25)
        XCTAssertGreaterThan(ListeningEventPolicy.idleTimeout, 10, "Allow the server's normal keepalive gap")
        XCTAssertEqual(ListeningEventPolicy.resourceTimeout, 120, "Keep the stream lifetime bounded")
    }

    func testListeningAuthenticationReconnectPreservesStreamPolicyAndRetryBound() async throws {
        for acceptsRenewal in [true, false] {
            let transport = EventPolicyTransport(outcomes: [.unauthorized, acceptsRenewal ? .success : .unauthorized])
            let store = MemoryStore()
            let api = APIClient(transport: transport, store: store)
            try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
            do {
                try await api.listeningEvents(changed: {})
                XCTAssertTrue(acceptsRenewal)
            } catch APIError.signInRequired { XCTAssertFalse(acceptsRenewal) }
            let events = await transport.eventRequests
            XCTAssertEqual(events.count, 2, "Only the existing single credential renewal may reconnect")
            XCTAssertTrue(events.allSatisfy { $0.timeoutInterval == 25 })
            XCTAssertTrue(events.allSatisfy { $0.url?.query == nil && $0.url?.host == "example.com" })
            XCTAssertTrue(events.allSatisfy { $0.value(forHTTPHeaderField: "Accept") == "text/event-stream" })
            XCTAssertTrue(events.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer rotated" })
            let saved = try await store.load()
            XCTAssertEqual(saved != nil, acceptsRenewal)
        }
    }

    func testListeningNetworkFailureIsNotReplayedAndNextConnectionRetainsPolicy() async throws {
        let transport = EventPolicyTransport(outcomes: [.timeout, .success])
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        do { try await api.listeningEvents(changed: {}); XCTFail("Expected the simulated stream failure") }
        catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let failedAttempts = await transport.eventRequests
        XCTAssertEqual(failedAttempts.count, 1, "The API must not add a transport retry loop")
        try await api.listeningEvents(changed: {})
        let events = await transport.eventRequests
        XCTAssertEqual(events.map(\.timeoutInterval), [25, 25])
    }

    func testListeningCancellationEndsPendingConnectionWithoutReconnectOrNotification() async throws {
        let transport = EventPolicyTransport(outcomes: [.waitForCancellation])
        let api = APIClient(transport: transport, store: MemoryStore())
        let changes = EventChangeCounter()
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let pending = Task { try await api.listeningEvents { await changes.received() } }
        defer { pending.cancel() }
        for _ in 0..<300 {
            if await !transport.eventRequests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let attempts = await transport.eventRequests
        XCTAssertEqual(attempts.count, 1)
        pending.cancel()
        do { try await pending.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError {}
        let finalAttempts = await transport.eventRequests
        let notifications = await changes.count
        XCTAssertEqual(finalAttempts.count, 1)
        XCTAssertEqual(notifications, 0)
    }

    func testCancelledListeningConnectCannotOpenAfterSharedCredentialRefresh() async throws {
        let transport = EventPolicyTransport(holdRefresh: true)
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        let pending = Task { try await api.listeningEvents(changed: {}) }
        defer { pending.cancel(); Task { await transport.releaseRefresh() } }
        for _ in 0..<300 {
            if await transport.refreshWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await transport.refreshWaiting
        XCTAssertTrue(waiting)
        pending.cancel(); await transport.releaseRefresh()
        do { try await pending.value; XCTFail("A cancelled subscriber must not open the stream") }
        catch is CancellationError {}
        let events = await transport.eventRequests
        XCTAssertTrue(events.isEmpty)
        // Credential renewal remains shared; cancelling one subscriber must
        // not invalidate another ordinary operation's authenticated access.
        _ = try await api.catalog(query: "")
    }
}
private actor EventChangeCounter {
    private(set) var count = 0
    func received() { count += 1 }
}
private actor EventPolicyTransport: HTTPTransport {
    enum Outcome: Sendable { case success, unauthorized, timeout, waitForCancellation }
    private let base = FakeTransport()
    private var outcomes: [Outcome]
    private var holdRefresh: Bool
    private var refreshContinuation: CheckedContinuation<Void, Never>?
    private(set) var requests: [URLRequest] = []
    private(set) var eventRequests: [URLRequest] = []
    var refreshWaiting: Bool { refreshContinuation != nil }
    init(outcomes: [Outcome] = [.success], holdRefresh: Bool = false) {
        self.outcomes = outcomes; self.holdRefresh = holdRefresh
    }
    func releaseRefresh() {
        holdRefresh = false
        let value = refreshContinuation; refreshContinuation = nil; value?.resume()
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        requests.append(request)
        if request.url?.path.hasSuffix("/refresh") == true, holdRefresh {
            await withCheckedContinuation { refreshContinuation = $0 }
        }
        if request.url?.path == "/api/v1/native/playback" {
            return HTTPResult(status: 200, data: Data(#"{"partial":false,"current_track_id":1,"position_seconds":0,"server_time":1,"queue_revision":1,"owner_device_id":"test-device","owner_epoch":1,"intent":1,"playing":false,"observed":"paused","seek_target_seconds":0,"seek_intent":0,"play_id":1,"upcoming_track_ids":[]}"#.utf8))
        }
        return try await base.send(request)
    }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {
        eventRequests.append(request)
        switch outcomes.isEmpty ? .success : outcomes.removeFirst() {
        case .success: await changed()
        case .unauthorized: throw APIError.rejected(status: 401, code: "expired", message: "Fixture renewal")
        case .timeout: throw URLError(.timedOut)
        case .waitForCancellation:
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        }
    }
}
private actor EventTransport: HTTPTransport {
    let base = FakeTransport()
    var eventRequest: URLRequest?
    func send(_ request: URLRequest) async throws -> HTTPResult { try await base.send(request) }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {
        eventRequest = request; await changed()
    }
}

extension ContractTests {
    func testDeletionUsesPasswordInBodyAndOnlyCurrentAuthenticatedAccount() async throws {
        let transport = DeletionTransport()
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        _ = try await api.deleteAccount(password: "current-secret")
        let request = await transport.deletion!
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.url?.query)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        XCTAssertEqual(Set(body.keys), Set(["password", "confirm"]))
        XCTAssertEqual(body["password"] as? String, "current-secret")
        XCTAssertEqual(body["confirm"] as? Bool, true)
        _ = try await api.deleteAccount(endpoint: "https://example.com", username: "pending", password: "pending-secret")
        let pending = await transport.deletion!
        XCTAssertNil(pending.value(forHTTPHeaderField: "Authorization"))
        let pendingBody = try JSONSerialization.jsonObject(with: pending.httpBody!) as! [String: Any]
        XCTAssertEqual(pendingBody["username"] as? String, "pending")
        XCTAssertEqual(Set(pendingBody.keys), Set(["username", "password", "confirm"]))
    }
}
private actor DeletionTransport: HTTPTransport {
    let base = FakeTransport()
    var deletion: URLRequest?
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path == "/api/v1/native/account/delete" {
            deletion = request
            return HTTPResult(status: 200, data: Data(#"{"message":"Account deleted."}"#.utf8))
        }
        return try await base.send(request)
    }
}

extension ContractTests {
    func testOfflineRestoreDoesNotContactNetworkOrDiscardSession() async throws {
        let store = MemoryStore(); let transport = RecoveryTransport()
        let first = APIClient(transport: transport, store: store)
        try await first.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        await transport.setOffline(true)
        let restored = APIClient(transport: transport, store: store)
        let endpoint = try await restored.restore()
        XCTAssertEqual(endpoint, "https://example.com")
        let scope = try await restored.sessionScope()
        XCTAssertEqual(scope, "test:test")
        do { _ = try await restored.catalog(query: ""); XCTFail("Expected offline") } catch {}
        let saved = try await store.load()
        XCTAssertNotNil(saved)
    }
    func testLostRefreshResponseReusesDurableAttemptAfterRelaunch() async throws {
        let store = MemoryStore(); let transport = RecoveryTransport()
        let first = APIClient(transport: transport, store: store)
        try await first.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        do { _ = try await first.catalog(query: ""); XCTFail("Expected lost response") } catch {}
        let pending = try await store.load()
        XCTAssertNotNil(pending?.refreshAttemptId)
        let restored = APIClient(transport: transport, store: store)
        _ = try await restored.restore()
        _ = try await restored.catalog(query: "")
        let attempts = await transport.attempts
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        let saved = try await store.load()
        XCTAssertNil(saved?.refreshAttemptId)
        XCTAssertEqual(saved?.tokens.refreshToken, "rotated")
    }
    func testDefinitiveRefreshRejectionClearsCredentialsAndNotifiesGlobally() async throws {
        let store = MemoryStore(); let transport = RecoveryTransport()
        await transport.setReject(true)
        let events = AuthEvents()
        let api = APIClient(transport: transport, store: store)
        await api.setAuthEvents { event in await events.append(event) }
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        do { _ = try await api.catalog(query: ""); XCTFail("Expected rejection") } catch {}
        let saved = try await store.load(); let recorded = await events.values
        XCTAssertNil(saved)
        XCTAssertTrue(recorded.contains("sign-in-required"))
    }
    func testTemporaryServerFailurePreservesSessionAndForegroundMarker() async throws {
        let store = MemoryStore(); let transport = RecoveryTransport()
        await transport.setTemporary(true)
        let api = APIClient(transport: transport, store: store)
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        do { _ = try await api.catalog(query: ""); XCTFail("Expected unavailable") } catch {}
        let saved = try await store.load(); XCTAssertNotNil(saved)
        await transport.setTemporary(false)
        await api.networkChanged()
        _ = try await api.catalog(query: "")
        var marker = await transport.foregroundMarker; XCTAssertNil(marker)
        await api.setForeground(true)
        _ = try await api.catalog(query: "")
        marker = await transport.foregroundMarker; XCTAssertEqual(marker, "1")
        await api.setForeground(false)
        _ = try await api.catalog(query: "")
        marker = await transport.foregroundMarker; XCTAssertNil(marker)
    }
}
private actor AuthEvents {
    var values: [String] = []
    func append(_ event: String) { values.append(event) }
}
private actor RecoveryTransport: HTTPTransport {
    let base = FakeTransport()
    var offline = false; var reject = false; var temporary = false; var throttled = false
    var attempts: [String] = []
    var foregroundMarker: String?
    func setOffline(_ value: Bool) { offline = value }
    func setReject(_ value: Bool) { reject = value }
    func setTemporary(_ value: Bool) { temporary = value }
    func setThrottled(_ value: Bool) { throttled = value }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if offline { throw URLError(.notConnectedToInternet) }
        if request.url?.path.hasSuffix("refresh") == true {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            attempts.append(body["attempt_id"]!)
            if reject { return HTTPResult(status: 401, data: Data(#"{"error":{"code":"invalid_refresh","message":"Sign in again."}}"#.utf8)) }
            if throttled { return HTTPResult(status: 429, data: Data(), retryAfterSeconds: 900) }
            if temporary { return HTTPResult(status: 503, data: Data()) }
            if attempts.count == 1 { throw URLError(.networkConnectionLost) }
        }
        if request.url?.path.hasSuffix("catalog") == true { foregroundMarker = request.value(forHTTPHeaderField: "X-Arrify-Foreground") }
        return try await base.send(request)
    }
}

extension ContractTests {
    func testServerThrottleSurvivesConnectivityChangesWithoutLosingLogin() async throws {
        let transport = RecoveryTransport(); let store = MemoryStore()
        await transport.setThrottled(true)
        let api = APIClient(transport: transport, store: store)
        try await api.login(endpoint: "https://example.com", username: "test", password: "test", deviceName: "test")
        _ = try? await api.catalog(query: "")
        await api.networkChanged()
        _ = try? await api.catalog(query: "")
        let attempts = await transport.attempts; let saved = try await store.load()
        XCTAssertEqual(attempts.count, 1)
        XCTAssertNotNil(saved)
    }
}
