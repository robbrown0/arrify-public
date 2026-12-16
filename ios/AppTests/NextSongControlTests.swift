import XCTest
import UIKit
@testable import Arrify

@MainActor final class NextSongControlTests: XCTestCase {
    func testTapNextAndHeldReleaseAreDistinctAndAccessibilityStillWorks() {
        let button = NextHoldButton()
        var taps = 0, starts = 0, ends = 0
        button.onTap = { taps += 1 }
        button.onBegin = { starts += 1; return true }
        button.onEnd = { ends += 1 }
        button.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(taps, 1)
        button.beginHold(); button.endHold()
        button.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 1); XCTAssertEqual(taps, 1)
        button.endHold(); XCTAssertEqual(ends, 1)
        XCTAssertTrue(button.accessibilityActivate()); XCTAssertEqual(taps, 2)
    }
    func testUnavailableHoldDoesNotBecomeAnUnexpectedSkip() {
        let button = NextHoldButton()
        var taps = 0
        button.onTap = { taps += 1 }; button.onBegin = { false }
        button.beginHold(); button.endHold(); button.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(taps, 0)
    }
}
