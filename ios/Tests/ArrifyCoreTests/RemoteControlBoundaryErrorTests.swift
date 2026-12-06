import XCTest
@testable import ArrifyCore

final class RemoteControlBoundaryErrorTests: XCTestCase {
    private final class UnsafeValue: NSObject {}
    func testUnsafeNestedErrorMetadataCannotCrossTheSystemReplyBoundary() throws {
        let unsafe = NSError(domain: "private-domain", code: Int.max, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "nested-private-domain", code: 123,
                userInfo: ["object": UnsafeValue()]),
            "secret": "private-value", "url": URL(string: "https://private.invalid")!])
        let safe = RemoteControlBoundaryError.sanitized(unsafe)
        XCTAssertEqual(safe.domain, NSURLErrorDomain)
        XCTAssertEqual(safe.code, NSURLErrorUnknown)
        XCTAssertTrue(safe.userInfo.isEmpty)
        // Only archive the sanitized error: archiving the original unsafe object
        // could raise an Objective-C exception rather than a catchable Swift Error.
        let bytes = try NSKeyedArchiver.archivedData(withRootObject: safe, requiringSecureCoding: true)
        let restored = try XCTUnwrap(NSKeyedUnarchiver.unarchivedObject(ofClass: NSError.self, from: bytes))
        XCTAssertEqual(restored.domain, NSURLErrorDomain)
        XCTAssertEqual(restored.code, NSURLErrorUnknown)
        XCTAssertTrue(restored.userInfo.isEmpty)
        XCTAssertNotNil(unsafe.userInfo[NSUnderlyingErrorKey], "Internal diagnostics/recovery keep the original")
    }
    func testCancellationAndBoundedNetworkCodesSurviveWithoutOriginalUserInfo() {
        for code in [NSURLErrorCancelled, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                     NSURLErrorUserAuthenticationRequired] {
            let original = NSError(domain: NSURLErrorDomain, code: code, userInfo: ["unsafe": UnsafeValue()])
            let safe = RemoteControlBoundaryError.sanitized(original)
            XCTAssertEqual(safe.code, code); XCTAssertTrue(safe.userInfo.isEmpty)
        }
        XCTAssertEqual(RemoteControlBoundaryError.sanitized(CancellationError()).code, NSURLErrorCancelled)
        XCTAssertEqual(RemoteControlBoundaryError.sanitized(NSError(domain: NSURLErrorDomain,
            code: Int.max)).code, NSURLErrorUnknown)
    }
}
