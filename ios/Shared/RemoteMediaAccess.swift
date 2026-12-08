import Foundation
import Security
import ArrifyCore

/// Only a revocable, owner-scoped grant crosses the process boundary. Never an
/// account access/refresh token. The grant is not placed in session attributes/APNs.
struct RemoteMediaAccess: Codable, Sendable, Equatable {
    let id: String
    let endpoint: String
    let grant: String
    let expires: Double
    let scope: String
}
enum RemoteMediaVault {
    private static let service = "com.robnets.arrify.remote-controls"
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
         kSecAttrAccessGroup as String:"VW3VH2HPTV.com.robnets.arrify.remote-controls", kSecAttrAccount as String:id]
    }
    static func save(_ value: RemoteMediaAccess) throws {
        let values: [String:Any] = [kSecValueData as String:try JSONEncoder().encode(value),
            kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query(value.id) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(query(value.id).merging(values) { _, new in new } as CFDictionary,nil) == errSecSuccess else { throw URLError(.userAuthenticationRequired) }
        } else if status != errSecSuccess { throw URLError(.userAuthenticationRequired) }
    }
    private static func stored(_ id: String, process: RemoteDiagnosticRing.Process? = nil) throws -> RemoteMediaAccess {
        var q=query(id); q[kSecReturnData as String]=true; q[kSecMatchLimit as String]=kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary,&result)
        guard status == errSecSuccess, let data=result as? Data else {
            if let process {
                let failure: RemoteDiagnosticRing.Failure = status == errSecItemNotFound ? .storageMissing
                    : status == errSecInteractionNotAllowed ? .storageLocked
                    : status == errSecMissingEntitlement || status == errSecAuthFailed ? .storageDenied : .other
                RemoteControlDiagnostics.record(.authorizationFailed, process: process, stage: .grantLoad, failure: failure)
            }
            throw URLError(.userAuthenticationRequired)
        }
        let value: RemoteMediaAccess
        do { value = try JSONDecoder().decode(RemoteMediaAccess.self,from:data) }
        catch {
            if let process { RemoteControlDiagnostics.failed(error, stage: .grantLoad, process: process) }
            throw error
        }
        guard value.id==id else { throw URLError(.userAuthenticationRequired) }
        return value
    }
    static func load(_ id: String, process: RemoteDiagnosticRing.Process? = nil) throws -> RemoteMediaAccess {
        let value = try stored(id, process: process)
        guard value.expires>Date().timeIntervalSince1970 else {
            if let process { RemoteControlDiagnostics.record(.authorizationFailed, process: process, stage: .grantLoad, failure: .expired) }
            throw URLError(.userAuthenticationRequired)
        }
        return value
    }
    static func snapshot() -> [RemoteMediaAccess] { identifiers().compactMap { try? stored($0) } }
    /// Main-actor callers compare and delete without suspending. An old cleanup
    /// must not delete a replacement grant published under the same identifier.
    static func remove(_ access: RemoteMediaAccess) {
        guard (try? stored(access.id)) == access else { return }
        remove(access.id)
    }
    static func identifiers() -> [String] {
        var q=query(""); q.removeValue(forKey:kSecAttrAccount as String)
        q[kSecReturnAttributes as String]=true; q[kSecMatchLimit as String]=kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&result)==errSecSuccess,
              let values=result as? [[String:Any]] else { return [] }
        return values.compactMap { $0[kSecAttrAccount as String] as? String }
    }
    static func removeAll() {
        var q=query(""); q.removeValue(forKey:kSecAttrAccount as String)
        SecItemDelete(q as CFDictionary)
    }
    static func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}
