import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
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
