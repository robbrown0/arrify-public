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
        try await Task.sleep(for: .milliseconds(200))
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
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: item.asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix; reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(data)
            var block = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = block.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            XCTAssertEqual(status, noErr); samples += block
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(samples.count, 40000)
        let settled = samples.dropFirst(4800)
        let rms = sqrt(settled.reduce(0) { $0 + Double($1*$1) } / Double(max(1, settled.count)))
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
