import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class RemoteMediaEndpointTests: XCTestCase {
    func testNativeSessionsUsePublicOriginWhileOrdinaryRequestsKeepVerifiedHome() async throws {
        let transport = RemoteGrantEndpointTransport()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let before = await client.connection()
        XCTAssertTrue(before.home)
        for (kind, session) in [("music", ""), ("audiobook", "book-session")] {
            let (grant, endpoint) = try await client.createRemoteMedia(id: UUID().uuidString,
                owner: "owner", epoch: 3, nonce: "one-use-nonce", proof: "local-proof",
                kind: kind, sessionID: session)
            XCTAssertEqual(endpoint, "https://public.test:9443")
            XCTAssertEqual(grant.grant, "scoped-grant")
        }
        _ = try await client.catalog(query: "still-local")
        let after = await client.connection()
        XCTAssertEqual(after.address, before.address)
        XCTAssertTrue(after.home && after.connected)
        let hosts = await transport.fallback.credentialHosts
        XCTAssertEqual(hosts.last, "home.test", "Only the native session handoff changes origin")
        let requests = await transport.grants
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "home.test" })
        for (request, kind) in zip(requests, ["music", "audiobook"]) {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["kind"] as? String, kind)
            XCTAssertEqual(body["transport"] as? String, "nowplaying")
            XCTAssertEqual(body["nonce"] as? String, "one-use-nonce")
            XCTAssertEqual(body["proof"] as? String, "local-proof")
            XCTAssertEqual(body["session_id"] as? String, kind == "music" ? "" : "book-session")
        }
    }

    func testLiveActivityRetainsSelectedHomeOrigin() async throws {
        let transport = RemoteGrantEndpointTransport()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let (_, endpoint) = try await client.createRemoteMedia(id: "legacy", owner: "owner",
            epoch: 3, nonce: "nonce", proof: "proof", transport: "liveactivity")
        XCTAssertEqual(endpoint, "https://home.test")
        let state = await client.connection()
        XCTAssertTrue(state.home && state.connected)
    }

    func testLogoutDuringGrantCreationCannotExportOldGrant() async throws {
        let transport = RemoteGrantEndpointTransport()
        let client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        await transport.holdGrant()
        let pending = Task {
            try await client.createRemoteMedia(id: "old", owner: "owner", epoch: 3,
                nonce: "nonce", proof: "proof")
        }
        defer { pending.cancel(); Task { await transport.releaseGrant() } }
        for _ in 0..<400 {
            if await transport.grantWaiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await transport.grantWaiting
        XCTAssertTrue(waiting)
        await client.logout()
        try await login(client)
        await transport.releaseGrant()
        do {
            _ = try await pending.value
            XCTFail("An old session's grant must not escape into a replacement login")
        } catch is CancellationError {}
        let requests = await transport.grants
        XCTAssertEqual(requests.count, 1, "An already-sent grant creation must not be replayed")
    }

    private func login(_ client: APIClient) async throws {
        try await client.login(endpoint: "https://public.test:9443", homeEndpoint: "https://home.test",
            username: "fixture", password: "fixture", deviceName: "test")
    }
}

private actor RemoteGrantEndpointTransport: HTTPTransport {
    let fallback = ProofTransport()
    private(set) var grants: [URLRequest] = []
    private var hold = false
    private var continuation: CheckedContinuation<Void, Never>?
    var grantWaiting: Bool { continuation != nil }
    func holdGrant() { hold = true }
    func releaseGrant() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url?.path == "/api/v1/native/remote-media" else {
            return try await fallback.send(request)
        }
        grants.append(request)
        if hold {
            hold = false
            await withCheckedContinuation { continuation = $0 }
        }
        return HTTPResult(status: 200, data: Data(#"{"grant":"scoped-grant","expires":4102444800}"#.utf8))
    }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {}
}
