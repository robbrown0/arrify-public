import XCTest
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
@testable import Arrify

final class SystemMediaControlTests: XCTestCase {
    @MainActor func testReplacementPlayerKeepsCommandsAndMovesSessionBinding() {
        let old=AVPlayer(), replacement=AVPlayer(), other=AVPlayer()
        let controls=PlayerSystemSession(player:old), unrelated=PlayerSystemSession(player:other)
        let commands=controls.commands
        unrelated.publish([MPMediaItemPropertyTitle:"Unrelated"],playing:false)
        controls.replacePlayer(replacement)
        controls.replacePlayer(replacement)
        XCTAssertEqual(controls.session.players.count,1)
        XCTAssertTrue(controls.session.players.first === replacement)
        XCTAssertTrue(controls.commands === commands)
        XCTAssertTrue(unrelated.session.players.first === other)
        XCTAssertEqual(unrelated.info?[MPMediaItemPropertyTitle] as? String,"Unrelated")
        XCTAssertEqual(old.rate,0); XCTAssertEqual(replacement.rate,0); XCTAssertEqual(other.rate,0)
    }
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
