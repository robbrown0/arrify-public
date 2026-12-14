import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class TaggedSongsContractTests: XCTestCase {
    func testAnotherAccountsQueuedSyncCannotUseTheCurrentBearerOrSendHTTP() async throws {
        let store = MemoryStore(), transport = TagNoHTTP()
        let tokens = TokenPair(accessToken: "current-access", refreshToken: "current-refresh", expiresIn: 3600, refreshExpiresIn: 86400, sessionId: "family")
        var credential = Credential(endpoint: "https://example.com", serverId: "server", tokens: tokens)
        credential.artworkAccount = "current"
        await store.save(credential)
        let api = APIClient(transport: transport, store: store)
        _ = try await api.restore()
        let song = AccountTaggedSong(shazamId: "12345", title: "Song", artist: "Artist", artworkUrl: nil, appleMusicUrl: nil, shazamUrl: nil, discoveredAt: 1800000000)
        do { _ = try await api.accountTaggedSongs(scope: "obsolete-account"); XCTFail("Cross-account read must be cancelled") }
        catch is CancellationError {}
        do {
            _ = try await api.synchronizeTaggedSongs([TaggedSongMutation(sequence: 1, kind: "upsert", shazamId: song.shazamId, song: song)], deviceId: UUID(), scope: "obsolete-account")
            XCTFail("Cross-account mutation must be cancelled")
        } catch is CancellationError {}
        let calls = await transport.calls
        XCTAssertEqual(calls, 0)
    }
    func testMetadataWireContractPreservesUnixDiscoveryTimeAndOmitsAudio() throws {
        let song = AccountTaggedSong(shazamId: "12345", title: "Song", artist: "Artist", artworkUrl: nil,
            appleMusicUrl: URL(string: "https://music.apple.com/us/song/12345"), shazamUrl: nil, discoveredAt: 1800000000)
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(song), object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["discovered_at"] as? Double, 1800000000)
        XCTAssertEqual(object["apple_music_url"] as? String, song.appleMusicUrl?.absoluteString)
        XCTAssertNil(object["signature"]); XCTAssertNil(object["audio"])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        XCTAssertEqual(try decoder.decode(AccountTaggedSong.self, from: data), song)
    }
}
private actor TagNoHTTP: HTTPTransport {
    private(set) var calls = 0
    func send(_ request: URLRequest) async throws -> HTTPResult { calls += 1; throw URLError(.notConnectedToInternet) }
}
