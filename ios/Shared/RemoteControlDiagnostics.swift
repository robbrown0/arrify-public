import ArrifyCore
import Foundation
import Security

/// Uses only the existing dedicated remote-control group, in a separate item
/// from scoped credentials. No new entitlement or extension credential is added.
/// Best effort: concurrent app/extension writes may lose diagnostic events. This
/// log is never used for authorization, command receipts or replay decisions.
enum RemoteControlDiagnostics {
    private static let writer = RemoteControlDiagnosticWriter()
    static func record(_ event: RemoteDiagnosticRing.Event, latencySeconds: Double? = nil) {
        writer.record(.init(event: event, timestamp: Date().timeIntervalSince1970, latencySeconds: latencySeconds))
    }
    static func export() async -> Data { await writer.export() }
    static func clear() async { await writer.clear() }
}

private final class RemoteControlDiagnosticWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "arrify.remote-diagnostics", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.robnets.arrify.remote-diagnostics",
         kSecAttrAccessGroup as String: "VW3VH2HPTV.com.robnets.arrify.remote-controls",
         kSecAttrAccount as String: "operational-events"]
    }
    private func read() -> Data? {
        var request = query
        request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, data.count <= RemoteDiagnosticRing.maximumBytes else { return nil }
        return data
    }
    private func write(_ data: Data) {
        let values: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(query as CFDictionary, values as CFDictionary) == errSecItemNotFound {
            _ = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
    }
    func record(_ entry: RemoteDiagnosticRing.Entry) {
        let accepted = lock.withLock {
            guard pending < 64 else { return false }; pending += 1; return true
        }
        guard accepted else { return }
        queue.async {
            defer { self.lock.withLock { self.pending -= 1 } }
            let now = Date().timeIntervalSince1970
            var entries = RemoteDiagnosticRing.decode(self.read(), now: now)
            entries.append(entry)
            self.write(RemoteDiagnosticRing.encode(entries, now: now))
        }
    }
    func export() async -> Data {
        await withCheckedContinuation { continuation in
            queue.async {
                let now = Date().timeIntervalSince1970
                let data = RemoteDiagnosticRing.encode(RemoteDiagnosticRing.decode(self.read(), now: now), now: now)
                self.write(data) // Prune expired or malformed persisted entries.
                continuation.resume(returning: data)
            }
        }
    }
    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async { SecItemDelete(self.query as CFDictionary); continuation.resume() }
        }
    }
}
