import XCTest
@testable import ArrifyCore
final class RemoteControlPolicyTests: XCTestCase {
    func testNativeCandidateUsesDocumentedAvailabilityWithoutClaimingFieldSupport() {
        for version in [(18,0,0),(26,0,0),(26,6,0)] {
            XCTAssertFalse(RemoteControlPolicy.usesNative(major:version.0,minor:version.1,patch:version.2))
        }
        for version in [(27,0,0),(27,0,1),(27,0,2),(27,1,0),(27,1,1),(27,1,2),(27,2,0),(27,2,1),(27,3,0),(28,0,0)] {
            XCTAssertTrue(RemoteControlPolicy.usesNative(major:version.0,minor:version.1,patch:version.2))
        }
    }
    func testOwnershipNoticeDoesNotHideDifferentFailures() {
        let ownership="Another device is playing. Choose Play here to transfer playback."
        XCTAssertNil(RemoteControlPolicy.supplementaryMessage(ownership,needsTakeover:true))
        XCTAssertEqual(RemoteControlPolicy.supplementaryMessage(ownership,needsTakeover:false),ownership)
        XCTAssertEqual(RemoteControlPolicy.supplementaryMessage("Network unavailable",needsTakeover:true),"Network unavailable")
    }
    func testSeekClampsFinitePositionsAndRejectsUnknownDuration() {
        XCTAssertNil(RemoteControlPolicy.seek(.nan,duration:100))
        XCTAssertNil(RemoteControlPolicy.seek(.infinity,duration:100))
        XCTAssertNil(RemoteControlPolicy.seek(10,duration:0))
        XCTAssertNil(RemoteControlPolicy.seek(10,duration:.infinity))
        XCTAssertEqual(RemoteControlPolicy.seek(-2,duration:100),0)
        XCTAssertEqual(RemoteControlPolicy.seek(120,duration:100),100)
    }
}
