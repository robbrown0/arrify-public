import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class MusicCacheScopeTests: XCTestCase {
    private func credential(family: String = "legacy-family", account: String? = nil,
                            server: String = "server", key: String? = "pinned-key",
                            endpoint: String = "https://example.com", token: String = "old") -> Credential {
        let pair = TokenPair(accessToken: token, refreshToken: token + "-refresh", expiresIn: 1,
                             refreshExpiresIn: 1, sessionId: family)
        var value = Credential(endpoint: endpoint, serverId: server, tokens: pair,
                               now: .distantPast, serverPublicKey: key)
        value.artworkAccount = account
        return value
    }
    private func scope(_ saved: Credential) async throws -> String? {
        let store = MemoryStore(), transport = ScopeOfflineTransport()
        await store.save(saved)
        let api = APIClient(transport: transport, store: store)
        _ = try await api.restore()
        let result = await api.musicCacheScope()
        let calls = await transport.calls
        XCTAssertEqual(calls, 0, "Expired locally saved credentials must open the cache without HTTP")
        return result
    }
    func testLegacyCredentialsRestoreOfflineAndRemainStableAcrossTokenRotation() async throws {
        let initial = try await scope(credential())
        let rotated = try await scope(credential(token: "rotated"))
        XCTAssertNotNil(initial)
        XCTAssertEqual(initial, rotated)
    }
    func testFamilyServerAndPinnedIdentityRemainIsolated() async throws {
        let original = try await scope(credential())
        for saved in [credential(family: "other"), credential(server: "other"), credential(key: "other")] {
            let changed = try await scope(saved)
            XCTAssertNotEqual(original, changed)
        }
    }
    func testKnownAccountSurvivesNewFamilyAndCannotCollideWithLegacyFamily() async throws {
        let known = try await scope(credential(account: "reader"))
        let newFamily = try await scope(credential(family: "new", account: "reader"))
        let legacy = try await scope(credential(family: "reader"))
        XCTAssertEqual(known, newFamily)
        XCTAssertNotEqual(known, legacy)
        let whitespaceAccount = try await scope(credential(account: " \n"))
        let legacyDefault = try await scope(credential())
        XCTAssertEqual(whitespaceAccount, legacyDefault)
    }
    func testUnpinnedEndpointIsCanonicalAndInvalidFamilyDoesNotOpenScope() async throws {
        let original = try await scope(credential(key: nil))
        let equivalent = try await scope(credential(key: nil, endpoint: "https://EXAMPLE.com:443/"))
        let different = try await scope(credential(key: nil, endpoint: "https://other.example"))
        XCTAssertEqual(original, equivalent)
        XCTAssertNotEqual(original, different)
        for family in ["", " \n", "with space", String(repeating: "a", count: 257)] {
            let invalid = try await scope(credential(family: family))
            XCTAssertNil(invalid)
        }
    }
    func testLogoutAndConfirmedDenialRemoveLocalScope() async throws {
        for deny in [false, true] {
            let store = MemoryStore(), transport = ScopeOfflineTransport()
            await store.save(credential())
            let api = APIClient(transport: transport, store: store)
            _ = try await api.restore()
            let before = await api.musicCacheScope()
            XCTAssertNotNil(before)
            if deny {
                let authority = await api.cachedPlaybackAuthority()
                await api.invalidateCachedPlaybackPersistence(authority: try XCTUnwrap(authority))
            } else { await api.logout() }
            let after = await api.musicCacheScope()
            let saved = try await store.load()
            XCTAssertNil(after)
            XCTAssertNil(saved)
        }
    }
}

private actor ScopeOfflineTransport: HTTPTransport {
    private(set) var calls = 0
    func send(_ request: URLRequest) async throws -> HTTPResult {
        calls += 1
        throw URLError(.notConnectedToInternet)
    }
}
