import XCTest
@testable import ArrifyCore

final class SoundProcessingTests: XCTestCase {
    private func process(_ values: [Float], preset: NativeSoundPreferences.Equalizer = .off, gain: Float = 0) throws -> [Float] {
        let kernel = try XCTUnwrap(SoundProcessingKernel()); kernel.prepare(sampleRate: 48000, channels: 1)
        kernel.configure(equalizer: preset, gainDB: gain); kernel.beginBlock()
        var samples = values
        samples.withUnsafeMutableBufferPointer { kernel.process($0.baseAddress!, frames: $0.count, channels: 1) }
        return samples
    }
    func testDefaultIsUnprocessedAndBypassPreservesOrdinarySamples() throws {
        let preferences = NativeSoundPreferences()
        XCTAssertTrue(preferences.valid); XCTAssertFalse(preferences.needsAudioTap); XCTAssertEqual(preferences.transition, .off)
        let input = (0..<1000).map { Float(sin(Double($0) * 0.1) * 0.2) }
        XCTAssertEqual(try process(input), input)
    }
    func testNormalizationGainSettlesAndCorruptSamplesCannotEscapeFiniteOutput() throws {
        let output = try process(Array(repeating: Float(0.2), count: 48000), gain: -6)
        XCTAssertEqual(output.last!, 0.2 * pow(10, -6 / 20), accuracy: 0.0001)
        let bad = try process([.nan, .infinity, -.infinity, 2, -2], preset: .bass, gain: 12)
        XCTAssertTrue(bad.allSatisfy { $0.isFinite && abs($0) <= 1 })
    }
    func testEqualizerPresetsChangeFrequencyResponseWithoutClipping() throws {
        let tone: (Double) -> [Float] = { frequency in (0..<48000).map { Float(sin(Double($0)*2*Double.pi*frequency/48000)*0.1) } }
        let rms: ([Float]) -> Double = { values in sqrt(values.suffix(24000).reduce(0) { $0 + Double($1*$1) } / 24000) }
        let low = try process(tone(60), preset: .bass), high = try process(tone(8000), preset: .bass)
        XCTAssertGreaterThan(rms(low), rms(high) * 1.4)
        for preset in NativeSoundPreferences.Equalizer.allCases {
            XCTAssertTrue(try process(tone(1000), preset: preset, gain: 12).allSatisfy { $0.isFinite && abs($0) <= 1 })
        }
    }
    func testPlanarChannelsMatchInterleavedProcessingAndInvalidFormatsBypass() throws {
        let left = (0..<1000).map { Float(sin(Double($0)*0.1)*0.1) }, right = left.map { -$0 }
        let a = try XCTUnwrap(SoundProcessingKernel()), b = try XCTUnwrap(SoundProcessingKernel())
        for kernel in [a,b] { kernel.prepare(sampleRate: 48000, channels: 2); kernel.configure(equalizer: .warm, gainDB: -3); kernel.beginBlock() }
        var interleaved = zip(left,right).flatMap { [$0.0,$0.1] }, l = left, r = right
        interleaved.withUnsafeMutableBufferPointer { a.process($0.baseAddress!, frames: 1000, channels: 2) }
        l.withUnsafeMutableBufferPointer { b.process($0.baseAddress!, frames: 1000, channels: 1) }
        r.withUnsafeMutableBufferPointer { b.process($0.baseAddress!, frames: 1000, channels: 1, channelOffset: 1) }
        XCTAssertEqual(interleaved, zip(l,r).flatMap { [$0.0,$0.1] })
        b.prepare(sampleRate: .nan, channels: 2)
        var unchanged = left
        unchanged.withUnsafeMutableBufferPointer { b.process($0.baseAddress!, frames: 1000, channels: 1) }
        XCTAssertEqual(unchanged,left)
    }
    func testLoudnessMetadataMustMatchTheExactSourceAndRemainBounded() throws {
        let source = String(repeating: "a", count: 64)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let value = try decoder.decode(SourceLoudness.self, from: Data("""
        {"track_id":17,"source_revision":"\(source)","status":"ready","mode":"track","gain_db":-4}
        """.utf8))
        XCTAssertTrue(value.valid(track: 17, source: source, mode: .track))
        XCTAssertFalse(value.valid(track: 18, source: source, mode: .track))
        XCTAssertFalse(value.valid(track: 17, source: String(repeating: "b", count: 64), mode: .track))
        XCTAssertFalse(value.valid(track: 17, source: source, mode: .album))
        var preferences = NativeSoundPreferences(); preferences.crossfadeSeconds = .infinity
        XCTAssertFalse(preferences.valid)
    }
}
