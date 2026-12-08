import ArrifyCore
import Foundation
import Security

/// Uses only the existing dedicated remote-control group, in a separate item
/// from scoped credentials. No new entitlement or extension credential is added.
/// Best effort: concurrent app/extension writes may lose diagnostic events. This
/// log is never used for authorization, command receipts or replay decisions.
enum RemoteControlDiagnostics {
    private static let writer: RemoteControlDiagnosticWriter = {
        #if DEBUG && targetEnvironment(simulator)
        // The unsigned UI harness has no production shared-Keychain entitlement.
        // Opt in only for this fixture; production and other tests use real storage.
        let environment = ProcessInfo.processInfo.environment
        if environment["ARRIFY_UI_TESTING"] == "1", environment["ARRIFY_UI_DIAGNOSTIC_STORAGE"] == "memory" {
            let storage = RemoteDiagnosticMemoryFixture()
            return RemoteControlDiagnosticWriter(read: { storage.read() }, write: { storage.write($0) }, clear: { storage.clear() })
        }
        #endif
        return RemoteControlDiagnosticWriter()
    }()
    static func record(_ event: RemoteDiagnosticRing.Event, latencySeconds: Double? = nil,
                       process: RemoteDiagnosticRing.Process? = nil, stage: RemoteDiagnosticRing.Stage? = nil,
                       failure: RemoteDiagnosticRing.Failure? = nil) {
        writer.record(.init(event: event, timestamp: Date().timeIntervalSince1970, latencySeconds: latencySeconds,
                            process: process, stage: stage, failure: failure))
    }
    static func failed(_ error: any Error, stage: RemoteDiagnosticRing.Stage,
                       process: RemoteDiagnosticRing.Process, failure: RemoteDiagnosticRing.Failure? = nil,
                       event: RemoteDiagnosticRing.Event = .requestFailed) {
        writer.record(.init(event: event, timestamp: Date().timeIntervalSince1970,
                            process: process, stage: stage, failure: failure ?? .classify(error),
                            detail: .init(error)))
    }
    static func record(_ entry: RemoteDiagnosticRing.Entry) { writer.record(entry) }
    static func export() async -> DiagnosticCollection { await writer.export() }
    static func clear() async { await writer.clear() }
}

final class RemoteControlDiagnosticWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "arrify.remote-diagnostics", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var lastWriteFailed = false
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.robnets.arrify.remote-diagnostics",
         kSecAttrAccessGroup as String: "VW3VH2HPTV.com.robnets.arrify.remote-controls",
         kSecAttrAccount as String: "operational-events"]
    }
    private let readStorage: @Sendable () -> (OSStatus, Data?)
    private let writeStorage: @Sendable (Data) -> OSStatus
    private let clearStorage: @Sendable () -> OSStatus
    init(read: @escaping @Sendable () -> (OSStatus, Data?) = RemoteControlDiagnosticWriter.read,
         write: @escaping @Sendable (Data) -> OSStatus = RemoteControlDiagnosticWriter.write,
         clear: @escaping @Sendable () -> OSStatus = RemoteControlDiagnosticWriter.delete) {
        readStorage = read; writeStorage = write; clearStorage = clear
    }
    static func delete() -> OSStatus { SecItemDelete(query as CFDictionary) }
    static func read() -> (OSStatus, Data?) {
        var request = query
        request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        #if DEBUG && targetEnvironment(simulator)
        if status != errSecSuccess, status != errSecItemNotFound,
           ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" {
            print("Arrify UI diagnostic Keychain read status=\(status)")
        }
        #endif
        return (status, result as? Data)
    }
    static func write(_ data: Data) -> OSStatus {
        let values: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        return status
    }
    private func collect(now: Double) -> DiagnosticCollection {
        guard !lastWriteFailed else { return .init(data: Data(), count: 0, status: .unavailable) }
        let (status, data) = readStorage()
        if status == errSecItemNotFound { return .init(data: Data("[]".utf8), count: 0, status: .empty) }
        guard status == errSecSuccess else { return .init(data: Data(), count: 0, status: .unavailable) }
        guard let data, data.count <= RemoteDiagnosticRing.maximumBytes,
              (try? JSONDecoder().decode([RemoteDiagnosticRing.Entry].self, from: data)) != nil else {
            return .init(data: Data(), count: 0, status: .invalid)
        }
        let entries = RemoteDiagnosticRing.decode(data, now: now)
        return .init(data: RemoteDiagnosticRing.encode(entries, now: now), count: entries.count,
                     status: entries.isEmpty ? .empty : .complete)
    }
    func record(_ entry: RemoteDiagnosticRing.Entry) {
        let accepted = lock.withLock {
            guard pending < 64 else { return false }; pending += 1; return true
        }
        guard accepted else { return }
        queue.async {
            defer { self.lock.withLock { self.pending -= 1 } }
            let now = Date().timeIntervalSince1970
            self.lastWriteFailed = false // Retry storage on a new event; export itself never writes.
            let collection = self.collect(now: now)
            // Never replace an inaccessible/corrupt existing log with a new empty ring.
            guard collection.readable else { return }
            var entries = RemoteDiagnosticRing.decode(collection.data, now: now)
            entries.append(entry)
            self.lastWriteFailed = self.writeStorage(RemoteDiagnosticRing.encode(entries, now: now)) != errSecSuccess
        }
    }
    func export() async -> DiagnosticCollection {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.collect(now: Date().timeIntervalSince1970)) }
        }
    }
    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async {
                let status = self.clearStorage()
                self.lastWriteFailed = status != errSecSuccess && status != errSecItemNotFound
                continuation.resume()
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Stateful per-process persistence for the explicit unsigned UI fixture only.
/// The production ring encoding, collection, export, and share paths still run.
final class RemoteDiagnosticMemoryFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() -> (OSStatus, Data?) {
        lock.withLock {
            guard let data else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }
    func write(_ value: Data) -> OSStatus {
        lock.withLock { data = value }
        return errSecSuccess
    }
    func clear() -> OSStatus {
        lock.withLock { data = nil }
        return errSecSuccess
    }
}
#endif
