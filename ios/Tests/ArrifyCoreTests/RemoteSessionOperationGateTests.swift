import XCTest
@testable import ArrifyCore

final class RemoteSessionOperationGateTests: XCTestCase {
    @MainActor func testEndWaitsForInFlightUpdateAndFailureDoesNotPoisonNextOperation() async throws {
        let gate = RemoteSessionOperationGate()
        var release: CheckedContinuation<Void, Never>?
        var order: [String] = []
        let update = Task { try await gate.run {
            order.append("update")
            await withCheckedContinuation { release = $0 }
            order.append("failed")
            throw CancellationError()
        } }
        while release == nil { await Task.yield() }
        let end = Task { try await gate.run { order.append("end") } }
        await Task.yield()
        XCTAssertEqual(order, ["update"])
        release?.resume()
        _ = try? await update.value
        try await end.value
        XCTAssertEqual(order, ["update", "failed", "end"])
        try await gate.run { order.append("new-session") }
        XCTAssertEqual(order.last, "new-session")
    }

    @MainActor func testCancelledQueuedOperationCannotMutateSession() async throws {
        let gate = RemoteSessionOperationGate()
        var release: CheckedContinuation<Void, Never>?
        var mutated = false
        let first = Task { try await gate.run { await withCheckedContinuation { release = $0 } } }
        while release == nil { await Task.yield() }
        let stale = Task { try await gate.run { mutated = true } }
        await Task.yield(); stale.cancel(); release?.resume()
        try await first.value
        do { try await stale.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertFalse(mutated)
        try await gate.run { mutated = true }
        XCTAssertTrue(mutated)
    }
}
