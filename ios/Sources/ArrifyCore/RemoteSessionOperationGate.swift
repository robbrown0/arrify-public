import Foundation

/// MainActor isolates fields, but an await still permits reentrancy. Serialize
/// native session mutations so update/primary/end cannot overlap on one handle.
@MainActor public final class RemoteSessionOperationGate {
    private var tail: Task<Void, Never>?
    private var identity = UUID()
    public init() {}

    public func run(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let previous = tail
        let token = UUID(); identity = token
        let current = Task { @MainActor in
            await previous?.value
            try Task.checkCancellation()
            try await operation()
        }
        tail = Task { @MainActor in _ = try? await current.value }
        defer { if identity == token { tail = nil } }
        try await withTaskCancellationHandler {
            try await current.value
        } onCancel: { current.cancel() }
    }
}
