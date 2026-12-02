import XCTest
import UIKit

final class RemoteCompatibilityTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor func testRemoteOwnershipBannerIsNotDuplicatedWithAccessibilityText() {
        let app = openRemoteOwner(largeText: true)
        let action = app.buttons["takeOverPlayback"]
        XCTAssertTrue(action.waitForExistence(timeout: 15))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "Playing on another device")).count, 1)
        XCTAssertFalse(app.staticTexts["playbackStatusMessage"].exists)
        XCTAssertFalse(app.buttons["retryPlayback"].exists)
        XCTAssertTrue(action.isHittable)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(app.buttons["tabletNavigationMenu"].isHittable)
            XCTAssertFalse(app.otherElements["tabletSidebar"].exists)
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "One ownership banner with accessibility text"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testLongTitleRemotePlayerControlsRemainReachableAfterRotation() {
        let app = openRemoteOwner(largeText: false)
        defer { XCUIDevice.shared.orientation = .portrait }
        let expand = app.buttons["expandPlayer"]
        XCTAssertTrue(expand.waitForExistence(timeout: 15))
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            waitForMiniPlayer(in: app, orientation: orientation)
            XCTAssertTrue(expand.isHittable)
            expand.tap()
            let close = app.buttons["Close player"]
            XCTAssertTrue(close.waitForExistence(timeout: 10))
            let control = app.buttons["expandedPlayPause"]
            if !control.isHittable { app.swipeUp() }
            XCTAssertTrue(control.isHittable)
            XCTAssertFalse(app.staticTexts["playbackStatusMessage"].exists)
            XCTAssertTrue(app.buttons["fullScreenTakeOverPlayback"].exists)
            if !close.isHittable { app.swipeDown() }
            close.tap()
            XCTAssertTrue(expand.waitForExistence(timeout: 10))
            waitForMiniPlayer(in: app, orientation: orientation)
        }
    }

    @MainActor private func waitForMiniPlayer(in app: XCUIApplication, orientation: UIDeviceOrientation) {
        // The underlying mini player can exist while its full-screen cover is still
        // dismissing. Wait for both dismissal and the requested rotation's layout
        // before checking reachability or starting the next transition.
        let expand = app.buttons["expandPlayer"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = app.frame
            let rotated = orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
            return rotated && !app.buttons["Close player"].exists && expand.exists && expand.isHittable
        }, object: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: 10)
        if result != .completed {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Mini player not ready after rotation or dismissal: \(orientation.rawValue)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertEqual(result, .completed, "Mini player must be reachable in the requested orientation after dismissal")
    }

    @MainActor private func openRemoteOwner(largeText: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchEnvironment["ARRIFY_UI_LONG_TITLE"] = "1"
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 30))
        let username = app.textFields["username"]
        reveal(username, in: form, app: app)
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        username.tap(); username.typeText("listener")
        let password = app.secureTextFields["password"]
        reveal(password, in: form, app: app)
        password.tap(); password.typeText("fixture")
        let signIn = app.buttons["signIn"]
        reveal(signIn, in: form, app: app)
        signIn.tap()
        return app
    }

    @MainActor private func reveal(_ element: XCUIElement, in form: XCUIElement, app: XCUIApplication) {
        // A Form can report its full-screen frame even while the keyboard covers it.
        // Keep short, non-flinging drags inside the unobscured area; a full swipe
        // can hit the keyboard or scroll past a lazily mounted accessibility row.
        for _ in 0..<12 {
            if element.exists && element.isHittable { break }
            let frame = form.frame.intersection(app.frame)
            let navigationBar = app.navigationBars.firstMatch
            let keyboard = app.keyboards.firstMatch
            let top = max(frame.minY, navigationBar.exists ? navigationBar.frame.maxY : frame.minY) + 12
            let bottom = min(frame.maxY, keyboard.exists ? keyboard.frame.minY : frame.maxY) - 12
            XCTAssertGreaterThan(bottom - top, 60, "Sign-in form must have an unobscured scroll area")
            let distance = min(160, (bottom - top) * 0.4)
            // Recover in either direction if a row is already above the visible area.
            let scrollDown = element.exists && element.frame.midY < (top + bottom) / 2
            let middle = (top + bottom) / 2
            let startY = middle + (scrollDown ? -distance : distance) / 2
            let endY = middle + (scrollDown ? distance : -distance) / 2
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: frame.minX + 10 - app.frame.minX, dy: startY - app.frame.minY))
            let end = origin.withOffset(CGVector(dx: frame.minX + 10 - app.frame.minX, dy: endY - app.frame.minY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        if !element.exists || !element.isHittable {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Unreachable sign-in control: \(element.identifier)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertTrue(element.exists && element.isHittable, "Sign-in control must be reachable: \(element.identifier)")
    }
}
