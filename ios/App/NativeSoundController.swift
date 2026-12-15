import AVFoundation
import CryptoKit
import Observation
import ArrifyCore

@MainActor @Observable final class NativeSoundController {
    private struct Saved: Codable { let preferences: NativeSoundPreferences; let pending: Bool }
    private final class Attachment {
        weak var item: AVPlayerItem?
        var media: MediaItem?
        var tap: NativeAudioTap?
        var mix: AVAudioMix?
        var attachment: Task<Void, Never>?
        var analysis: Task<Void, Never>?
        var analysisID = UUID()
        var mode: NativeSoundPreferences.Normalization = .off
        var gain: Float = 0
        init(_ item: AVPlayerItem, _ media: MediaItem?) { self.item = item; self.media = media }
    }
    private let api: APIClient
    private let defaults: UserDefaults
    private let base: URL
    private var scope: String?
    private var generation = UUID()
    private var version = 0
    private var pending = false
    private var sync: Task<Void, Never>?
    private var records: [ObjectIdentifier: Attachment] = [:]
    private var gains: [String: SourceLoudness] = [:]
    private var cacheURL: URL?
    private(set) var preferences = NativeSoundPreferences()
    private(set) var analyzing = false
    #if DEBUG
    var renderObserverForTesting: NativeAudioRenderObserver?
    #endif
    var onChange: (() -> Void)?
    var onAccessFailure: ((Error) -> Void)?
    init(api: APIClient, defaults: UserDefaults = .standard,
         root: URL = URL.applicationSupportDirectory.appending(path: "SoundLevels")) {
        self.api = api; self.defaults = defaults; self.base = root
    }
    func configure() async {
        let ticket = generation
        guard let raw = await api.musicCacheScope(), generation == ticket else { return }
        let selected = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        if scope != selected {
            stop(); scope = selected
            if let bytes = defaults.data(forKey: "arrify.native.sound." + selected), bytes.count < 4096,
               let saved = try? JSONDecoder().decode(Saved.self, from: bytes), saved.preferences.valid {
                preferences = saved.preferences; pending = saved.pending
            } else { preferences = NativeSoundPreferences(); pending = false }
            let file = base.appending(path: selected + ".json"); cacheURL = file
            if let bytes = try? Data(contentsOf: file), bytes.count <= 512 * 1024,
               let stored = try? JSONDecoder().decode([String: SourceLoudness].self, from: bytes) {
                gains = Dictionary(stored.filter { key, value in
                    key == gainKey(value.trackId, value.sourceRevision, value.mode) && value.status == "ready" &&
                    value.valid(track: value.trackId, source: value.sourceRevision, mode: value.mode)
                }.prefix(512).map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            }
            onChange?()
        }
        synchronize(readFirst: !pending)
    }
    func stop() {
        generation = UUID(); sync?.cancel(); sync = nil
        for record in records.values { record.attachment?.cancel(); record.analysis?.cancel() }
        records.removeAll(); gains.removeAll(); scope = nil; cacheURL = nil; analyzing = false
        preferences = NativeSoundPreferences(); pending = false; version = 0
    }
    func eraseAccountFiles() {
        let file = cacheURL, selected = scope
        stop()
        if let selected { defaults.removeObject(forKey: "arrify.native.sound." + selected) }
        if let file { try? FileManager.default.removeItem(at: file) }
    }
    func set(_ value: NativeSoundPreferences) {
        guard value.valid, scope != nil, value != preferences else { return }
        preferences = value; version += 1; pending = true; persist()
        refresh(); onChange?(); synchronize(readFirst: false)
    }
    private func persist() {
        guard let scope, let bytes = try? JSONEncoder().encode(Saved(preferences: preferences, pending: pending)) else { return }
        defaults.set(bytes, forKey: "arrify.native.sound." + scope)
    }
    private func synchronize(readFirst: Bool) {
        guard sync == nil, scope != nil else { return }
        let ticket = generation
        sync = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == ticket { self.sync = nil } }
            do {
                if readFirst {
                    let version = self.version
                    let shared = try await self.api.soundPreferences()
                    guard self.generation == ticket, !Task.isCancelled else { return }
                    if self.version == version, !self.pending {
                        self.preferences.normalization = shared.leveling
                        if shared.gapless { self.preferences.transition = .gapless }
                        else if self.preferences.transition == .gapless { self.preferences.transition = .off }
                        self.persist(); self.refresh(); self.onChange?()
                    }
                }
                while self.pending {
                    let version = self.version, prefs = self.preferences
                    _ = try await self.api.setSoundPreferences(ServerSoundPreferences(leveling: prefs.normalization, gapless: prefs.transition == .gapless))
                    guard self.generation == ticket, !Task.isCancelled else { return }
                    if self.version == version { self.pending = false; self.persist() }
                }
            } catch {
                if self.generation == ticket, !Task.isCancelled, Self.accessFailure(error) { self.onAccessFailure?(error) }
            }
        }
    }
    func prepare(_ item: AVPlayerItem, media: MediaItem?) {
        guard preferences.needsAudioTap else { return }
        let key = ObjectIdentifier(item)
        if let record = records[key] {
            if record.media?.sourceRevision != media?.sourceRevision { record.mode = .off; record.media = media; record.analysis?.cancel(); record.analysis = nil }
            configure(record); return
        }
        let record = Attachment(item, media); records[key] = record
        let ticket = generation
        record.attachment = Task { [weak self, weak item, weak record] in
            guard let self, let item, let record else { return }
            defer { record.attachment = nil }
            do {
                guard let track = try await item.asset.loadTracks(withMediaType: .audio).first else { return }
                guard self.generation == ticket, self.records[key] === record, record.item === item,
                      self.preferences.needsAudioTap, !Task.isCancelled, let tap = NativeAudioTap() else { return }
                #if DEBUG
                tap.renderObserverForTesting = self.renderObserverForTesting
                #endif
                let parameters = AVMutableAudioMixInputParameters(track: track); parameters.audioTapProcessor = tap.tap
                let mix = AVMutableAudioMix(); mix.inputParameters = [parameters]
                record.tap = tap; record.mix = mix; item.audioMix = mix
                self.configure(record)
            } catch { /* Effects never delay or replace playable source audio. */ }
        }
    }
    func retain(items: [AVPlayerItem]) {
        let active = Set(items.map(ObjectIdentifier.init))
        for (id, record) in records where !active.contains(id) {
            record.attachment?.cancel(); record.analysis?.cancel(); records.removeValue(forKey: id)
        }
        analyzing = records.values.contains { $0.analysis != nil }
    }
    private func refresh() {
        if !preferences.needsAudioTap {
            for record in records.values {
                record.attachment?.cancel(); record.analysisID = UUID(); record.analysis?.cancel()
                // AVPlayerItem copies audioMix; getter identity cannot prove ownership.
                if record.mix != nil { record.item?.audioMix = nil }
            }
            records.removeAll(); analyzing = false; return
        }
        for record in records.values {
            configure(record)
        }
    }
    private func configure(_ record: Attachment) {
        record.tap?.kernel.configure(equalizer: preferences.equalizer, gainDB: preferences.normalization == .off || record.mode != preferences.normalization ? 0 : record.gain)
        guard record.mode != preferences.normalization else { return }
        record.mode = preferences.normalization; record.gain = 0; record.analysisID = UUID(); record.analysis?.cancel(); record.analysis = nil
        guard preferences.normalization != .off, let media = record.media, let source = media.sourceRevision else {
            record.tap?.kernel.configure(equalizer: preferences.equalizer, gainDB: 0); return
        }
        let mode = preferences.normalization, key = gainKey(media.trackId, source, mode)
        if let ready = gains[key] {
            record.gain = Float(ready.gainDb); record.tap?.kernel.configure(equalizer: preferences.equalizer, gainDB: record.gain)
            // The current file's fingerprint cannot describe later changes to
            // other album tracks. Refresh album analysis in the background.
            if mode == .track { return }
        }
        let ticket = generation, analysisID = record.analysisID
        analyzing = true
        record.analysis = Task { [weak self, weak record] in
            guard let self, let record else { return }
            defer {
                if record.analysisID == analysisID { record.analysis = nil }
                self.analyzing = self.records.values.contains { $0.analysis != nil }
            }
            while !Task.isCancelled {
                do {
                    let value = try await self.api.loudness(track: media.trackId, source: source, mode: mode)
                    guard self.generation == ticket, record.analysisID == analysisID, record.mode == mode, record.media?.sourceRevision == source,
                          record.item != nil, !Task.isCancelled else { return }
                    if value.status == "ready" {
                        record.gain = Float(value.gainDb)
                        let changed = self.gains[key]?.gainDb != value.gainDb
                        self.gains[key] = value
                        if self.gains.count > 512 { self.gains.removeValue(forKey: self.gains.keys.sorted().first!) }
                        if changed { self.persistGains() }
                        record.tap?.kernel.configure(equalizer: self.preferences.equalizer, gainDB: record.gain); return
                    }
                    if value.status != "analyzing" { return }
                    self.analyzing = true
                } catch APIError.retryDeferred(let until) {
                    let delay = until.timeIntervalSinceNow
                    guard delay <= 900 else { return }
                    do { try await Task.sleep(for: .seconds(max(0.1, delay))) } catch { return }
                    continue
                } catch {
                    if self.generation == ticket, !Task.isCancelled, Self.accessFailure(error) { self.onAccessFailure?(error) }
                    return
                }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }
    private func gainKey(_ id: Int, _ source: String, _ mode: NativeSoundPreferences.Normalization) -> String { "\(id):\(source):\(mode.rawValue)" }
    private func persistGains() {
        guard let cacheURL, let bytes = try? JSONEncoder().encode(gains) else { return }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var root = base; var values = URLResourceValues(); values.isExcludedFromBackup = true; try? root.setResourceValues(values)
        try? bytes.write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private static func accessFailure(_ error: Error) -> Bool {
        if case APIError.signInRequired = error { return true }
        if case APIError.rejected(let status, _, _) = error { return [401, 403].contains(status) }
        return false
    }
}
