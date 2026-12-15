import XCTest

@MainActor final class MusicTransportUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    private func launch() -> XCUIApplication {
        executionTimeAllowance = 600
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_SEARCH_LOCAL_PLAYBACK"] = "1"
        app.launchEnvironment["ARRIFY_UI_SHARING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 15)); app.buttons["Songs"].firstMatch.tap()
        let song = app.buttons["Play Just Like a Pill by P!nk"]
        XCTAssertTrue(song.waitForExistence(timeout: 15)); song.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Now playing"), object: song)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 20), .completed)
        return app
    }
    func testHeldNextInCompactAndExpandedControlsDoesNotSkipOnRelease() {
        let app = launch()
        let next = app.buttons["nextSong"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10)); XCTAssertGreaterThanOrEqual(next.frame.width, 44)
        next.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["expandPlayer"].label.contains("Just Like a Pill"))
        app.buttons["expandPlayer"].tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 10))
        app.buttons["nextSong"].firstMatch.press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["Just Like a Pill"].firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = "Held Next returns to the same song"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.buttons["nextSong"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Try"].firstMatch.waitForExistence(timeout: 20), "A normal tap still advances once")
    }
    func testSongMenuPresentsNativeShareSheetWithSongAndArtist() {
        let app = launch()
        app.buttons["expandPlayer"].tap()
        let player = app.scrollViews["fullScreenPlayer"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 10))
        let more = player.buttons["More options for Just Like a Pill"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10)); more.tap()
        XCTAssertTrue(app.buttons["Share song"].waitForExistence(timeout: 10)); app.buttons["Share song"].tap()
        // The system chooser exposes Copy as a collection cell and its caption
        // as an accessibility container on this runtime, rather than buttons/text.
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Just Like a Pill — P!nk")).firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = "Arrify native song sharing"; screenshot.lifetime = .keepAlways; add(screenshot)
        copy.tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 10))
    }
    func testIncomingSongLinkUsesRecipientAccountForWarmAndSignedOutLaunch() {
        let app = launch()
        let url = URL(string: "arrify://song/\(String(repeating: "a", count: 32))/\(String(repeating: "B", count: 43))")!
        // Opening through the OS preserves the already signed-in app. Calling
        // app.open instead launches a fresh process with a new in-memory store.
        XCUIDevice.shared.system.open(url)
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Try"].firstMatch.waitForExistence(timeout: 20))
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = "Shared song opens in recipient account"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.open(url)
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 20))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Try"].firstMatch.waitForExistence(timeout: 20))
        let afterSignIn = XCTAttachment(screenshot: app.screenshot()); afterSignIn.name = "Shared song waits for recipient sign in"; afterSignIn.lifetime = .keepAlways; add(afterSignIn)
    }
}
