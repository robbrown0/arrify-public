import Foundation
import Observation
import ArrifyCore

@MainActor @Observable final class SongIdentificationStore {
    enum Phase: Equatable {
        case idle, listening, noMatch, microphoneDenied, cancelled, timedOut, failed
        case match(TaggedSong, saved: Bool)
        case pending(UUID)
    }
    private(set) var snapshot = TaggedSongsSnapshot()
    private(set) var phase: Phase = .idle
    private(set) var storageError: String?
    private(set) var syncError: String?
    private(set) var syncing = false
    private(set) var retrying: UUID?
    private(set) var shazamSaving = Set<String>()
    private(set) var shazamSaved = Set<String>()
    private(set) var shazamError: String?
    var presented = false
    var willCapture: (@MainActor () -> Void)?
    var songs: [TaggedSong] { snapshot.songs.sorted { $0.discovered == $1.discovered ? $0.id < $1.id : $0.discovered > $1.discovered } }
    var pending: [PendingSongTag] { snapshot.pending.sorted { $0.discovered > $1.discovered } }
    private let identifier: any SongIdentifying
    private let files: any TaggedSongsStoring
    private let remote: (any TaggedSongsSyncing)?
    private let deadline: @MainActor () async throws -> Void
    private let uptime: @MainActor () -> TimeInterval
    private var scope: String?
    private var account = UUID()
    private var operation = UUID()
    private var revision = 0
    private var durableSequence = 0
    private var readable = true
    private var foreground = true
    private var carPlayConnected = false
    private var pendingQuickActionUntil: TimeInterval?
    private var captureTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var syncGeneration = UUID()
    private var syncAgain = false

    init(identifier: any SongIdentifying = ShazamSongIdentifier(), files: any TaggedSongsStoring = TaggedSongsFiles(), remote: (any TaggedSongsSyncing)? = nil,
         deadline: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(30)) },
         uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.identifier = identifier; self.files = files; self.remote = remote; self.deadline = deadline; self.uptime = uptime
    }
    func configure(scope: String) async {
        guard self.scope != scope else { return }
        clear(); self.scope = scope
        let ticket = account
        do {
            let value = try await files.load(scope: scope)
            guard account == ticket else { return }
            snapshot = value
            durableSequence = value.nextSequence
            if remote != nil, !snapshot.accountSyncInitialized {
                for song in snapshot.songs { enqueue("import", id: song.id, song: song) }
                snapshot.accountSyncInitialized = true
                guard await persist(), account == ticket else { return }
            }
            refreshAccount()
        } catch {
            guard account == ticket else { return }
            readable = false
            storageError = "Tagged songs couldn’t be opened. Existing history has been kept. You can still identify a song."
        }
    }
    func clear() {
        stop(); retryTask?.cancel(); retryTask = nil; retrying = nil
        cancelSync(); syncError = nil
        account = UUID(); scope = nil; snapshot = TaggedSongsSnapshot(); durableSequence = 0; phase = .idle
        presented = false; readable = true; storageError = nil
        shazamSaving.removeAll(); shazamSaved.removeAll(); shazamError = nil
    }
    func eraseAccountFiles() async throws {
        guard let scope else { return }
        let ticket = account
        stop(); retryTask?.cancel(); retryTask = nil; retrying = nil
        cancelSync()
        revision += 1
        try await files.remove(scope: scope, revision: revision)
        if account == ticket { clear() }
    }
    func start() {
        guard scope != nil, foreground, !carPlayConnected else { return }
        willCapture?()
        presented = true
        guard phase != .listening else { return }
        stop(); retryTask?.cancel(); retryTask = nil; retrying = nil
        let ticket = account, attempt = operation
        phase = .listening
        PlaybackDiagnostics.event("song-identification-start")
        captureTask = Task { [weak self] in
            guard let self else { return }
            let result = await identifier.identify()
            guard account == ticket, operation == attempt, !Task.isCancelled else { return }
            // result() is a single match. End capture before disk or catalog work.
            identifier.cancel(); timeoutTask?.cancel(); timeoutTask = nil
            await receive(result, discovered: Date())
            guard account == ticket, operation == attempt else { return }
            captureTask = nil
        }
        timeoutTask = Task { [weak self, deadline] in
            do { try await deadline() } catch { return }
            guard let self, self.account == ticket, self.operation == attempt, self.phase == .listening else { return }
            self.stop(); self.phase = .timedOut
        }
    }
    /// UIKit can deliver a warm shortcut before SwiftUI reports an active scene.
    /// Preserve that explicit intent briefly; a previously stopped capture is
    /// never queued merely because the app is returning to the foreground.
    @discardableResult func startFromQuickAction() -> Bool {
        guard scope != nil, !carPlayConnected else { return false }
        if foreground { start() }
        else { pendingQuickActionUntil = uptime() + 30 }
        return true
    }
    func stop() {
        operation = UUID()
        pendingQuickActionUntil = nil
        identifier.cancel(); captureTask?.cancel(); captureTask = nil
        timeoutTask?.cancel(); timeoutTask = nil
        if phase == .listening { phase = .cancelled }
    }
    func close() { stop(); presented = false }
    func setCarPlayConnected(_ connected: Bool) { carPlayConnected = connected; if connected { stop() } }
    func setForeground(_ active: Bool) {
        foreground = active
        if !active { stop(); retryTask?.cancel(); retryTask = nil; retrying = nil; cancelSync() }
        else if let deadline = pendingQuickActionUntil {
            pendingQuickActionUntil = nil
            if uptime() <= deadline { start() }
        }
        if active { refreshAccount() }
    }
    func retryPending(_ id: UUID? = nil) {
        guard foreground, scope != nil, retryTask == nil, phase != .listening else { return }
        let queued = pending.filter { id == nil ? !$0.noMatch : $0.id == id }
        guard !queued.isEmpty else { return }
        let ticket = account
        retryTask = Task { [weak self] in
            guard let self else { return }
            defer { if account == ticket, !Task.isCancelled { retrying = nil; retryTask = nil } }
            for item in queued {
                guard account == ticket, !Task.isCancelled, foreground else { return }
                guard snapshot.pending.contains(where: { $0.id == item.id }) else { continue }
                retrying = item.id
                let result = await identifier.retry(signature: item.signature)
                guard account == ticket, !Task.isCancelled else { return }
                // A user may delete a pending tag while its lookup is in flight.
                guard snapshot.pending.contains(where: { $0.id == item.id }) else { continue }
                switch result {
                case .match(var song):
                    song.discovered = item.discovered
                    await receive(.match(song), discovered: item.discovered, replacing: item.id)
                case .noMatch:
                    if let index = snapshot.pending.firstIndex(where: { $0.id == item.id }) {
                        snapshot.pending[index].noMatch = true; _ = await persist()
                        if phase == .pending(item.id) { phase = .noMatch }
                    }
                default: break // Keep a recoverable signature. No new recording.
                }
            }
        }
    }
    func removeSong(_ id: String) async {
        let previous = snapshot, ticket = account, writeRevision = revision + 1
        snapshot.songs.removeAll { $0.id == id }
        if remote != nil { enqueue("delete", id: id, song: nil) }
        let saved = await persist()
        if !saved, account == ticket, revision <= writeRevision { snapshot = previous }
        if saved, account == ticket { refreshAccount() }
    }
    func removePending(_ id: UUID) async {
        let previous = snapshot, ticket = account, writeRevision = revision + 1
        snapshot.pending.removeAll { $0.id == id }
        if !(await persist()), account == ticket, revision <= writeRevision { snapshot = previous }
    }
    func saveMatchAgain(_ song: TaggedSong) async { await receive(.match(song), discovered: song.discovered) }
    func addToShazam(_ song: TaggedSong) async {
        guard scope != nil, song.valid, !shazamSaving.contains(song.id), !shazamSaved.contains(song.id) else { return }
        let ticket = account
        shazamSaving.insert(song.id); shazamError = nil
        defer { if account == ticket { shazamSaving.remove(song.id) } }
        do {
            try await identifier.addToShazam(song)
            guard account == ticket, !Task.isCancelled else { return }
            shazamSaved.insert(song.id)
        } catch {
            guard account == ticket, !Task.isCancelled else { return }
            shazamError = "Couldn’t add this song to your Shazam library. Try again later."
        }
    }
    private func receive(_ result: SongIdentificationResult, discovered: Date, replacing pendingID: UUID? = nil) async {
        let ticket = account, attempt = operation
        switch result {
        case .match(var song):
            guard song.valid else { phase = .failed; return }
            song.discovered = discovered
            let previous = snapshot
            snapshot.songs.removeAll { $0.id == song.id }; snapshot.songs.insert(song, at: 0)
            if remote != nil { enqueue("upsert", id: song.id, song: song) }
            if let pendingID { snapshot.pending.removeAll { $0.id == pendingID } }
            let writeRevision = revision + 1
            let saved = await persist()
            guard account == ticket else { return }
            if !saved, revision <= writeRevision { snapshot = previous }
            if operation == attempt, pendingID == nil || pendingID.map({ phase == .pending($0) }) == true { phase = .match(song, saved: saved) }
            if saved { refreshAccount() }
            PlaybackDiagnostics.event("song-identification-result kind=match saved=\(saved)")
        case .failed(let signature):
            if let signature, !signature.isEmpty, signature.count <= TaggedSongsFiles.maximumSignatureBytes,
               snapshot.pending.count < TaggedSongsFiles.maximumPending {
                let pending = PendingSongTag(id: UUID(), discovered: discovered, signature: signature)
                snapshot.pending.insert(pending, at: 0)
                let writeRevision = revision + 1
                let saved = await persist()
                guard account == ticket else { return }
                if saved { if operation == attempt { phase = .pending(pending.id) } }
                else {
                    if revision <= writeRevision { snapshot.pending.removeAll { $0.id == pending.id } }
                    if operation == attempt { phase = .failed }
                }
            } else {
                phase = .failed
                if signature != nil, snapshot.pending.count >= TaggedSongsFiles.maximumPending {
                    storageError = "You have 20 songs waiting to be identified. Retry or remove a pending tag to make room."
                }
            }
            PlaybackDiagnostics.event("song-identification-result kind=deferred")
        case .noMatch: phase = .noMatch
        case .microphoneDenied: phase = .microphoneDenied
        case .cancelled: phase = .cancelled
        }
    }
    private func cancelSync() {
        syncGeneration = UUID(); syncTask?.cancel(); syncTask = nil; syncing = false; syncAgain = false
    }
    private func enqueue(_ kind: String, id: String, song: TaggedSong?) {
        snapshot.nextSequence += 1
        snapshot.mutations.append(TaggedSongMutation(sequence: snapshot.nextSequence, kind: kind, shazamId: id, song: song?.accountRecord))
    }
    func refreshAccount() {
        guard remote != nil, scope != nil, foreground, readable else { return }
        syncAgain = true
        guard syncTask == nil else { return }
        let ticket = account, generation = syncGeneration
        syncing = true
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if account == ticket, syncGeneration == generation { syncing = false; syncTask = nil }
            }
            do {
                repeat {
                    syncAgain = false
                    try await synchronize(account: ticket, generation: generation)
                } while syncAgain && !Task.isCancelled
                if account == ticket, syncGeneration == generation { syncError = nil }
            } catch {
                guard account == ticket, syncGeneration == generation, !Task.isCancelled else { return }
                syncError = snapshot.mutations.isEmpty ? "Couldn’t refresh Tagged songs." : "Waiting to sync. Your changes are saved."
            }
        }
    }
    func syncNow() async { refreshAccount(); await syncTask?.value }
    private func checkSync(_ ticket: UUID, _ generation: UUID) throws {
        guard account == ticket, syncGeneration == generation, foreground, !Task.isCancelled else { throw CancellationError() }
    }
    private func synchronize(account ticket: UUID, generation: UUID) async throws {
        guard let remote, let scope else { return }
        while !snapshot.mutations.isEmpty {
            try checkSync(ticket, generation)
            // The HTTP JSON envelope is 128 KB. A tag can contain several long
            // artwork/store URLs, so a count-only batch could never be sent.
            let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
            var batch: [TaggedSongMutation] = [], bytes = 256
            for mutation in snapshot.mutations.prefix(20) where mutation.sequence <= durableSequence {
                let size = try encoder.encode(mutation).count + 1
                guard bytes + size <= 120_000 else { break }
                batch.append(mutation); bytes += size
            }
            // A foreground refresh can arrive while an unrelated local save is
            // suspended. Its outbox entries must reach disk before any upload.
            guard !batch.isEmpty else { return }
            let ids = Set(batch.map(\.id))
            let result = try await remote.upload(batch, deviceId: snapshot.syncDeviceId, scope: scope)
            try checkSync(ticket, generation)
            guard Set(result.acknowledged) == ids, result.acknowledged.count == ids.count else { throw APIError.invalidResponse }
            snapshot.mutations.removeAll { ids.contains($0.id) }
            if !(await persist()) {
                if account == ticket, syncGeneration == generation { snapshot.mutations.insert(contentsOf: batch, at: 0) }
                throw APIError.invalidResponse
            }
            try checkSync(ticket, generation)
        }
        // Pin each complete read to one server revision. A concurrent device edit
        // restarts the read instead of showing an incomplete mixture of pages.
        for attempt in 0..<3 {
            do {
                var offset = 0, serverRevision: Int?, records: [TaggedSong] = []
                repeat {
                    let page = try await remote.page(scope: scope, offset: offset, revision: serverRevision)
                    try checkSync(ticket, generation)
                    guard page.revision >= 0, serverRevision == nil || serverRevision == page.revision, page.entries.count <= 50 else { throw APIError.invalidResponse }
                    serverRevision = page.revision
                    records += page.entries.map(TaggedSong.init)
                    guard records.count <= 10_000, records.allSatisfy(\.valid), Set(records.map(\.id)).count == records.count else { throw APIError.invalidResponse }
                    if let next = page.nextOffset {
                        guard next == offset + 50, page.entries.count == 50, next <= 10000 else { throw APIError.invalidResponse }
                        offset = next
                    } else { break }
                } while true
                var merged = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
                // New user actions arriving during the read remain visible and
                // durable until their own immutable operation IDs are acknowledged.
                for mutation in snapshot.mutations {
                    if mutation.kind == "delete" { merged[mutation.shazamId] = nil }
                    else if let song = mutation.song { merged[mutation.shazamId] = TaggedSong(song) }
                }
                let previous = snapshot.songs
                let updated = merged.values.sorted { $0.discovered == $1.discovered ? $0.id < $1.id : $0.discovered > $1.discovered }
                guard updated != previous else { return }
                snapshot.songs = updated
                let writeRevision = self.revision + 1
                guard await persist() else {
                    if account == ticket, syncGeneration == generation, self.revision <= writeRevision { snapshot.songs = previous }
                    throw APIError.invalidResponse
                }
                try checkSync(ticket, generation)
                return
            } catch APIError.rejected(_, let code, _) where code == "tagged_songs_changed" && attempt < 2 { continue }
        }
    }
    @discardableResult private func persist() async -> Bool {
        guard let scope, readable else { return false }
        revision += 1
        let ticket = account, value = snapshot
        do {
            let saved = try await files.save(value, scope: scope, revision: revision)
            guard account == ticket else { return false }
            if saved { storageError = nil; durableSequence = max(durableSequence, value.nextSequence) }
            return saved
        } catch {
            guard account == ticket else { return false }
            storageError = "Couldn’t save Tagged songs on this device. Free some space and try again."
            return false
        }
    }
}
