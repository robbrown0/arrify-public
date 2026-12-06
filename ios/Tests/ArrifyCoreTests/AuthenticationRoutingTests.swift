import XCTest
import CryptoKit
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class AuthenticationRoutingTests: XCTestCase {
    func testOlderLoginCapabilitiesCannotRouteNewAccountCredentialsToItsServer() async throws {
        let entered = expectation(description: "Old server capabilities are held")
        let transport = HeldLoginCapabilitiesTransport(entered: entered)
        let store = MemoryStore(), client = APIClient(transport: transport, store: store)
        let obsolete = Task {
            try await client.login(endpoint: "https://old.test", username: "old", password: "fixture", deviceName: "test")
        }
        defer { obsolete.cancel(); Task { await transport.releaseOldCapabilities() } }
        await fulfillment(of: [entered], timeout: 3)

        try await client.login(endpoint: "https://new.test", username: "new", password: "fixture", deviceName: "test")
        _ = try await client.catalog(query: "before-old-completion")
        let savedBefore = try await store.load()
        let connectionBefore = await client.connection()
        XCTAssertEqual(savedBefore?.endpoint, "https://new.test")
        XCTAssertEqual(connectionBefore.address, "https://new.test")

        await transport.releaseOldCapabilities()
        do { try await obsolete.value; XCTFail("The superseded login must be cancelled") }
        catch is CancellationError {}
        _ = try await client.catalog(query: "after-old-completion")

        let savedAfter = try await store.load()
        let connectionAfter = await client.connection()
        let authorized = await transport.authorizedRequests
        let sessionHosts = await transport.sessionHosts
        XCTAssertEqual(savedAfter?.endpoint, savedBefore?.endpoint)
        XCTAssertEqual(savedAfter?.tokens.accessToken, savedBefore?.tokens.accessToken)
        XCTAssertEqual(savedAfter?.tokens.refreshToken, savedBefore?.tokens.refreshToken)
        XCTAssertEqual(connectionAfter, connectionBefore)
        XCTAssertEqual(sessionHosts, ["new.test"], "An old capabilities result must not send the old password")
        XCTAssertEqual(authorized.count, 2)
        XCTAssertTrue(authorized.allSatisfy { $0.host == "new.test" && $0.bearer == "Bearer access-new.test" },
                      "The newer account's bearer must never reach the old server, even after its late completion")
    }

    func testCancelledLoginCapabilitiesCannotConfigureRouterOrSendPassword() async throws {
        let entered = expectation(description: "Cancelled login capabilities remain in flight")
        let transport = HeldLoginCapabilitiesTransport(entered: entered)
        let store = MemoryStore(), client = APIClient(transport: transport, store: store)
        let login = Task {
            try await client.login(endpoint: "https://old.test", username: "old", password: "fixture", deviceName: "test")
        }
        defer { login.cancel(); Task { await transport.releaseOldCapabilities() } }
        await fulfillment(of: [entered], timeout: 3)
        login.cancel()
        await transport.releaseOldCapabilities()
        do { try await login.value; XCTFail("A cancelled login cannot proceed after capabilities complete") }
        catch is CancellationError {}

        let status = await client.connection(), saved = try await store.load()
        let sessionHosts = await transport.sessionHosts, proofs = await transport.proofHosts
        XCTAssertNil(saved)
        XCTAssertNil(status.address)
        XCTAssertFalse(status.connected)
        XCTAssertTrue(sessionHosts.isEmpty)
        XCTAssertTrue(proofs.isEmpty, "A cancelled capabilities completion cannot start shared route selection")
    }

    func testLogoutDuringLoginCapabilitiesCannotResurrectRoutingOrCredentials() async throws {
        let entered = expectation(description: "Login capabilities outlive logout")
        let transport = HeldLoginCapabilitiesTransport(entered: entered)
        let store = MemoryStore(), client = APIClient(transport: transport, store: store)
        let obsolete = Task {
            try await client.login(endpoint: "https://old.test", username: "old", password: "fixture", deviceName: "test")
        }
        defer { obsolete.cancel(); Task { await transport.releaseOldCapabilities() } }
        await fulfillment(of: [entered], timeout: 3)
        await client.logout()
        await transport.releaseOldCapabilities()
        do { try await obsolete.value; XCTFail("Signing out must invalidate the suspended login") }
        catch is CancellationError {}
        do { _ = try await client.catalog(query: "signed-out"); XCTFail("Logout must remain effective") }
        catch APIError.signInRequired {}

        let saved = try await store.load(), status = await client.connection()
        let sessionHosts = await transport.sessionHosts, proofs = await transport.proofHosts
        XCTAssertNil(saved)
        XCTAssertNil(status.address)
        XCTAssertFalse(status.connected)
        XCTAssertTrue(sessionHosts.isEmpty)
        XCTAssertTrue(proofs.isEmpty)
    }
}

private actor HeldLoginCapabilitiesTransport: HTTPTransport {
    struct AuthorizedRequest: Sendable { let host: String; let bearer: String }
    private let entered: XCTestExpectation
    private let keys = ["old.test": P256.Signing.PrivateKey(), "new.test": P256.Signing.PrivateKey()]
    private var heldOnce = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var authorizedRequests: [AuthorizedRequest] = []
    private(set) var sessionHosts: [String] = []
    private(set) var proofHosts: [String] = []
    init(entered: XCTestExpectation) { self.entered = entered }
    func releaseOldCapabilities() { let old = continuation; continuation = nil; old?.resume() }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let url = try XCTUnwrap(request.url), host = try XCTUnwrap(url.host)
        let key = try XCTUnwrap(keys[host])
        if url.path.hasSuffix("/capabilities") {
            if host == "old.test", !heldOnce {
                heldOnce = true
                // Model a response that already began and ignores task cancellation.
                await withCheckedContinuation { continuation = $0; entered.fulfill() }
            }
            return try result(["server_id": host, "server_public_key": key.publicKey.derRepresentation.base64EncodedString(),
                               "features": ["rotating_refresh", "refresh_recovery_v1", "native_media_manifest_v1", "native_catalog_v1", "native_playback_v1"]])
        }
        if url.path.hasSuffix("/server-proof") {
            proofHosts.append(host)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
            let nonce = try XCTUnwrap(body["nonce"])
            let signature = try key.signature(for: Data("arrify-server-proof-v1\n\(host)\n\(nonce)".utf8))
            return try result(["server_id": host, "nonce": nonce, "signature": signature.derRepresentation.base64EncodedString()])
        }
        if url.path.hasSuffix("/sessions"), request.httpMethod == "POST" {
            sessionHosts.append(host)
            return try result(["access_token": "access-" + host, "refresh_token": "refresh-" + host,
                               "expires_in": 3600, "refresh_expires_in": 86400, "session_id": "session-" + host])
        }
        if let bearer = request.value(forHTTPHeaderField: "Authorization") {
            authorizedRequests.append(.init(host: host, bearer: bearer))
        }
        if url.path.hasSuffix("/catalog") { return try result(["revision": "fixture", "items": []]) }
        if url.path.hasSuffix("/revoke") { return try result(["ok": true]) }
        throw APIError.invalidResponse
    }
    private func result(_ value: [String: Any]) throws -> HTTPResult {
        HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value))
    }
}
