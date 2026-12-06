import XCTest
import CryptoKit
@testable import ArrifyCore

final class ServerRouterTests: XCTestCase {
    func testNewerIntentionalDeferralFencesOlderTimeoutWithoutChangingHomeHealth() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        try await client.updateAddresses(publicAddress: "https://public.test", homeAddress: "https://home.test")
        _ = try await client.catalog(query: "")
        await transport.holdNextCatalogFailure()
        let older = Task { try await client.catalog(query: "old") }
        for _ in 0..<500 {
            if await transport.catalogWaiting { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let waiting = await transport.catalogWaiting
        XCTAssertTrue(waiting)
        await transport.setCatalogResponse(HTTPResult(status: 503,
            data: Data(#"{"error":{"code":"playback_priority","message":"Retry shortly."}}"#.utf8),
            playbackPriorityDeferred: true))
        do { _ = try await client.catalog(query: "new"); XCTFail("Expected deliberate deferral") }
        catch APIError.rejected(let status, _, _) { XCTAssertEqual(status, 503) }
        await transport.releaseCatalogFailure()
        do { _ = try await older.value; XCTFail("Expected the old timeout") } catch is URLError {}
        let status = await client.connection()
        XCTAssertTrue(status.home && status.connected)
        XCTAssertFalse(status.degraded, "An older timeout cannot overwrite the newer intentional response")
    }

    func testFoundationResponsePreservesOnlyExactPriorityMarkerAndRealRetryAfter() throws {
        let url = try XCTUnwrap(URL(string: "https://home.test/api/v1/native/catalog"))
        for (status, marker, expected) in [(503, "playback-priority", true), (503, "other", false),
                                           (429, "playback-priority", false), (401, "playback-priority", false)] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["X-Arrify-Deferred": marker, "Retry-After": "900"]))
            let result = SessionTransport.received(Data(), response: response)
            XCTAssertEqual(result.playbackPriorityDeferred, expected)
            XCTAssertEqual(result.retryAfterSeconds, 900, "A real cooldown must not be shortened by the priority adapter")
            XCTAssertEqual(result.status, status)
        }
    }

    func testIntentionalSupportingDeferralDoesNotChangeVerifiedHomeHealthOrProbePublic() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        try await client.updateAddresses(publicAddress: "https://public.test", homeAddress: "https://home.test")
        _ = try await client.catalog(query: "")
        let before = await client.connection()
        let homeProofs = await transport.homeProofs, publicProofs = await transport.publicProofs
        await transport.setCatalogResponse(HTTPResult(status: 503,
            data: Data(#"{"error":{"code":"playback_priority","message":"Retry shortly."}}"#.utf8),
            retryAfterSeconds: 1, playbackPriorityDeferred: true))
        do { _ = try await client.catalog(query: ""); XCTFail("Supporting work must yield") }
        catch APIError.rejected(let status, let code, _) {
            XCTAssertEqual(status, 503); XCTAssertEqual(code, "playback_priority")
        }
        let after = await client.connection()
        XCTAssertTrue(before.home && after.home)
        XCTAssertTrue(after.connected)
        XCTAssertEqual(after.degraded, before.degraded)
        let finalHome = await transport.homeProofs, finalPublic = await transport.publicProofs
        XCTAssertEqual(finalHome, homeProofs)
        XCTAssertEqual(finalPublic, publicProofs, "Intentional deferral must not retry the same backend through public")
        await transport.setCatalogResponse(nil)
        _ = try await client.catalog(query: "")
        let healthy = await client.connection()
        XCTAssertTrue(healthy.home && healthy.connected)
    }

    func testHomeRecoveryIsNotHeldBehindCooldownWhenPublicAlsoFailed() async throws {
        let transport = ProofTransport()
        let subject = ServerRouter(transport: transport)
        await subject.configure(primary: try Endpoint("https://public.test"), home: try Endpoint("https://home.test"),
                                id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        await transport.setHomeOffline(true)
        await transport.setPublicOffline(true)
        do { _ = try await subject.selected(); XCTFail("Both origins are offline") } catch is URLError {}
        await transport.setHomeOffline(false)
        let recovered = try await subject.selected()
        XCTAssertEqual(recovered.url.host, "home.test", "A recovered verified home must be eligible when public fallback also failed")
        let probes = await transport.homeProofs
        XCTAssertEqual(probes, 2, "Each coalesced selection probes each eligible origin at most once")
        let status = await subject.snapshot()
        XCTAssertTrue(status.connected)
        XCTAssertTrue(status.home)
    }

    func testCancelledActorInvalidationPreservesVerifiedRouteWithoutAnotherProbe() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        let obsolete = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await router.invalidate()
        }
        await obsolete.value
        _ = try await router.selected()
        let proofs = await transport.publicProofs
        XCTAssertEqual(proofs, 1, "A cancelled callback must not invalidate the current verified route")
        let status = await router.snapshot()
        XCTAssertTrue(status.connected)
    }

    func testCancelledClientNetworkChangeDoesNotDiscardNewerConnectionEvidence() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        _ = try await client.catalog(query: "")
        let initialProofs = await transport.publicProofs
        XCTAssertGreaterThan(initialProofs, 0)
        let obsolete = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await client.networkChanged()
        }
        await obsolete.value
        _ = try await client.catalog(query: "")
        let finalProofs = await transport.publicProofs
        XCTAssertEqual(finalProofs, initialProofs, "Obsolete work cannot force fresh routing/authentication work")
        let status = await client.connection()
        XCTAssertTrue(status.connected)
    }

    func testSuccessfulIdentityProbeDoesNotHideFailedAPIRequest() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        await transport.setCatalogFailure(true)
        do { _ = try await client.catalog(query: ""); XCTFail("Expected catalog timeout") } catch is URLError {}
        var status = await client.connection()
        XCTAssertTrue(status.connected, "The identity probe can reach the server")
        XCTAssertTrue(status.degraded, "A successful proof is not successful API recovery")
        await transport.setCatalogFailure(false)
        _ = try await client.catalog(query: "")
        status = await client.connection()
        XCTAssertTrue(status.connected)
        XCTAssertFalse(status.degraded)
    }
    func testNewerSuccessfulProbeFencesOldRequestFailure() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        let old = await router.beginObservation()
        await router.failed(endpoint)
        _ = try await router.selected()
        await router.failed(endpoint, observation: old)
        let status = await router.snapshot()
        XCTAssertTrue(status.connected, "The newer verified probe is stronger than an earlier request timeout")
    }

    func testOldProbeFailureCannotOverwriteNewerAPIResponse() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        await router.failed(endpoint)
        await transport.holdNextProof()
        let selection = Task { try await router.selected() }
        for _ in 0..<200 { if await transport.proofWaiting { break }; try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await transport.proofWaiting
        XCTAssertTrue(waiting)
        let newer = await router.beginObservation()
        await router.observed(endpoint, seconds: 0.1, statusCode: 200, observation: newer)
        await transport.setProofFailure(503)
        await transport.releaseProof()
        do { _ = try await selection.value; XCTFail("Expected failed probe") } catch {}
        let status = await router.snapshot()
        XCTAssertTrue(status.connected, "An older probe must not hide newer API reachability")
    }
    func testLateFailureCannotOverwriteNewerReachabilityEvidence() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        let older = await router.beginObservation()
        let newer = await router.beginObservation()
        await router.observed(endpoint, seconds: 0.1, statusCode: 200, observation: newer)
        await router.failed(endpoint, observation: older)
        var status = await router.snapshot()
        XCTAssertTrue(status.connected, "An overlapping old timeout is not newer connectivity evidence")
        let latest = await router.beginObservation()
        await router.failed(endpoint, observation: latest)
        status = await router.snapshot()
        XCTAssertFalse(status.connected, "A current failure must remain visible")
        await router.observed(endpoint, seconds: 0.1, statusCode: 200, observation: newer)
        status = await router.snapshot()
        XCTAssertFalse(status.connected, "An old success must not hide a newer failure")
    }

    func testPreviousNetworkGenerationCannotChangeCurrentStatus() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        let old = await router.beginObservation()
        await router.invalidate()
        _ = try await router.selected()
        await router.failed(endpoint, observation: old)
        let status = await router.snapshot()
        XCTAssertTrue(status.connected)
    }

    func testIdentityRateLimitCooldownPreventsRepeatedProbes() async throws {
        let transport = ProofTransport(), router = ServerRouter(transport:transport)
        await router.configure(primary:try Endpoint("https://public.test"),home:nil,id:"test",key:transport.key.publicKey.derRepresentation.base64EncodedString())
        await transport.setProofFailure(429)
        for _ in 0..<2 {
            do { _ = try await router.selected(); XCTFail("Rate-limited proof must defer verification") }
            catch APIError.retryDeferred(let until) { XCTAssertGreaterThan(until,Date()) }
        }
        let requests = await transport.publicProofs; XCTAssertEqual(requests,1)
    }
    func testGatewayFailureDuringIdentityVerificationRemainsRetryable() async throws {
        let transport = ProofTransport()
        let router = ServerRouter(transport:transport)
        await router.configure(primary:try Endpoint("https://public.test"),home:nil,id:"test",key:transport.key.publicKey.derRepresentation.base64EncodedString())
        await transport.setProofFailure(503)
        do { _ = try await router.selected(); XCTFail("Unavailable proof must not verify the server") }
        catch APIError.rejected(let status,let code,_) { XCTAssertEqual(status,503); XCTAssertEqual(code,"server_verification_unavailable") }
        await transport.setProofFailure(nil)
        let endpoint = try await router.selected(); XCTAssertEqual(endpoint.url.host,"public.test")
        let hosts = await transport.credentialHosts; XCTAssertTrue(hosts.isEmpty)
    }
    func testSlowArtworkDoesNotInvalidateTheVerifiedControlRoute() async throws {
        let transport = ProofTransport(), client = APIClient(transport:transport,store:MemoryStore())
        try await client.login(endpoint:"https://public.test",homeEndpoint:"https://home.test",username:"test",password:"test",deviceName:"test")
        let before = await transport.homeProofs
        await transport.setArtworkFailure()
        do { _ = try await client.artwork(1); XCTFail("Image timeout expected") } catch is URLError {}
        _ = try await client.catalog(query:"")
        let after = await transport.homeProofs; XCTAssertEqual(after,before)
        let connection = await client.connection(); XCTAssertTrue(connection.connected); XCTAssertTrue(connection.home); XCTAssertFalse(connection.degraded)
    }
    func testConnectionHealthRequiresRepeatedSlowResponsesAndRecovers() async throws {
        let transport = ProofTransport()
        let router = ServerRouter(transport: transport)
        let endpoint = try Endpoint("https://public.test")
        await router.configure(primary: endpoint, home: nil, id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        await router.observed(endpoint, seconds: 3, statusCode: 200)
        var status = await router.snapshot()
        XCTAssertFalse(status.degraded)
        await router.observed(endpoint, seconds: 3, statusCode: 200)
        status = await router.snapshot()
        XCTAssertTrue(status.degraded)
        XCTAssertTrue(status.connected)
        await router.observed(endpoint, seconds: 0.1, statusCode: 200)
        status = await router.snapshot()
        XCTAssertFalse(status.degraded)
        await router.failed(endpoint)
        status = await router.snapshot()
        XCTAssertFalse(status.connected)
        await router.observed(endpoint, seconds: 0.1, statusCode: 200)
        status = await router.snapshot()
        XCTAssertTrue(status.connected)
    }
    func testArtworkScopeSurvivesRestoreButNotSignOut() async throws {
        let transport = ProofTransport()
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://public.test", username: "Test", password: "test", deviceName: "test")
        let initial = await client.artworkCacheScope()
        XCTAssertNotNil(initial)
        let restored = APIClient(transport: transport, store: store)
        _ = try await restored.restore()
        let scope = await restored.artworkCacheScope()
        XCTAssertEqual(scope, initial)
        await restored.logout()
        let signedOut = await restored.artworkCacheScope()
        XCTAssertNil(signedOut)
    }
    func testPrivateFirstAndWrongServerNeverGetsCredentials() async throws {
        for wrong in [false, true] {
            let transport = ProofTransport(wrongHome: wrong)
            let client = APIClient(transport: transport, store: MemoryStore())
            try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
            let hosts = await transport.credentialHosts
            XCTAssertEqual(hosts, [wrong ? "public.test" : "home.test"])
            let status = await client.connection()
            XCTAssertEqual(status.home, !wrong)
            XCTAssertTrue(status.connected)
        }
    }
    func testPinnedHomeRestoresWithoutPublicInternet() async throws {
        let transport = ProofTransport()
        let store = MemoryStore()
        let client = APIClient(transport: transport, store: store)
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        await transport.disablePublic()
        let restored = APIClient(transport: transport, store: store)
        let address = try await restored.restore()
        XCTAssertEqual(address, "https://public.test")
        // Restore is offline-safe; routing is verified on the first actual request.
        _ = try await restored.catalog(query: "")
        let status = await restored.connection()
        XCTAssertTrue(status.home)
    }
    func testInvalidNonceAndSignatureFallBackToPublic() async throws {
        for replay in [false, true] {
            let transport = ProofTransport(wrongHome: !replay, replayHome: replay)
            let router = ServerRouter(transport: transport)
            await router.configure(primary: try Endpoint("https://public.test"), home: try Endpoint("https://home.test"), id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
            let selected = try await router.selected()
            XCTAssertEqual(selected.url.host, "public.test")
            let hosts = await transport.credentialHosts
            XCTAssertTrue(hosts.isEmpty)
        }
    }
    func testHomeTransportFailureRetriesReadButNeverMutation() async throws {
        for mutation in [false, true] {
            let transport = ProofTransport()
            let client = APIClient(transport: transport, store: MemoryStore())
            try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
            await transport.failAuthenticatedHome()
            if mutation {
                do { _ = try await client.setFavorite(1, liked: true); XCTFail("Expected ambiguous failure") } catch {}
                let hosts = await transport.credentialHosts
                XCTAssertEqual(hosts, ["home.test", "home.test"])
            } else {
                _ = try await client.catalog(query: "")
                let hosts = await transport.credentialHosts
                XCTAssertEqual(hosts, ["home.test", "home.test", "public.test"])
            }
        }
    }
    func testUnavailableHomeUsesPublicAndCoolsDownLocalProbes() async throws {
        let transport = ProofTransport()
        await transport.setHomeOffline(true)
        let router = ServerRouter(transport: transport)
        let publicAddress = try Endpoint("https://public.test")
        await router.configure(primary: publicAddress, home: try Endpoint("https://home.test"), id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        let first = try await router.selected()
        XCTAssertEqual(first.url.host, "public.test")
        await router.failed(publicAddress)
        _ = try await router.selected()
        let probes = await transport.homeProofs
        XCTAssertEqual(probes, 1, "Unavailable LAN probes should not delay every read")
        await transport.setHomeOffline(false)
        await router.invalidate()
        let recovered = try await router.selected()
        XCTAssertEqual(recovered.url.host, "home.test")
    }
    func testOfflineRelaunchRecoversThroughPublicWithoutLosingSession() async throws {
        let transport = ProofTransport(), store = MemoryStore()
        let first = APIClient(transport: transport, store: store)
        try await first.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        await transport.setHomeOffline(true); await transport.setPublicOffline(true)
        let restored = APIClient(transport: transport, store: store)
        _ = try await restored.restore()
        do { _ = try await restored.catalog(query: ""); XCTFail("Expected both addresses unavailable") } catch {}
        let saved = try await store.load(); XCTAssertNotNil(saved)
        await transport.setPublicOffline(false)
        await restored.networkChanged()
        _ = try await restored.catalog(query: "")
        let status = await restored.connection()
        XCTAssertTrue(status.connected); XCTAssertFalse(status.home)
    }
    func testRefreshFailureOnHomeRecoversOnPublicWithSameAttemptID() async throws {
        let transport = ProofTransport(), store = MemoryStore()
        let first = APIClient(transport: transport, store: store)
        try await first.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        let stored = try await store.load()
        let saved = try XCTUnwrap(stored)
        await store.save(Credential(endpoint: saved.endpoint, serverId: saved.serverId, tokens: saved.tokens, now: Date().addingTimeInterval(-1000), homeEndpoint: saved.homeEndpoint, serverPublicKey: saved.serverPublicKey))
        let restored = APIClient(transport: transport, store: store)
        _ = try await restored.restore()
        await transport.failAuthenticatedHome()
        do { _ = try await restored.catalog(query: ""); XCTFail("Expected interrupted refresh") } catch {}
        do { _ = try await restored.catalog(query: ""); XCTFail("Expected backoff") }
        catch APIError.retryDeferred(let until) { XCTAssertGreaterThan(until, Date()) }
        let attemptsBefore = await transport.refreshAttempts
        XCTAssertEqual(attemptsBefore.count, 1)
        try await Task.sleep(for: .seconds(2.6))
        _ = try await restored.catalog(query: "")
        let attempts = await transport.refreshAttempts
        XCTAssertEqual(attempts.map { $0.0 }, ["home.test", "public.test"])
        XCTAssertEqual(attempts[0].1, attempts[1].1, "Lost responses must retain the durable attempt identifier across origins")
    }
    func testOldCredentialDecodesWithoutNewFields() throws {
        let saved = Credential(endpoint: "https://public.test", serverId: "test", tokens: TokenPair(accessToken: "a", refreshToken: "r", expiresIn: 900, refreshExpiresIn: 9000, sessionId: "s"))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        fields.removeValue(forKey: "homeEndpoint"); fields.removeValue(forKey: "serverPublicKey")
        let restored = try JSONDecoder().decode(Credential.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(restored.homeEndpoint)
        XCTAssertNil(restored.serverPublicKey)
        XCTAssertEqual(restored.accessExpires, saved.accessExpires)
    }
}

actor ProofTransport: HTTPTransport {
    nonisolated let key = P256.Signing.PrivateKey()
    let wrongHome: Bool
    let replayHome: Bool
    private var publicOffline = false
    private var failHome = false
    private var homeOffline = false
    private var proofFailure: Int?
    private var artworkFailure = false
    private var catalogFailure = false
    private var catalogResponse: HTTPResult?
    private var holdCatalog = false
    private var catalogContinuation: CheckedContinuation<Void, Never>?
    var catalogWaiting: Bool { catalogContinuation != nil }
    func holdNextCatalogFailure() { holdCatalog = true }
    func releaseCatalogFailure() { catalogContinuation?.resume(); catalogContinuation = nil }
    func setCatalogResponse(_ value: HTTPResult?) { catalogResponse = value }
    func setCatalogFailure(_ value: Bool) { catalogFailure = value }
    private var holdProof = false
    private var proofContinuation: CheckedContinuation<Void, Never>?
    var proofWaiting: Bool { proofContinuation != nil }
    func holdNextProof() { holdProof = true }
    func releaseProof() { proofContinuation?.resume(); proofContinuation = nil }
    func setProofFailure(_ status: Int?) { proofFailure = status }
    func setArtworkFailure() { artworkFailure = true }
    var homeProofs = 0
    var publicProofs = 0
    var refreshAttempts: [(String, String)] = []
    func setHomeOffline(_ offline: Bool) { homeOffline = offline }
    func setPublicOffline(_ offline: Bool) { publicOffline = offline }
    func failAuthenticatedHome() { failHome = true }
    var credentialHosts: [String] = []
    init(wrongHome: Bool = false, replayHome: Bool = false) { self.wrongHome = wrongHome; self.replayHome = replayHome }
    func disablePublic() { publicOffline = true }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let host = request.url!.host!
        if host == "home.test", request.url!.path.hasSuffix("server-proof") { homeProofs += 1 }
        if homeOffline, host == "home.test" { throw URLError(.cannotConnectToHost) }
        if publicOffline, host == "public.test" { throw URLError(.notConnectedToInternet) }
        if request.url!.path.hasSuffix("capabilities") {
            return try result(["server_id": "test", "server_public_key": key.publicKey.derRepresentation.base64EncodedString(), "features": ["refresh_recovery_v1", "rotating_refresh", "native_media_manifest_v1", "native_catalog_v1", "native_playback_v1"]])
        }
        if request.url!.path.hasSuffix("server-proof") {
            if holdProof { holdProof = false; await withCheckedContinuation { proofContinuation = $0 } }
            if host == "public.test" { publicProofs += 1 }
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            if let proofFailure { return HTTPResult(status:proofFailure,data:Data("<html>temporarily unavailable</html>".utf8)) }
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String])
            let nonce = host == "home.test" && replayHome ? String(repeating: "0", count: 64) : input["nonce"]!
            let signer = host == "home.test" && wrongHome ? P256.Signing.PrivateKey() : key
            let signature = try signer.signature(for: Data("arrify-server-proof-v1\ntest\n\(nonce)".utf8))
            return try result(["server_id": "test", "nonce": nonce, "signature": signature.derRepresentation.base64EncodedString()])
        }
        credentialHosts.append(host)
        if request.url!.path.hasSuffix("catalog"), holdCatalog {
            holdCatalog = false
            await withCheckedContinuation { catalogContinuation = $0 }
            throw URLError(.timedOut)
        }
        if catalogFailure, request.url!.path.hasSuffix("catalog") { throw URLError(.timedOut) }
        if request.url!.path.hasSuffix("catalog"), let catalogResponse { return catalogResponse }
        if artworkFailure, request.url!.path.hasPrefix("/api/v1/artwork/") { throw URLError(.timedOut) }
        if request.url!.path.hasSuffix("refresh") {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String])
            refreshAttempts.append((host, body["attempt_id"]!))
        }
        if failHome, host == "home.test" { throw URLError(.networkConnectionLost) }
        if request.url!.path.hasSuffix("catalog") { return try result(["revision": "v1", "items": []]) }
        return try result(["access_token": "access", "refresh_token": "refresh", "expires_in": 900, "refresh_expires_in": 9000, "session_id": "session"])
    }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {}
    private func result(_ value: [String: Any]) throws -> HTTPResult { HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value)) }
}
