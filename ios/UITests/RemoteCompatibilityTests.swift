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
        }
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
        reveal(username, in: form)
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        username.tap(); username.typeText("listener")
        let password = app.secureTextFields["password"]
        reveal(password, in: form)
        password.tap(); password.typeText("fixture")
        let signIn = app.buttons["signIn"]
        reveal(signIn, in: form)
        signIn.tap()
        return app
    }

    @MainActor private func reveal(_ element: XCUIElement, in form: XCUIElement) {
        // At accessibility sizes the Form lazily mounts account rows below the fold.
        // Scroll the real sign-in form rather than bypassing login or reducing text size.
        for _ in 0..<8 {
            if element.exists && element.isHittable { break }
            form.swipeUp()
        }
        XCTAssertTrue(element.exists && element.isHittable, "Sign-in control must be reachable")
    }
}
