import XCTest
import CryptoKit
@testable import ArrifyCore

final class MediaTransferObservationTests: XCTestCase {
    func testRetainedPartialFailureRecordsHealthWithoutStartingAlternateRequests() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let url = URL(string: "https://home.test/api/v1/stream/fixture")!
        let old = try await client.beginMediaTransfer(url)
        _ = try await client.catalog(query: "newer-success")
        let newer = await client.connection(), proofsBefore = await transport.publicProofs
        try await client.recordMediaTransferFailure(old, evidence: .transportFailure)
        let afterStale = await client.connection()
        XCTAssertEqual(afterStale, newer)
        let current = try await client.beginMediaTransfer(url)
        try await client.recordMediaTransferFailure(current, evidence: .transportFailure)
        let afterCurrent = await client.connection(), proofsAfter = await transport.publicProofs
        XCTAssertFalse(afterCurrent.connected)
        XCTAssertTrue(afterCurrent.home)
        XCTAssertEqual(proofsAfter, proofsBefore, "Recording actual evidence must not discard a partial by starting alternate proof")
    }
    private func waitForProof(_ transport: ProofTransport) async throws {
        for _ in 0..<200 {
            if await transport.proofWaiting { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected held alternate verification")
    }
    private func login(_ client: APIClient) async throws {
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test",
                               username: "fixture", password: "fixture", deviceName: "test")
    }
    func testOldTransferFailureCannotOverwriteNewer200ButCanSelectVerifiedAlternate() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let original = URL(string: "https://home.test/api/v1/stream/fixture?token=fixture")!
        // Admission precedes the held old GET. Its outcome has not happened yet.
        let transfer = try await client.beginMediaTransfer(original)
        _ = try await client.catalog(query: "newer-success")
        let newer = await client.connection()
        XCTAssertTrue(newer.connected)
        XCTAssertFalse(newer.degraded)
        await transport.holdNextProof()
        let alternate = Task {
            try await client.alternateMediaURL(original, evidence: .transportFailure, transfer: transfer)
        }
        defer { alternate.cancel(); Task { await transport.releaseProof() } }
        try await waitForProof(transport)
        let during = await client.connection()
        XCTAssertEqual(during, newer, "Old failed GET must not replace newer successful reachability")
        await transport.releaseProof()
        let replacement = try await alternate.value
        XCTAssertEqual(replacement?.host, "public.test", "Ignoring stale health must not disable current verified fallback")
        XCTAssertEqual(replacement?.path, original.path)
        XCTAssertEqual(replacement?.query, original.query)
    }
    func testCurrentTransferFailureStillMarksOfflineDuringAlternateVerification() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let original = URL(string: "https://home.test/api/v1/stream/fixture")!
        let transfer = try await client.beginMediaTransfer(original)
        await transport.holdNextProof()
        let alternate = Task {
            try await client.alternateMediaURL(original, evidence: .transportFailure, transfer: transfer)
        }
        defer { alternate.cancel(); Task { await transport.releaseProof() } }
        try await waitForProof(transport)
        let during = await client.connection()
        XCTAssertFalse(during.connected)
        XCTAssertTrue(during.degraded)
        await transport.releaseProof()
        let replacement = try await alternate.value
        XCTAssertEqual(replacement?.host, "public.test")
    }
    func testOldAccountTransferAtSameOriginsCannotChangeReplacementHealthOrStartFallback() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let original = URL(string: "https://home.test/api/v1/stream/fixture")!
        let obsolete = try await client.beginMediaTransfer(original)
        await client.logout()
        try await login(client)
        let before = await client.connection()
        let proofs = await transport.publicProofs
        do {
            _ = try await client.alternateMediaURL(original, evidence: .transportFailure, transfer: obsolete)
            XCTFail("Old account transfer must be cancelled before health/advisory mutation")
        } catch is CancellationError {}
        let after = await client.connection()
        let finalProofs = await transport.publicProofs
        XCTAssertEqual(after, before)
        XCTAssertEqual(finalProofs, proofs)
    }
    func testEvidenceWithoutStartTokenAndWrongOriginTokenFailBeforeHealthChanges() async throws {
        let transport = ProofTransport(), client = APIClient(transport: transport, store: MemoryStore())
        try await login(client)
        let home = URL(string: "https://home.test/api/v1/stream/fixture")!
        let primary = URL(string: "https://public.test/api/v1/stream/fixture")!
        let token = try await client.beginMediaTransfer(home)
        let before = await client.connection()
        do {
            _ = try await client.alternateMediaURL(home, evidence: .transportFailure)
            XCTFail("Historical evidence without a start token must not receive a fresh health ticket")
        } catch APIError.invalidResponse {}
        do {
            _ = try await client.alternateMediaURL(primary, evidence: .transportFailure, transfer: token)
            XCTFail("The home token cannot attribute evidence to the public origin")
        } catch APIError.invalidResponse {}
        let after = await client.connection()
        XCTAssertEqual(after, before)
    }
}
