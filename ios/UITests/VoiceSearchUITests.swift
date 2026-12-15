import XCTest
import UIKit

@MainActor final class VoiceSearchUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor private func launch(_ mode: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_VOICE_SEARCH"] = mode
        if largeText, UIDevice.current.userInterfaceIdiom == .pad {
            app.launchEnvironment["ARRIFY_UI_TABLET_WIDTH"] = "320"
        }
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", largeText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Arrify"].waitForExistence(timeout: 30))
        let username = app.textFields["username"]
        for _ in 0..<6 where !username.exists || !username.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(username.waitForExistence(timeout: 10))
        XCTAssertTrue(username.isHittable)
        username.tap(); username.typeText("voice-search")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        for _ in 0..<6 where !app.buttons["signIn"].isHittable { app.swipeUp(velocity: .slow) }
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["voiceSearch"].waitForExistence(timeout: 3) || app.buttons["Search"].firstMatch.waitForExistence(timeout: 20))
        if !app.buttons["voiceSearch"].exists { app.buttons["Search"].firstMatch.tap() }
        XCTAssertTrue(app.buttons["voiceSearch"].waitForExistence(timeout: 10))
        return app
    }
    @MainActor func testSpokenSearchUsesExistingResultsAndPreservesAVisibleSearchField() {
        let app = launch("match")
        app.buttons["voiceSearch"].tap()
        let tablet = app.textFields["tabletSearch"], phone = app.searchFields.firstMatch
        let query = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (tablet.exists && tablet.value as? String == "Just Like a Pill") || (phone.exists && phone.value as? String == "Just Like a Pill")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [query], timeout: 20), .completed)
        XCTAssertTrue((tablet.exists && tablet.isHittable) || (phone.exists && phone.isHittable))
        XCTAssertTrue(app.buttons["songRow-1"].waitForExistence(timeout: 15), "The dictated query must reach the existing catalog results")
        if tablet.exists {
            assertTabletHeader(in: app)
            defer { XCUIDevice.shared.orientation = .portrait }
            XCUIDevice.shared.orientation = .landscapeLeft
            assertTabletHeader(in: app)
            let landscape = XCTAttachment(screenshot: app.screenshot()); landscape.name = "iPad voice search landscape header"; landscape.lifetime = .keepAlways; add(landscape)
            XCUIDevice.shared.orientation = .portrait
            assertTabletHeader(in: app)
        }
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search results"; image.lifetime = .keepAlways; add(image)
    }
    @MainActor func testPermissionDenialOffersSettingsAndKeepsTypedSearchAvailable() {
        let app = launch("denied")
        app.buttons["voiceSearch"].tap()
        XCTAssertTrue(app.staticTexts["Voice search needs permission"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Open Settings"].firstMatch.exists)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search permission"; image.lifetime = .keepAlways; add(image)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["voiceSearch"].waitForExistence(timeout: 10))
    }
    @MainActor func testVoiceSearchControlsRemainReachableAtAccessibilityTextSizes() {
        let app = launch("denied", largeText: true)
        let tablet = app.textFields["tabletSearch"]
        if tablet.exists {
            tablet.tap(); tablet.typeText("Miles")
            assertTabletHeader(in: app)
            let header = app.descendants(matching: .any)["tabletSearchHeader"].firstMatch
            XCTAssertLessThanOrEqual(header.frame.width, 320.5, "Exercise the real header at the minimum Split View layout width")
            let image = XCTAttachment(screenshot: app.screenshot()); image.name = "iPad voice search narrow accessibility header"; image.lifetime = .keepAlways; add(image)
        }
        app.buttons["voiceSearch"].tap()
        XCTAssertTrue(app.staticTexts["Voice search needs permission"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        let settings = app.descendants(matching: .any)["Open Settings"].firstMatch
        for _ in 0..<5 where !settings.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(settings.isHittable)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search accessibility layout"; image.lifetime = .keepAlways; add(image)
        app.buttons["Cancel"].tap()
    }
    @MainActor private func assertTabletHeader(in app: XCUIApplication) {
        let header = app.descendants(matching: .any)["tabletSearchHeader"].firstMatch
        let field = app.textFields["tabletSearch"]
        let mic = app.buttons["voiceSearch"], clear = app.buttons["Clear search"]
        let create = app.buttons["tabletCreatePlaylist"]
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        XCTAssertTrue(field.isHittable); XCTAssertGreaterThanOrEqual(field.frame.width, 44)
        for control in [mic, clear, create] {
            XCTAssertTrue(control.waitForExistence(timeout: 5))
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.5)
            XCTAssertTrue(header.frame.contains(control.frame), "Search actions must stay inside the header")
        }
        XCTAssertGreaterThanOrEqual(mic.frame.minX - clear.frame.maxX, 7.5, "Clear and voice search need separate targets")
        XCTAssertTrue(create.frame.minX - mic.frame.maxX >= 7.5 || mic.frame.minY - create.frame.maxY >= 7.5,
                      "Create must be separated horizontally or on the compact header's first row")
    }
}
