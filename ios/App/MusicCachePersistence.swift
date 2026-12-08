import Foundation
import CryptoKit
import ArrifyCore

/// Completed representations and local intent only. Never stores stream URLs,
/// credentials, remote-control grants, Bonjour secrets or verification leases.
struct MusicCacheSnapshot: Codable, Sendable {
    struct File: Codable, Sendable {
        let name: String
        let media: MediaItem
        let bytes: Int
    }
    struct Playback: Codable, Sendable {
        let state: PlaybackState
        let position: Double
        let duration: Double
        let transitions: [PlaybackCommand]
        let expected: [String: PlaybackState]
        let before: [String: PlaybackState]
        let submitted: Set<String>
        let reconcileRequired: Bool
    }
    var version = 1
    var denied = false
    var files: [File]
    var playback: Playback?
}

/// One serial disk executor per cache. Submission order is the main actor's
/// order, including logout deletion and a subsequent login to the same account.
/// At most one pending write is retained when storage is slow.
final class MusicCachePersistence: @unchecked Sendable {
    private let root: URL
    private static let queue = DispatchQueue(label: "Arrify.music-cache-persistence", qos: .utility)
    private var queue: DispatchQueue { Self.queue }
    private let lock = NSLock()
    private final class Batch: @unchecked Sendable {
        let directory: URL
        var pending: MusicCacheSnapshot?
        init(_ directory: URL) { self.directory = directory }
    }
    private var batch: Batch?
    static let maximumBytes = 2 * 1024 * 1024
    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ArrifyMusicCache-v1", isDirectory: true)) { self.root = root }

    func directory(scope: String) -> URL {
        let key = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true)
    }
    func restore(scope: String) async -> MusicCacheSnapshot? {
        let directory = directory(scope: scope)
        return await withCheckedContinuation { continuation in
            queue.async {
                do {
                    var directory = directory
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                    var values = URLResourceValues(); values.isExcludedFromBackup = true
                    try directory.setResourceValues(values)
                    let index = directory.appendingPathComponent("index.json")
                    guard let size = try? index.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size <= Self.maximumBytes else { continuation.resume(returning: nil); return }
                    let data = try Data(contentsOf: index)
                    var snapshot = try JSONDecoder().decode(MusicCacheSnapshot.self, from: data)
                    guard snapshot.version == 1, snapshot.files.count <= 64 else {
                        continuation.resume(returning: nil); return
                    }
                    var ids = Set<Int>(), names = Set<String>()
                    snapshot.files = snapshot.files.filter { file in
                        guard Self.valid(file), ids.insert(file.media.trackId).inserted,
                              names.insert(file.name).inserted else { return false }
                        let url = directory.appendingPathComponent(file.name)
                        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                              values.isRegularFile == true, values.isSymbolicLink != true,
                              values.fileSize == file.bytes else { return false }
                        return true
                    }
                    if let playback = snapshot.playback, !Self.valid(playback) { snapshot.playback = nil }
                    if FileManager.default.fileExists(atPath: directory.appendingPathComponent("denied").path) {
                        snapshot.playback = nil; snapshot.denied = true
                    }
                    // A crash between moving a blob and replacing the index
                    // leaves an orphan, not an unbounded permanent disk leak.
                    let retained = Set(snapshot.files.map(\.name))
                    if let entries = FileManager.default.enumerator(at: directory,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                        options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) {
                        while let url = entries.nextObject() as? URL {
                            guard !retained.contains(url.lastPathComponent),
                                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                    continuation.resume(returning: snapshot)
                } catch { continuation.resume(returning: nil) }
            }
        }
    }
    static func valid(_ file: MusicCacheSnapshot.File) -> Bool {
        let url = URL(fileURLWithPath: file.name)
        return url.lastPathComponent == file.name && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil &&
            ["mp3", "m4a", "flac", "wav", "audio"].contains(url.pathExtension) &&
            file.bytes > 0 && file.bytes <= 1024 * 1024 * 1024 && file.media.sizeBytes == file.bytes &&
            file.media.trackId > 0 && file.media.url == nil && file.media.urlExpires == nil &&
            !file.media.profile.isEmpty && file.media.profile.count <= 64 &&
            (file.media.sourceRevision.map { !$0.isEmpty && $0.count <= 512 } ?? false) &&
            (file.media.durationSeconds.map { $0.isFinite && $0 >= 0 } ?? true)
    }
    static func valid(_ playback: MusicCacheSnapshot.Playback) -> Bool {
        let state = playback.state
        let ids = [state.currentTrackId].compactMap { $0 } + (state.upcomingTrackIds ?? [])
        let keys = playback.transitions.compactMap { $0.cachedTransitionId ?? $0.transitionId }
        return !state.partial && state.ownerDeviceId != nil && state.currentTrackId != nil &&
            ids.count <= 64 && ids.allSatisfy { $0 > 0 } &&
            playback.position.isFinite && playback.position >= 0 && playback.duration.isFinite && playback.duration >= 0 &&
            state.positionSeconds.isFinite && state.serverTime.isFinite && state.seekTargetSeconds.isFinite &&
            playback.transitions.count <= 63 && keys.count == playback.transitions.count && Set(keys).count == keys.count &&
            Set(playback.expected.keys) == Set(keys) && Set(playback.before.keys) == Set(keys) &&
            playback.submitted.isSubset(of: Set(keys)) && playback.transitions.allSatisfy {
                ["play", "next"].contains($0.action) && $0.deviceId == state.ownerDeviceId &&
                ($0.ids?.count ?? 0) <= 64 && ($0.cachedPrefixIds?.count ?? 0) <= 64 && ($0.cachedHistoryIds?.count ?? 0) <= 64 && $0.buffer == nil
            }
    }
    func save(_ snapshot: MusicCacheSnapshot, scope: String) {
        let directory = directory(scope: scope)
        lock.lock()
        if let batch, batch.directory == directory { batch.pending = snapshot }
        else {
            let next = Batch(directory); next.pending = snapshot; batch = next
            queue.async { self.drain(next) }
        }
        lock.unlock()
    }
    private func drain(_ batch: Batch) {
        while true {
            lock.lock()
            guard let next = batch.pending else {
                if self.batch === batch { self.batch = nil }
                lock.unlock(); return
            }
            batch.pending = nil; lock.unlock()
            do {
                let data = try JSONEncoder().encode(next)
                guard data.count <= Self.maximumBytes else { continue }
                try data.write(to: batch.directory.appendingPathComponent("index.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { /* Optional cache persistence never blocks audible playback. */ }
        }
    }
    func clear(scope: String) {
        let directory = directory(scope: scope)
        lock.lock()
        if batch?.directory == directory { batch?.pending = nil; batch = nil }
        queue.async { try? FileManager.default.removeItem(at: directory) }
        lock.unlock()
    }
    /// Rare confirmed account denial is a durable fence, unlike a timeout.
    /// Drain earlier saves before committing the tiny marker; a killed process
    /// must not regain local-resume eligibility from its older checkpoint.
    func revoke(scope: String) {
        let directory = directory(scope: scope)
        lock.lock()
        if batch?.directory == directory { batch?.pending = nil; batch = nil }
        lock.unlock()
        queue.sync {
            do { try Data([1]).write(to: directory.appendingPathComponent("denied"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            catch { try? FileManager.default.removeItem(at: directory.appendingPathComponent("index.json")) }
        }
    }
    func confirm(scope: String) {
        let directory = directory(scope: scope)
        queue.async { try? FileManager.default.removeItem(at: directory.appendingPathComponent("denied")) }
    }
    func waitForIdle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}
