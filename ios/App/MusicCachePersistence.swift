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
        private enum CodingKeys: String, CodingKey {
            case state, position, duration, transitions, expected, before, submitted, reconcileRequired
        }
        func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(state, forKey: .state); try values.encode(position, forKey: .position)
            try values.encode(duration, forKey: .duration); try values.encode(transitions, forKey: .transitions)
            try values.encode(expected, forKey: .expected); try values.encode(before, forKey: .before)
            try values.encode(submitted.sorted(), forKey: .submitted)
            try values.encode(reconcileRequired, forKey: .reconcileRequired)
        }
    }
    var version = 1
    var denied = false
    var scope: String?
    var files: [File]
    var playback: Playback?
}

/// One serial disk executor per cache. Submission order is the main actor's
/// order, including logout deletion and a subsequent login to the same account.
/// At most one pending write is retained when storage is slow.
final class MusicCachePersistence: @unchecked Sendable {
    private let root: URL
    private let beforeCommit: @Sendable () -> Void
    private let readIndex: @Sendable (URL) throws -> Data
    private static let queue = DispatchQueue(label: "Arrify.music-cache-persistence", qos: .utility)
    private var queue: DispatchQueue { Self.queue }
    private let lock = NSLock()
    private final class Batch: @unchecked Sendable {
        let directory: URL
        let barrier: UUID
        var pending: MusicCacheSnapshot?
        init(_ directory: URL, barrier: UUID) { self.directory = directory; self.barrier = barrier }
    }
    private var batch: Batch?
    private var barrier = UUID()
    private var readyDirectories = Set<URL>()
    // Accessed only on the serial disk queue. A barrier change always forces a
    // fresh commit, even if the replacement snapshot has identical bytes.
    private var committed: (directory: URL, barrier: UUID, bytes: Data)?
    static let maximumBytes = 2 * 1024 * 1024
    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ArrifyMusicCache-v1", isDirectory: true),
        beforeCommit: @escaping @Sendable () -> Void = {},
        readIndex: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.root = root; self.beforeCommit = beforeCommit; self.readIndex = readIndex
    }

    func directory(scope: String) -> URL {
        let key = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true)
    }
    func restore(scope: String) async -> MusicCacheSnapshot? {
        let directory = directory(scope: scope)
        unmarkReady(directory)
        return await withCheckedContinuation { continuation in
            queue.async {
                self.committed = nil
                do {
                    var directory = directory
                    for component in [self.root, directory] {
                        if let values = try? component.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                            continuation.resume(returning: nil); return
                        }
                    }
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                    guard directory.resolvingSymlinksInPath().deletingLastPathComponent() == self.root.resolvingSymlinksInPath() else {
                        continuation.resume(returning: nil); return
                    }
                    var values = URLResourceValues(); values.isExcludedFromBackup = true
                    try directory.setResourceValues(values)
                    let index = directory.appendingPathComponent("index.json")
                    let indexValues: URLResourceValues
                    do { indexValues = try index.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]) }
                    catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                        self.markReady(directory)
                        Self.pruneOrphans(directory: directory, retained: [])
                        continuation.resume(returning: nil); return
                    }
                    guard indexValues.isSymbolicLink != true, indexValues.isRegularFile == true else {
                        continuation.resume(returning: nil); return
                    }
                    guard let size = indexValues.fileSize, size <= Self.maximumBytes else {
                        self.markReady(directory)
                        Self.pruneOrphans(directory: directory, retained: [])
                        continuation.resume(returning: nil); return
                    }
                    let data = try self.readIndex(index)
                    var snapshot: MusicCacheSnapshot
                    do { snapshot = try JSONDecoder().decode(MusicCacheSnapshot.self, from: data) }
                    catch {
                        self.markReady(directory)
                        Self.pruneOrphans(directory: directory, retained: [])
                        continuation.resume(returning: nil); return
                    }
                    guard snapshot.version == 1, snapshot.scope == directory.lastPathComponent, snapshot.files.count <= 64 else {
                        continuation.resume(returning: nil); return
                    }
                    self.markReady(directory)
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
                    if FileManager.default.fileExists(atPath: directory.appendingPathComponent("resume-invalid").path) {
                        snapshot.playback = nil
                    }
                    // A crash between moving a blob and replacing the index
                    // leaves an orphan, not an unbounded permanent disk leak.
                    Self.pruneOrphans(directory: directory, retained: Set(snapshot.files.map(\.name)))
                    continuation.resume(returning: snapshot)
                } catch { continuation.resume(returning: nil) }
            }
        }
    }
    private func markReady(_ directory: URL) {
        lock.lock(); readyDirectories.insert(directory); lock.unlock()
    }
    private func unmarkReady(_ directory: URL) {
        lock.lock(); readyDirectories.remove(directory); lock.unlock()
    }
    func canAdopt(scope: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return readyDirectories.contains(directory(scope: scope))
    }
    private static func pruneOrphans(directory: URL, retained: Set<String>) {
        guard let entries = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        while let url = entries.nextObject() as? URL {
            guard !retained.contains(url.lastPathComponent),
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  ["mp3", "m4a", "flac", "wav", "audio"].contains(url.pathExtension),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
    static func valid(_ file: MusicCacheSnapshot.File) -> Bool {
        let url = URL(fileURLWithPath: file.name)
        return url.lastPathComponent == file.name && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil &&
            ["mp3", "m4a", "flac", "wav", "audio"].contains(url.pathExtension) &&
            file.bytes > 0 && file.bytes <= 1024 * 1024 * 1024 && file.media.sizeBytes == file.bytes &&
            file.media.trackId > 0 && file.media.url == nil && file.media.urlExpires == nil &&
            file.media.track?.artwork == nil && file.media.track?.popularity == nil &&
            !file.media.profile.isEmpty && file.media.profile.count <= 64 &&
            (file.media.sourceRevision.map { !$0.isEmpty && $0.count <= 512 } ?? false) &&
            (file.media.durationSeconds.map { $0.isFinite && $0 >= 0 } ?? true)
    }
    static func valid(_ playback: MusicCacheSnapshot.Playback) -> Bool {
        let state = playback.state
        let ids = [state.currentTrackId].compactMap { $0 } + (state.upcomingTrackIds ?? [])
        let keys = playback.transitions.compactMap { $0.cachedTransitionId ?? $0.transitionId }
        return valid(state) && !state.partial && state.ownerDeviceId != nil && state.currentTrackId != nil &&
            ids.count <= 64 && ids.allSatisfy { $0 > 0 } &&
            playback.position.isFinite && playback.position >= 0 && playback.duration.isFinite && playback.duration >= 0 &&
            state.positionSeconds.isFinite && state.serverTime.isFinite && state.seekTargetSeconds.isFinite &&
            playback.transitions.count <= 63 && keys.count == playback.transitions.count && Set(keys).count == keys.count &&
            Set(playback.expected.keys) == Set(keys) && Set(playback.before.keys) == Set(keys) &&
            playback.expected.values.allSatisfy(valid) && playback.before.values.allSatisfy(valid) &&
            playback.submitted.isSubset(of: Set(keys)) && playback.transitions.allSatisfy {
                ["play", "next"].contains($0.action) && $0.deviceId == state.ownerDeviceId &&
                [$0.ownerEpoch, $0.expectedRevision, $0.expectedIntent, $0.expectedPlayId].compactMap { $0 }.allSatisfy(safeCounter) &&
                ($0.ids?.count ?? 0) <= 64 && ($0.cachedPrefixIds?.count ?? 0) <= 64 && ($0.cachedHistoryIds?.count ?? 0) <= 250 && $0.buffer == nil
            }
    }
    private static func safeCounter(_ value: Int) -> Bool { (0...9_007_199_254_740_000).contains(value) }
    private static func valid(_ state: PlaybackState) -> Bool {
        [state.queueRevision, state.ownerEpoch, state.intent, state.seekIntent, state.playId].allSatisfy(safeCounter) &&
            state.positionSeconds.isFinite && state.positionSeconds >= 0 && state.serverTime.isFinite &&
            state.seekTargetSeconds.isFinite && state.seekTargetSeconds >= 0 &&
            (state.durationSeconds.map { $0.isFinite && $0 >= 0 } ?? true) &&
            (state.upcomingTrackIds?.count ?? 0) <= 64 && (state.upcomingTrackIds ?? []).allSatisfy { $0 > 0 }
    }
    func save(_ snapshot: MusicCacheSnapshot, scope: String) {
        let directory = directory(scope: scope)
        var snapshot = snapshot; snapshot.scope = directory.lastPathComponent
        lock.lock()
        if let batch, batch.directory == directory { batch.pending = snapshot }
        else {
            let next = Batch(directory, barrier: barrier); next.pending = snapshot; batch = next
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
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(next)
                guard data.count <= Self.maximumBytes else { continue }
                let index = batch.directory.appendingPathComponent("index.json")
                if let committed, committed.directory == batch.directory, committed.barrier == batch.barrier,
                   committed.bytes == data, FileManager.default.fileExists(atPath: index.path) { continue }
                beforeCommit()
                try data.write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                committed = (batch.directory, batch.barrier, data)
                lock.lock()
                if batch.barrier == barrier, next.playback != nil {
                    try? FileManager.default.removeItem(at: batch.directory.appendingPathComponent("resume-invalid"))
                }
                lock.unlock()
            } catch { /* Optional cache persistence never blocks audible playback. */ }
        }
    }
    func clear(scope: String) {
        let directory = directory(scope: scope)
        lock.lock()
        if batch?.directory == directory { batch?.pending = nil; batch = nil }
        barrier = UUID()
        readyDirectories.remove(directory)
        queue.async { try? FileManager.default.removeItem(at: directory) }
        lock.unlock()
    }
    /// Rare confirmed account denial is a durable fence, unlike a timeout.
    /// Commit a tiny independent fence without waiting behind bulk disk work.
    /// Holding this short lock also fences a stale writer's marker removal.
    @discardableResult func invalidatePlayback(scope: String, denied: Bool = false) -> Bool {
        let directory = directory(scope: scope)
        lock.lock()
        if batch?.directory == directory { batch?.pending = nil; batch = nil }
        barrier = UUID()
        defer { lock.unlock() }
        do {
            try Data([1]).write(to: directory.appendingPathComponent(denied ? "denied" : "resume-invalid"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("index.json"))
            return false
        }
    }
    @discardableResult func revoke(scope: String) -> Bool { invalidatePlayback(scope: scope, denied: true) }
    func confirm(scope: String) {
        let directory = directory(scope: scope)
        lock.lock(); let token = barrier; lock.unlock()
        queue.async {
            self.lock.lock(); defer { self.lock.unlock() }
            guard token == self.barrier else { return }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("denied"))
        }
    }
    func waitForIdle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}
