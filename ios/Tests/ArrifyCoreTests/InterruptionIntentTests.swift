import XCTest
@testable import ArrifyCore

final class InterruptionIntentTests: XCTestCase {
    func testDuplicateBeginPreservesOriginalResumeIntent() {
        var permission = PlaybackPermission()
        permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.interruptionBegan(wasPlaying: false, ownsOutput: true)
        permission.interruptionEnded(shouldResume: true)
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testUserPauseDuringInterruptionStillWinsOverDuplicateBeginAndResume() {
        var permission = PlaybackPermission()
        permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.userPause()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.interruptionEnded(shouldResume: true)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testRecommendationNotToResumeAndOwnerChangeNeverStartAudio() {
        var permission = PlaybackPermission()
        permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.interruptionEnded(shouldResume: false)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPlayAfterSessionActivation()
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: false, serverPlaying: true, mediaReady: true))
    }
}
