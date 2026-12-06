import Foundation

/// One bounded admission gate for supporting reads. Playback/auth bypass it.
/// The lock protects only small in-memory state; callbacks never run under it.
final class SupportingWorkGate: @unchecked Sendable {
    enum Failure: Error { case capacity, preempted }
    fileprivate enum Revocation { case priority, reset, cancelled, finished }
    fileprivate final class State: @unchecked Sendable {
        let id: UUID, generation: UUID
        var reason: Revocation?
        var sent = false
        var cancel: (@Sendable () -> Void)?
        init(id: UUID, generation: UUID) { self.id = id; self.generation = generation }
    }
    final class Lease: @unchecked Sendable {
        private weak var gate: SupportingWorkGate?
        private let state: State
        fileprivate init(gate: SupportingWorkGate, state: State) { self.gate = gate; self.state = state }
        var revokedForPriority: Bool { gate?.lock.withLock { state.reason == .priority } ?? false }
        func checkValid() throws {
            try Task.checkCancellation()
            guard let gate else { throw CancellationError() }
            try gate.lock.withLock {
                guard state.reason == nil, gate.generation == state.generation,
                      gate.active[state.id] === state else { throw Failure.preempted }
            }
        }
        var hasSent: Bool { gate?.lock.withLock { state.sent } ?? true }
        func markSending() throws {
            try Task.checkCancellation()
            guard let gate else { throw CancellationError() }
            try gate.lock.withLock {
                guard state.reason == nil, gate.generation == state.generation,
                      gate.active[state.id] === state else { throw Failure.preempted }
                state.sent = true
            }
        }
        func setCancellation(_ cancel: @escaping @Sendable () -> Void) {
            guard let gate else { cancel(); return }
            let rejected = gate.lock.withLock {
                guard state.reason == nil, gate.generation == state.generation,
                      gate.active[state.id] === state else { return true }
                state.cancel = cancel; return false
            }
            if rejected { cancel() }
        }
        func finish() { gate?.finish(state) }
        deinit { finish() }
    }
    private struct Waiter {
        let id: UUID, generation: UUID
        let continuation: CheckedContinuation<Lease, any Error>
    }
    private let lock = NSLock()
    private let capacity: Int
    private var generation = UUID()
    private var priority: UUID?
    private var active: [UUID: State] = [:]
    private var waiters: [Waiter] = []
    init(capacity: Int = 64) { precondition(capacity > 0); self.capacity = capacity }

    func reset(to generation: UUID) {
        let retired = lock.withLock { () -> ([Waiter], [@Sendable () -> Void]) in
            self.generation = generation; priority = nil
            let waiting = waiters; waiters = []
            let callbacks = active.values.compactMap { state -> (@Sendable () -> Void)? in
                state.reason = .reset; let callback = state.cancel; state.cancel = nil; return callback
            }
            return (waiting, callbacks)
        }
        retired.0.forEach { $0.continuation.resume(throwing: CancellationError()) }
        retired.1.forEach { $0() }
    }
    func begin(_ token: UUID) {
        let callbacks = lock.withLock { () -> [@Sendable () -> Void] in
            priority = token
            return active.values.compactMap { state in
                guard state.reason == nil else { return nil }
                state.reason = .priority; let callback = state.cancel; state.cancel = nil; return callback
            }
        }
        callbacks.forEach { $0() }
    }
    func end(_ token: UUID) {
        let ready = lock.withLock { () -> [(CheckedContinuation<Lease, any Error>, Lease)] in
            guard priority == token else { return [] }
            priority = nil; return admitWaiting()
        }
        ready.forEach { $0.0.resume(returning: $0.1) }
    }
    func acquire(generation: UUID) async throws -> Lease {
        let id = UUID()
        let lease = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Lease, any Error>) in
                let result = lock.withLock { () -> Result<Lease, any Error>? in
                    guard !Task.isCancelled, self.generation == generation else { return .failure(CancellationError()) }
                    guard active.count + waiters.count < capacity else { return .failure(Failure.capacity) }
                    if priority != nil {
                        waiters.append(Waiter(id: id, generation: generation, continuation: continuation)); return nil
                    }
                    let state = State(id: id, generation: generation); active[id] = state
                    return .success(Lease(gate: self, state: state))
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: { self.cancelAcquisition(id) }
        if Task.isCancelled { lease.finish(); throw CancellationError() }
        return lease
    }
    private func cancelAcquisition(_ id: UUID) {
        let retired = lock.withLock { () -> (CheckedContinuation<Lease, any Error>?, (@Sendable () -> Void)?) in
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                return (waiters.remove(at: index).continuation, nil)
            }
            guard let state = active[id] else { return (nil, nil) }
            state.reason = .cancelled; let callback = state.cancel; state.cancel = nil
            return (nil, callback)
        }
        retired.0?.resume(throwing: CancellationError()); retired.1?()
    }
    private func finish(_ state: State) {
        let ready = lock.withLock { () -> [(CheckedContinuation<Lease, any Error>, Lease)] in
            guard active[state.id] === state else { return [] }
            active.removeValue(forKey: state.id); state.cancel = nil
            if state.reason == nil { state.reason = .finished }
            return admitWaiting()
        }
        ready.forEach { $0.0.resume(returning: $0.1) }
    }
    /// Called with lock held. Issued leases are registered BEFORE wakeup, so
    /// another Play can invalidate them before their caller starts auth/network.
    private func admitWaiting() -> [(CheckedContinuation<Lease, any Error>, Lease)] {
        guard priority == nil else { return [] }
        var ready: [(CheckedContinuation<Lease, any Error>, Lease)] = []
        while !waiters.isEmpty, active.count < capacity {
            let waiter = waiters.removeFirst()
            let state = State(id: waiter.id, generation: waiter.generation); active[state.id] = state
            ready.append((waiter.continuation, Lease(gate: self, state: state)))
        }
        return ready
    }
    var counts: (active: Int, waiting: Int) { lock.withLock { (active.count, waiters.count) } }
}
