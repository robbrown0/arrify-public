import XCTest
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
@testable import Arrify

final class SystemMediaControlTests: XCTestCase {
    @MainActor func testSessionMetadataDoesNotActivateOrAlterEitherPlayer() {
        let music=AVPlayer(), book=AVPlayer()
        let musicControls=PlayerSystemSession(player:music), bookControls=PlayerSystemSession(player:book)
        musicControls.publish([MPMediaItemPropertyTitle:"Music"],playing:false)
        bookControls.publish([MPMediaItemPropertyTitle:"Book"],playing:false)
        XCTAssertEqual(music.rate,0); XCTAssertEqual(book.rate,0)
        XCTAssertNil(music.currentItem); XCTAssertNil(book.currentItem)
        XCTAssertFalse(musicControls.commands === bookControls.commands)
        musicControls.clear()
        XCTAssertNil(musicControls.info)
        XCTAssertEqual(bookControls.info?[MPMediaItemPropertyTitle] as? String,"Book")
        bookControls.clear()
        XCTAssertNil(bookControls.info)
    }
    @MainActor func testClearingAnIdleSessionDoesNotPauseAnotherPlayersAudio() async throws {
        let url=try UITestAudiobookAudio.make(seconds:30)
        defer { try? FileManager.default.removeItem(at:url) }
        let player=AVPlayer(url:url)
        let idle=PlayerSystemSession(player:AVPlayer())
        player.play()
        for _ in 0..<200 where player.timeControlStatus != .playing { try await Task.sleep(for:.milliseconds(20)) }
        let before=player.currentTime().seconds
        idle.publish([MPMediaItemPropertyTitle:"Remote placeholder"],playing:false)
        idle.clear()
        try await Task.sleep(for:.milliseconds(300))
        XCTAssertGreaterThan(player.currentTime().seconds,before)
        player.pause()
    }
}
