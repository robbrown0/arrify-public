import XCTest
import CryptoKit
@testable import ArrifyCore

private final class MediaRouteEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return values }
}

final class MediaRouteReconsiderationTests: XCTestCase {
    private func waitForProof(_ transport: ProofTransport) async throws {
        for _ in 0..<200 {
            if await transport.proofWaiting { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected a held alternate identity probe")
    }
    private func reconsider(_ router: ServerRouter, _ endpoint: Endpoint) async {
        let observation = await router.beginObservation()
        await router.reconsiderMediaRoute(endpoint, observation: observation)
    }
    private func configuredRouter(_ transport: ProofTransport) async throws -> ServerRouter {
        let router = ServerRouter(transport: transport)
        await router.configure(primary: try Endpoint("https://public.test"), home: try Endpoint("https://home.test"),
                               id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        return router
    }

    func testMediaReconsiderationKeepsReachabilityWhileAlternateProbeIsHeld() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        let events = MediaRouteEvents()
        await client.setConnectionEvents { events.append($0) }
        let original = URL(string: "https://home.test/api/v1/stream/fixture?token=fixture")!
        let before = await client.connection()
        await transport.holdNextProof()
        let alternate = Task { try await client.alternateMediaURL(original) }
        try await waitForProof(transport)
        let held = await client.connection()
        XCTAssertEqual(held, before, "AVPlayer no-progress is not failed URLSession reachability evidence")
        XCTAssertTrue(events.snapshot().contains { $0.contains("stage=media-retry") })
        XCTAssertFalse(events.snapshot().contains { $0.contains("stage=transport") || $0.contains("connected=false") })
        await transport.releaseProof()
        let url = try await alternate.value
        XCTAssertEqual(url?.host, "public.test")
        XCTAssertEqual(url?.path, original.path)
        XCTAssertEqual(url?.query, original.query)
        let final = await client.connection()
        XCTAssertTrue(final.connected)
        XCTAssertFalse(final.home)
    }

    func testActualAlternateProbeFailureDoesNotLeaveStaleGreenStatus() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        await self.reconsider(router, try Endpoint("https://home.test"))
        await transport.holdNextProof()
        let alternate = Task { try await router.selected() }
        try await waitForProof(transport)
        await transport.setProofFailure(503)
        await transport.releaseProof()
        do { _ = try await alternate.value; XCTFail("Failed proof cannot select an endpoint") } catch {}
        let status = await router.snapshot()
        XCTAssertFalse(status.connected, "An actual failed verification must replace earlier reachability")
    }

    func testActualTransportFailureRemainsVisibleDuringMediaReconsideration() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        let home = try Endpoint("https://home.test")
        let observation = await router.beginObservation()
        await router.failed(home, observation: observation)
        await reconsider(router, home)
        let status = await router.snapshot()
        XCTAssertFalse(status.connected)
        XCTAssertTrue(status.degraded)
    }

    func testOlderAlternateFailureCannotOverwriteNewerSuccessfulRequest() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        let home = try Endpoint("https://home.test")
        await reconsider(router, home)
        await transport.holdNextProof()
        let alternate = Task { try await router.selected() }
        try await waitForProof(transport)
        let newer = await router.beginObservation()
        await router.observed(home, seconds: 0.1, statusCode: 200, observation: newer)
        await transport.setProofFailure(503)
        await transport.releaseProof()
        do { _ = try await alternate.value; XCTFail("Expected failed proof") } catch {}
        let status = await router.snapshot()
        XCTAssertTrue(status.connected)
        XCTAssertTrue(status.home)
    }

    func testReplacementConfigurationFencesHeldAlternateProbe() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        await self.reconsider(router, try Endpoint("https://home.test"))
        await transport.holdNextProof()
        let alternate = Task { try await router.selected() }
        try await waitForProof(transport)
        await router.configure(primary: try Endpoint("https://replacement.test"), home: nil, id: "test", key: nil)
        await transport.releaseProof()
        do { _ = try await alternate.value; XCTFail("Old proof must be cancelled") } catch is CancellationError {}
        let status = await router.snapshot()
        XCTAssertEqual(status.address, "https://replacement.test")
        XCTAssertFalse(status.connected)
    }

    func testLogoutFencesHeldAlternateMediaURL() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        await transport.holdNextProof()
        let alternate = Task { try await client.alternateMediaURL(URL(string: "https://home.test/api/v1/stream/fixture")!) }
        try await waitForProof(transport)
        await client.logout()
        await transport.releaseProof()
        do { _ = try await alternate.value; XCTFail("Signed-out request cannot return an alternate media URL") } catch is CancellationError {}
        let status = await client.connection()
        XCTAssertNil(status.address)
        XCTAssertFalse(status.connected)
    }

    func testUnconfiguredOriginCannotTriggerFallbackOrChangeHealth() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "test", password: "test", deviceName: "test")
        let before = await client.connection()
        let proofs = await transport.publicProofs
        let unconfigured = try await client.alternateMediaURL(URL(string: "https://unconfigured.test/api/v1/stream/fixture")!)
        let insecure = try await client.alternateMediaURL(URL(string: "http://home.test/api/v1/stream/fixture")!)
        XCTAssertNil(unconfigured)
        XCTAssertNil(insecure)
        let after = await client.connection()
        let finalProofs = await transport.publicProofs
        XCTAssertEqual(after, before)
        XCTAssertEqual(finalProofs, proofs)
    }

    func testCancelledAdvisoryCannotInvalidateVerifiedRoute() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        let before = await transport.homeProofs
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let observation = await router.beginObservation()
            await router.reconsiderMediaRoute(try Endpoint("https://home.test"), observation: observation)
        }
        try await cancelled.value
        _ = try await router.selected()
        let after = await transport.homeProofs
        XCTAssertEqual(after, before)
    }

    func testOldAdvisoryCannotInvalidateReplacementAccountAtSameOrigins() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        let home = try Endpoint("https://home.test")
        let obsolete = await router.beginObservation()
        await router.reset()
        await router.configure(primary: try Endpoint("https://public.test"), home: home,
                               id: "test", key: transport.key.publicKey.derRepresentation.base64EncodedString())
        _ = try await router.selected()
        let before = await router.snapshot()
        let homeProofs = await transport.homeProofs
        let publicProofs = await transport.publicProofs
        await router.reconsiderMediaRoute(home, observation: obsolete)
        let selected = try await router.selected()
        let after = await router.snapshot()
        let finalHomeProofs = await transport.homeProofs
        let finalPublicProofs = await transport.publicProofs
        XCTAssertEqual(selected.url, home.url)
        XCTAssertEqual(after, before)
        XCTAssertEqual(finalHomeProofs, homeProofs, "An old account's advisory cannot expire current selection")
        XCTAssertEqual(finalPublicProofs, publicProofs, "An old advisory cannot suppress the replacement account's home route")
    }

    func testOldAdvisoryCannotSupersedeNewerReachabilityEvidence() async throws {
        let transport = ProofTransport(), router = try await configuredRouter(transport)
        let home = try Endpoint("https://home.test")
        let obsolete = await router.beginObservation()
        let newer = await router.beginObservation()
        await router.observed(home, seconds: 0.1, statusCode: 200, observation: newer)
        let before = await router.snapshot()
        let homeProofs = await transport.homeProofs
        let publicProofs = await transport.publicProofs
        await router.reconsiderMediaRoute(home, observation: obsolete)
        let selected = try await router.selected()
        let after = await router.snapshot()
        let finalHomeProofs = await transport.homeProofs
        let finalPublicProofs = await transport.publicProofs
        XCTAssertEqual(selected.url, home.url)
        XCTAssertEqual(after, before)
        XCTAssertEqual(finalHomeProofs, homeProofs)
        XCTAssertEqual(finalPublicProofs, publicProofs)
    }

}
