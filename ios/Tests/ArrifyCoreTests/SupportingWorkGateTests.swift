import XCTest
@testable import ArrifyCore

final class SupportingWorkGateTests: XCTestCase {
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    func testReplacementTokenAndStaleEndCannotReleaseWaitingWork() async throws {
        let gate = SupportingWorkGate(), epoch = UUID(), first = UUID(), second = UUID()
        gate.reset(to: epoch); gate.begin(first)
        let waiting = Task { try await gate.acquire(generation: epoch) }
        try await waitFor { gate.counts.waiting == 1 }
        gate.begin(second); gate.end(first)
        XCTAssertEqual(gate.counts.waiting, 1)
        gate.end(second)
        let lease = try await waiting.value
        try lease.markSending(); XCTAssertTrue(lease.hasSent)
        lease.finish(); XCTAssertEqual(gate.counts.active, 0)
    }

    func testPreemptionBeforeAndAfterCancellationRegistrationCannotSend() async throws {
        let gate = SupportingWorkGate(), epoch = UUID(), token = UUID()
        gate.reset(to: epoch)
        let first = try await gate.acquire(generation: epoch)
        let cancelled = expectation(description: "Active supporting read cancelled")
        first.setCancellation { cancelled.fulfill() }
        gate.begin(token)
        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertTrue(first.revokedForPriority)
        XCTAssertThrowsError(try first.markSending())
        XCTAssertFalse(first.hasSent)
        first.finish(); gate.end(token)
        let second = try await gate.acquire(generation: epoch)
        gate.begin(token)
        let late = expectation(description: "Late callback cancelled outside the lock")
        second.setCancellation { _ = gate.counts; late.fulfill() }
        await fulfillment(of: [late], timeout: 1)
        second.finish(); gate.end(token)
        XCTAssertEqual(gate.counts.active, 0)
    }

    func testCancelledWaitAndAccountResetCannotLeakOrWakeOldWork() async throws {
        let gate = SupportingWorkGate(), epoch = UUID(), token = UUID()
        gate.reset(to: epoch); gate.begin(token)
        let cancelled = Task { try await gate.acquire(generation: epoch) }
        try await waitFor { gate.counts.waiting == 1 }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled waiter was admitted") } catch is CancellationError {}
        XCTAssertEqual(gate.counts.waiting, 0)
        let old = Task { try await gate.acquire(generation: epoch) }
        try await waitFor { gate.counts.waiting == 1 }
        let replacement = UUID(); gate.reset(to: replacement)
        do { _ = try await old.value; XCTFail("Old account work was admitted") } catch is CancellationError {}
        gate.end(token)
        do { _ = try await gate.acquire(generation: epoch); XCTFail("Old epoch was accepted") } catch is CancellationError {}
        let current = try await gate.acquire(generation: replacement)
        try current.checkValid(); current.finish()
    }

    func testCancellationInsensitiveActiveWorkRemainsBoundedUntilItDrains() async throws {
        let gate = SupportingWorkGate(capacity: 2), epoch = UUID(), token = UUID()
        gate.reset(to: epoch)
        let active = try await gate.acquire(generation: epoch)
        try active.markSending(); gate.begin(token)
        let waiting = Task { try await gate.acquire(generation: epoch) }
        try await waitFor { gate.counts.waiting == 1 }
        do { _ = try await gate.acquire(generation: epoch); XCTFail("Exceeded admission capacity") }
        catch SupportingWorkGate.Failure.capacity {}
        XCTAssertEqual(gate.counts.active, 1, "Revocation must not pretend an uncooperative transport has drained")
        XCTAssertTrue(active.hasSent)
        gate.end(token)
        let admitted = try await waiting.value
        active.finish(); admitted.finish()
        XCTAssertEqual(gate.counts.active, 0)
    }
}

final class SupportingWorkAPIIntegrationTests: XCTestCase {
    private func waitFor(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    func testHeldSupportingReadIsPreemptedQuietlyWhileCurrentPlaybackAndMutationBypass() async throws {
        let transport = PriorityProbeTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        await transport.holdCatalog()
        let catalog = Task { try await client.catalog(query: "") }
        defer { catalog.cancel() }
        try await waitFor { await transport.catalogHeld }
        let token = UUID(); client.beginPlaybackPriority(token)
        // These requests intentionally return invalid model data; reaching the
        // real transport boundary proves they do not wait behind the held GET.
        _ = try? await client.state()
        _ = try? await client.manifest(deviceId: "fixture", epoch: 1, profile: "original", currentOnly: true)
        _ = try? await client.manifest(deviceId: "fixture", epoch: 1, profile: "original", windowCount: 64, forPlayback: true)
        _ = try? await client.setFavorite(1, liked: true)
        let books = try await client.continueAudiobooks(forPlayback: true)
        XCTAssertTrue(books.isEmpty)
        let windows = await transport.manifestWindows
        XCTAssertEqual(windows, [4, 4], "Explicit successor acquisition must not expand into a 64-file speculative request")
        let paths = await transport.sent
        XCTAssertTrue(paths.contains("GET /api/v1/native/playback"))
        XCTAssertTrue(paths.contains("POST /api/v1/native/playback/manifest"))
        XCTAssertTrue(paths.contains("POST /api/v1/native/favorites"))
        await transport.releaseCatalog()
        try await waitFor { await transport.catalogReturned }
        // The cancelled transport deliberately ignores cancellation. Its old
        // success must not finish the UI read or poison connection health.
        client.endPlaybackPriority(UUID())
        for _ in 0..<10 { await Task.yield() }
        let before = await transport.catalogCount
        XCTAssertEqual(before, 1)
        client.endPlaybackPriority(token)
        let result = try await catalog.value
        XCTAssertTrue(result.items.isEmpty)
        let count = await transport.catalogCount
        XCTAssertEqual(count, 2)
        let connection = await client.connection()
        XCTAssertTrue(connection.connected)
        XCTAssertFalse(connection.degraded)
    }

    func testExplicitSuccessorReceivesShortAdmissionDelayWithoutShorteningRealRateLimit() async throws {
        let transport = PriorityProbeTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        let token = UUID(); client.beginPlaybackPriority(token)
        defer { client.endPlaybackPriority(token) }
        for (status, expected) in [(503, 5.0), (429, 900.0)] {
            await transport.setManifestResponse(HTTPResult(status: status, data: Data(),
                retryAfterSeconds: 900, playbackPriorityDeferred: true))
            let started = Date()
            do {
                _ = try await client.manifest(deviceId: "fixture", epoch: 1, profile: "original", forPlayback: true)
                XCTFail("Expected explicit retry date")
            } catch APIError.retryDeferred(let until) {
                XCTAssertGreaterThanOrEqual(until.timeIntervalSince(started), expected)
                XCTAssertLessThan(until.timeIntervalSinceNow, expected + 1)
            }
            let connection = await client.connection()
            XCTAssertTrue(connection.connected); XCTAssertFalse(connection.degraded)
        }
        let count = await transport.manifestCount
        XCTAssertEqual(count, 2, "Delays are surfaced, never automatically replayed")
    }

    func testSupportingManifestCannotBeReplayedAfterAnAmbiguousSentFailure() async throws {
        let transport = PriorityProbeTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await client.login(endpoint: "https://public.test", username: "test", password: "test", deviceName: "test")
        await transport.holdManifest()
        let manifest = Task { try await client.manifest(deviceId: "fixture", epoch: 1, profile: "original") }
        defer { manifest.cancel() }
        try await waitFor { await transport.manifestHeld }
        let token = UUID(); client.beginPlaybackPriority(token)
        await transport.releaseManifest(); client.endPlaybackPriority(token)
        do { _ = try await manifest.value; XCTFail("Expected original ambiguous transport failure") }
        catch is URLError {}
        let count = await transport.manifestCount
        XCTAssertEqual(count, 1, "A sent POST must not be replayed by priority recovery")
    }
}

private actor PriorityProbeTransport: HTTPTransport {
    private let authentication = ProofTransport()
    var sent: [String] = []
    var catalogCount = 0, manifestCount = 0
    var manifestWindows: [Int] = []
    private var shouldHoldCatalog = false, shouldHoldManifest = false
    private var manifestResponse: HTTPResult?
    func setManifestResponse(_ response: HTTPResult) { manifestResponse = response }
    private var catalogBarrier: CheckedContinuation<Void, Never>?
    private var manifestBarrier: CheckedContinuation<Void, Never>?
    var catalogReturned = false
    var catalogHeld: Bool { catalogBarrier != nil }
    var manifestHeld: Bool { manifestBarrier != nil }
    func holdCatalog() { shouldHoldCatalog = true }
    func holdManifest() { shouldHoldManifest = true }
    func releaseCatalog() { catalogBarrier?.resume(); catalogBarrier = nil }
    func releaseManifest() { manifestBarrier?.resume(); manifestBarrier = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        sent.append((request.httpMethod ?? "GET") + " " + path)
        if path == "/api/v1/native/catalog" {
            catalogCount += 1
            if shouldHoldCatalog {
                shouldHoldCatalog = false
                await withCheckedContinuation { catalogBarrier = $0 }
                catalogReturned = true
            }
            return HTTPResult(status: 200, data: Data(#"{"revision":"fixture","items":[]}"#.utf8))
        }
        if path == "/api/v1/audiobooks/continue" {
            return HTTPResult(status: 200, data: Data(#"{"items":[]}"#.utf8))
        }
        if path == "/api/v1/native/playback/manifest" {
            manifestCount += 1
            if let data = request.httpBody, let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let window = fields["window_count"] as? Int { manifestWindows.append(window) }
            if let manifestResponse { return manifestResponse }
            if shouldHoldManifest {
                shouldHoldManifest = false
                await withCheckedContinuation { manifestBarrier = $0 }
                throw URLError(.timedOut)
            }
        }
        if path == "/api/v1/native/playback" || path == "/api/v1/native/playback/manifest" || path == "/api/v1/native/favorites" {
            return HTTPResult(status: 200, data: Data("{}".utf8))
        }
        return try await authentication.send(request)
    }
    func listeningEvents(_ request: URLRequest, changed: @escaping @Sendable () async -> Void) async throws {}
}
