import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
import CoreMedia
import MediaToolbox
import Synchronization
@testable import Arrify

extension PlaybackTransitionTests {
    @MainActor func testEqualizerChangesOnTheSameCachedItemWhileNetworkIsUnavailable() async throws {
        let (player, transport) = try await fixture(cachedNext: true, monitorNetwork: false)
        defer { var value = NativeSoundPreferences(); value.equalizer = .off; player.sound.set(value); player.stop() }
        let item = try XCTUnwrap(player.player.currentItem)
        await player.sound.configure()
        await transport.setNetworkUnavailable(true)
        var value = NativeSoundPreferences(); value.equalizer = .bass
        player.sound.set(value)
        for _ in 0..<500 where item.audioMix == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(item.audioMix)
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertTrue(player.isPlaying)
        let before = item.currentTime().seconds
        for _ in 0..<300 where item.currentTime().seconds <= before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(item.currentTime().seconds,before)
        player.sound.set(NativeSoundPreferences())
        XCTAssertNil(item.audioMix)
        value.equalizer = .warm; player.sound.set(value)
        for _ in 0..<500 where item.audioMix == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(item.audioMix, "Disabling and re-enabling effects must attach to the existing item again")
        XCTAssertTrue(player.player.currentItem === item)
    }
}

@MainActor final class NativeLoudnessSignalTests: XCTestCase {
    func testSourceBoundGainReachesDecodedAudioWithoutRewritingTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appending(path: "tone.wav")
        try writeTone(to: input)
        let original = try Data(contentsOf: input), source = String(repeating: "a", count: 64)
        let transport = LoudnessSignalTransport(), api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let suite = "sound-test-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = NativeSoundController(api: api, defaults: defaults, root: root.appending(path: "levels"))
        defer { sound.stop() }
        let probe = RenderedSignalProbe()
        sound.renderObserverForTesting = { samples, channels, offset, rate in
            probe.append(samples, channels: channels, offset: offset, rate: rate)
        }
        await sound.configure()
        var preferences = NativeSoundPreferences(); preferences.normalization = .track; sound.set(preferences)
        let item = AVPlayerItem(url: input), decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let media = try decoder.decode(MediaItem.self, from: Data("""
        {"track_id":17,"source_revision":"\(source)","profile":"original","state":"ready","mime_type":"audio/wav","size_bytes":\(original.count)}
        """.utf8))
        sound.prepare(item, media: media)
        for _ in 0..<500 where item.audioMix == nil || sound.analyzing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(item.audioMix)
        XCTAssertFalse(sound.analyzing)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        let player = AVPlayer(playerItem: item)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        player.play()
        for _ in 0..<1500 where !probe.ready { try await Task.sleep(for: .milliseconds(10)) }
        let signal = try XCTUnwrap(probe.signal, "The actual player must render the complete one-second source")
        let settled = signal.samples.dropFirst(Int(signal.rate * 0.1))
        let rms = sqrt(settled.reduce(0) { $0 + Double($1 * $1) } / Double(settled.count))
        print("SIGNAL LIVE frames=\(signal.samples.count) rate=\(signal.rate) rms=\(rms)")
        XCTAssertEqual(rms, 0.1 / sqrt(2) * pow(10, -6 / 20), accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    // Diagnostic control: no Arrify controller, gain or DSP participates.
    func testTransparentOfflineReaderControl() async throws {
        let input = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: input) }
        try writeTone(to: input)
        let asset = AVURLAsset(url: input), tracks = try await asset.loadTracks(withMediaType: .audio)
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: nil,
            init: nil, finalize: nil, prepare: nil, unprepare: nil,
            process: { tap, count, _, buffers, framesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flagsOut, nil, framesOut)
                if status != noErr { framesOut.pointee = 0 }
            })
        var tap: MTAudioProcessingTap?
        XCTAssertEqual(MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap), noErr)
        let parameters = AVMutableAudioMixInputParameters(track: try XCTUnwrap(tracks.first)); parameters.audioTapProcessor = try XCTUnwrap(tap)
        let mix = AVMutableAudioMix(); mix.inputParameters = [parameters]
        let samples = try await Task.detached { try Self.read(asset, tracks: tracks, mix: mix) }.value
        let rms = sqrt(samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, samples.count)))
        print("SIGNAL TRANSPARENT frames=\(samples.count) rms=\(rms)")
        XCTAssertEqual(rms, 0.1 / sqrt(2), accuracy: 0.001)
    }

    private func writeTone(to input: URL) throws {
        let rate = 48000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)); buffer.frameLength = 48000
        for frame in 0..<48000 { buffer.floatChannelData![0][frame] = Float(sin(Double(frame) * 2 * Double.pi * 1000 / rate) * 0.1) }
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: input, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false])
            try writer.write(from: buffer)
        }
    }
    nonisolated private static func read(_ asset: AVAsset, tracks: [AVAssetTrack], mix: AVAudioMix) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix; reader.add(output); XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(data)
            var block = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = block.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            XCTAssertEqual(status, noErr); samples += block
        }
        XCTAssertEqual(reader.status, .completed)
        return samples
    }
}

/// One render producer writes preallocated storage. A release/acquire flag makes
/// its complete, immutable snapshot visible to the test without render locks.
private final class RenderedSignalProbe: @unchecked Sendable {
    private let completed = Atomic<Int>(0)
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: 384000)
    private var written = 0
    private var target = 0
    private var sampleRate: Double = 0
    init() { storage.initialize(repeating: 0, count: 384000) }
    deinit { storage.deinitialize(count: 384000); storage.deallocate() }
    var ready: Bool { completed.load(ordering: .acquiring) > 0 }
    var signal: (samples: [Float], rate: Double)? {
        let count = completed.load(ordering: .acquiring)
        guard count > 0 else { return nil }
        return (Array(UnsafeBufferPointer(start: storage, count: count)), sampleRate)
    }
    func append(_ samples: UnsafeBufferPointer<Float>, channels: UInt32, offset: UInt32, rate: Double) {
        guard offset == 0, channels > 0, rate.isFinite, (8000...384000).contains(rate) else { return }
        if target == 0 { sampleRate = rate; target = Int(rate.rounded()) }
        guard rate == sampleRate, written < target else { return }
        let count = min(samples.count / Int(channels), target - written)
        for frame in 0..<count { storage[written + frame] = samples[frame * Int(channels)] }
        written += count
        if written == target { completed.store(written, ordering: .releasing) }
    }
}

private actor LoudnessSignalTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var level = "off"
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path == "/api/v1/native/sound" {
            if let bytes = request.httpBody, let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] { level = value["leveling"] as? String ?? "off" }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["leveling": level, "gapless": false]))
        }
        if path == "/api/v1/native/sound/leveling" {
            let data: [String: Any] = ["track_id":17,"source_revision":String(repeating:"a",count:64),"mode":"track","status":"ready","gain_db":-6]
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: data))
        }
        return try await fallback.send(request)
    }
}

extension PlaybackTransitionTests {
    @MainActor func testGaplessDownloadedTransitionKeepsEngineAndAdvancesOnceOffline() async throws {
        let (player, transport) = try await fixture(monitorNetwork: false)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer {
            player.sound.set(NativeSoundPreferences()); player.stop(); downloads.clear()
            try? FileManager.default.removeItem(at: root)
        }
        await player.sound.configure()
        await transport.setNetworkUnavailable(true)
        await player.playDownloaded(collection)
        var preferences = NativeSoundPreferences(); preferences.transition = .gapless
        player.sound.set(preferences)
        await player.send("seek", seek: 174)
        for _ in 0..<500 where !player.soundTransitionPrepared { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.soundTransitionPrepared)
        let engine = player.player, old = try XCTUnwrap(engine.currentItem)
        XCTAssertEqual(engine.items().count, 2, "An arm contains only the current and one verified successor")
        let next = try XCTUnwrap(engine.items().dropFirst().first)
        for _ in 0..<800 where player.currentTrackID == 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.currentTrackID, 2)
        XCTAssertTrue(player.player === engine)
        XCTAssertTrue(engine.currentItem === next, "Adoption must reuse the exact prepared file item")
        for _ in 0..<300 where !player.isPlaying || engine.currentTime().seconds <= 0.05 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(engine.currentTime().seconds, 0.05, "The adopted file must produce clock progress")
        XCTAssertTrue(engine.currentItem === next)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: old)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.currentTrackID, 2, "The old end callback must not advance a second time")
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 0)
        XCTAssertEqual((engine.currentItem?.asset as? AVURLAsset)?.url, downloads.file(collection.songs[1]))
    }

    @MainActor func testCrossfadeDownloadedPromotionAndPauseStopBothEnginesOffline() async throws {
        let (player, transport) = try await fixture(monitorNetwork: false)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer {
            player.sound.set(NativeSoundPreferences()); player.stop(); downloads.clear()
            try? FileManager.default.removeItem(at: root)
        }
        await player.sound.configure(); await transport.setNetworkUnavailable(true)
        await player.playDownloaded(collection)
        var preferences = NativeSoundPreferences(); preferences.transition = .crossfade; preferences.crossfadeSeconds = 6
        player.sound.set(preferences)
        await player.send("seek", seek: 172)
        let outgoing = player.player
        for _ in 0..<500 where !player.soundTransitionPrepared && !player.soundTransitionOverlapping { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.soundTransitionPrepared || player.soundTransitionOverlapping)
        for _ in 0..<800 where !player.soundTransitionOverlapping { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.soundTransitionOverlapping)
        XCTAssertEqual(player.currentTrackID, 2)
        let incoming = player.player
        XCTAssertFalse(incoming === outgoing)
        XCTAssertGreaterThan(outgoing.rate, 0)
        XCTAssertGreaterThan(incoming.rate, 0)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertGreaterThan(incoming.volume, 0)
        XCTAssertLessThan(incoming.volume, 1)
        XCTAssertEqual(incoming.volume + outgoing.volume, 1, accuracy: 0.02)
        await player.send("pause")
        XCTAssertEqual(incoming.rate, 0)
        XCTAssertEqual(outgoing.rate, 0)
        XCTAssertFalse(player.soundTransitionOverlapping)
        XCTAssertEqual(player.currentTrackID, 2)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(incoming.rate, 0, "A cancelled fade must never resume its promoted player")
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 0)
    }

    @MainActor func testEndOfSongTimerAndCallRevokeAnArmedGaplessTransition() async throws {
        let (player, transport) = try await fixture(monitorNetwork: false)
        let (downloads, collection, root) = try await permanentDownloads(player)
        defer {
            player.sound.set(NativeSoundPreferences()); player.stop(); downloads.clear()
            try? FileManager.default.removeItem(at: root)
        }
        await player.sound.configure(); await transport.setNetworkUnavailable(true)
        await player.playDownloaded(collection)
        var preferences = NativeSoundPreferences(); preferences.transition = .gapless
        player.sound.set(preferences)
        for _ in 0..<500 where !player.soundTransitionPrepared { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.soundTransitionPrepared)
        player.setSleepTimer(.endOfSong)
        XCTAssertFalse(player.soundTransitionPrepared)
        XCTAssertEqual(player.player.actionAtItemEnd, .pause)
        await player.send("seek", seek: 179)
        for _ in 0..<500 where player.showsPauseControl { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.currentTrackID, 1)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.soundTransitionPrepared)
        player.setSleepTimer(.off)
        await player.send("resume")
        for _ in 0..<500 where !player.soundTransitionPrepared { try await Task.sleep(for: .milliseconds(10)) }
        player.handleAudioSessionLifecycle(.inactive(.unknown))
        XCTAssertFalse(player.soundTransitionPrepared)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(player.player.actionAtItemEnd, .pause)
    }
}

extension PlaybackTransitionTests {
    @MainActor func testGaplessCachedTransitionCommitsOneFencedNextWithoutNetwork() async throws {
        let (player, transport) = try await fixture(cachedNext: true, windowSize: 4, monitorNetwork: false)
        defer { player.sound.set(NativeSoundPreferences()); player.stop() }
        await player.sound.configure()
        let before = try XCTUnwrap(player.state)
        var preferences = NativeSoundPreferences(); preferences.transition = .gapless
        player.sound.set(preferences)
        // The legacy seek control needs its server ACK. Establish the old
        // song's real near-end position before simulating total network loss;
        // the automatic cached transition itself must then remain local.
        await player.send("seek", seek: 174)
        for _ in 0..<300 where player.player.currentTime().seconds < 174 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(player.player.currentTime().seconds, 174)
        await transport.setNetworkUnavailable(true)
        for _ in 0..<500 where !player.soundTransitionPrepared { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.soundTransitionPrepared)
        let engine = player.player, next = try XCTUnwrap(engine.items().dropFirst().first)
        XCTAssertEqual(engine.items().count, 2, "Read-ahead cannot leave an unarmed third item in the engine")
        for _ in 0..<800 where player.currentTrackID == before.currentTrackId { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.currentTrackID, before.upcomingTrackIds?.first)
        XCTAssertTrue(player.player === engine)
        XCTAssertTrue(engine.currentItem === next)
        XCTAssertEqual(player.state?.playId, before.playId + 1)
        XCTAssertEqual(player.state?.ownerEpoch, before.ownerEpoch)
        for _ in 0..<300 where !player.isPlaying || engine.currentTime().seconds <= 0.05 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(engine.currentTime().seconds, 0.05, "The cached successor must actually advance")
        XCTAssertTrue(engine.currentItem === next)
        let requests = await transport.nextRequests
        XCTAssertEqual(requests, 0)
    }
}
