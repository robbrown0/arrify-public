import XCTest

@MainActor final class VoiceSearchUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    private func launch(_ mode: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_VOICE_SEARCH"] = mode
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
    func testSpokenSearchUsesExistingResultsAndPreservesAVisibleSearchField() {
        let app = launch("match")
        app.buttons["voiceSearch"].tap()
        let tablet = app.textFields["tabletSearch"], phone = app.searchFields.firstMatch
        let query = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (tablet.exists && tablet.value as? String == "Just Like a Pill") || (phone.exists && phone.value as? String == "Just Like a Pill")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [query], timeout: 20), .completed)
        XCTAssertTrue((tablet.exists && tablet.isHittable) || (phone.exists && phone.isHittable))
        XCTAssertTrue(app.buttons["songRow-1"].waitForExistence(timeout: 15), "The dictated query must reach the existing catalog results")
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search results"; image.lifetime = .keepAlways; add(image)
    }
    func testPermissionDenialOffersSettingsAndKeepsTypedSearchAvailable() {
        let app = launch("denied")
        app.buttons["voiceSearch"].tap()
        XCTAssertTrue(app.staticTexts["Voice search needs permission"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Open Settings"].firstMatch.exists)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search permission"; image.lifetime = .keepAlways; add(image)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["voiceSearch"].waitForExistence(timeout: 10))
    }
    func testVoiceSearchControlsRemainReachableAtAccessibilityTextSizes() {
        let app = launch("denied", largeText: true)
        app.buttons["voiceSearch"].tap()
        XCTAssertTrue(app.staticTexts["Voice search needs permission"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        let settings = app.descendants(matching: .any)["Open Settings"].firstMatch
        for _ in 0..<5 where !settings.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(settings.isHittable)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Voice search accessibility layout"; image.lifetime = .keepAlways; add(image)
        app.buttons["Cancel"].tap()
    }
}
