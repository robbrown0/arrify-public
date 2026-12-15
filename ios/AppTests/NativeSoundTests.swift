import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
import CoreMedia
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
        try await readSignal(retainItem: false)
    }
    func testRetainedOwnerSourceBoundGain() async throws {
        try await readSignal(retainItem: true)
    }
    private func readSignal(retainItem: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appending(path: "tone.wav"), rate = 48000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)); buffer.frameLength = 48000
        for frame in 0..<48000 { buffer.floatChannelData![0][frame] = Float(sin(Double(frame)*2*Double.pi*1000/rate)*0.1) }
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: input, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false])
            try writer.write(from: buffer)
        }
        let dryFile = try AVAudioFile(forReading: input)
        let dry = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: dryFile.processingFormat, frameCapacity: AVAudioFrameCount(dryFile.length)))
        try dryFile.read(into: dry)
        let dryValues = UnsafeBufferPointer(start: try XCTUnwrap(dry.floatChannelData?[0]), count: Int(dry.frameLength))
        let dryRMS = sqrt(dryValues.reduce(0) { $0 + Double($1 * $1) } / Double(dryValues.count))
        print("SIGNAL dryFile frames=\(dry.frameLength) rms=\(dryRMS)")
        XCTAssertEqual(dryRMS, 0.1 / sqrt(2), accuracy: 0.001)
        let original = try Data(contentsOf: input), source = String(repeating: "a", count: 64)
        let transport = LoudnessSignalTransport(), api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let suite = "sound-test-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = NativeSoundController(api: api, defaults: defaults, root: root.appending(path: "levels"))
        defer { sound.stop() }
        await sound.configure()
        var preferences = NativeSoundPreferences(); preferences.normalization = .track; sound.set(preferences)
        let item = AVPlayerItem(url: input), decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let media = try decoder.decode(MediaItem.self, from: Data("""
        {"track_id":17,"source_revision":"\(source)","profile":"original","state":"ready","mime_type":"audio/wav","size_bytes":\(original.count)}
        """.utf8))
        sound.prepare(item, media: media)
        for _ in 0..<500 where item.audioMix == nil || sound.analyzing { try await Task.sleep(for: .milliseconds(10)) }
        let mix = try XCTUnwrap(item.audioMix)
        let owner = retainItem ? item : nil
        defer { withExtendedLifetime(owner) {} }
        weak var weakOwner = item
        print("SIGNAL lifetime retain=\(retainItem)")
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: item.asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix; reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            if samples.isEmpty, let description = CMSampleBufferGetFormatDescription(sample), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) {
                print("SIGNAL readerFormat \(asbd.pointee) ready=\(CMSampleBufferDataIsReady(sample))")
            }
            if weakOwner == nil { print("SIGNAL OWNER_RELEASED") }
            let length = CMBlockBufferGetDataLength(data)
            var block = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = block.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            XCTAssertEqual(status, noErr); samples += block
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(samples.count, 40000)
        let settled = samples.dropFirst(4800)
        let rms = sqrt(settled.reduce(0) { $0 + Double($1*$1) } / Double(max(1, settled.count)))
        print("SIGNAL ownerAlive=\(weakOwner != nil) retained=\(retainItem)")
        print("SIGNAL mixed frames=\(samples.count) rms=\(rms) status=\(reader.status.rawValue)")
        XCTAssertEqual(rms, 0.1 / sqrt(2) * pow(10, -6 / 20), accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: input), original)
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
