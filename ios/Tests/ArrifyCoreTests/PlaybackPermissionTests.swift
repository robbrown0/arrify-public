import XCTest
@testable import ArrifyCore
final class PlaybackPermissionTests: XCTestCase {
    func testKnownRevocationCannotBeClearedByPlayActivationOrInterruptionAdvice() {
        var permission = PlaybackPermission()
        permission.userPlayAfterSessionActivation()
        permission.revokeAuthorization()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.interruptionEnded(shouldResume: true)
        permission.userPlayAfterSessionActivation()
        XCTAssertTrue(permission.authorizationRevoked)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.confirmAuthorization()
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPause()
        permission.confirmAuthorization()
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true), "Authentication is not a new Play tap")
    }
    func testRestoredSessionRequiresUserIntent() {
        let permission = PlaybackPermission()
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testInterruptionResumesOnlyWithSystemConsent() {
        var permission = PlaybackPermission(); permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.interruptionEnded(shouldResume: false)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.interruptionEnded(shouldResume: true)
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testExplicitPauseDuringCallWins() {
        var permission = PlaybackPermission(); permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.userPause()
        permission.interruptionEnded(shouldResume: true)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testExplicitPlayRecoversWhenInterruptionEndNeverArrives() {
        var permission = PlaybackPermission(); permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.userPause() // CarPlay disconnects while the app is suspended.
        permission.userPlay() // A shared server command alone cannot clear the interruption.
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPlayAfterSessionActivation()
        XCTAssertFalse(permission.interrupted)
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testDisconnectAndDelayedInterruptionEndCannotUndoExplicitPause() {
        var permission = PlaybackPermission(); permission.userPlay()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        permission.userPlayAfterSessionActivation()
        permission.userPause()
        permission.interruptionEnded(shouldResume: true)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testFreshInterruptionAfterRecoveryStillBlocksPlayback() {
        var permission = PlaybackPermission(); permission.userPlayAfterSessionActivation()
        permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testOwnershipAndReadinessFencePlayback() {
        var permission = PlaybackPermission(); permission.userPlay()
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: false, serverPlaying: true, mediaReady: true))
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: false))
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: false, mediaReady: true))
    }
    func testReconciliationBlocksWithoutManufacturingUserPause() {
        var permission = PlaybackPermission(); permission.userPlay()
        permission.beginReconciliation()
        XCTAssertFalse(permission.needsUserResume)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPlayAfterSessionActivation()
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.finishReconciliation(confirmed: true)
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
    func testReconciliationCannotUndoPauseOrDeniedSystemResumption() {
        for interruption in [false, true] {
            var permission = PlaybackPermission(); permission.userPlay(); permission.beginReconciliation()
            if interruption {
                permission.interruptionBegan(wasPlaying: true, ownsOutput: true)
                permission.interruptionEnded(shouldResume: false)
            } else { permission.userPause() }
            permission.finishReconciliation(confirmed: true)
            XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        }
    }
    func testUnconfirmedReconciliationRequiresANewExplicitPlay() {
        var permission = PlaybackPermission(); permission.userPlay(); permission.beginReconciliation()
        permission.finishReconciliation(confirmed: false)
        XCTAssertFalse(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
        permission.userPlayAfterSessionActivation()
        permission.finishReconciliation(confirmed: false) // A duplicate completion cannot revoke new intent.
        XCTAssertTrue(permission.allowsPlayback(ownsOutput: true, serverPlaying: true, mediaReady: true))
    }
}

extension PlaybackPermissionTests {
    func testHeartbeatSequenceSurvivesRelaunchAndClockRollback() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sequence = HeartbeatSequence()
        let first = sequence.next(at: now)
        XCTAssertGreaterThan(first, 245) // Previously accepted by build 1/2 before restart.
        let second = sequence.next(at: now)
        XCTAssertGreaterThan(second, first)
        var restored = HeartbeatSequence(previous: second)
        XCTAssertGreaterThan(restored.next(at: now.addingTimeInterval(-3600)), second)
    }
}
