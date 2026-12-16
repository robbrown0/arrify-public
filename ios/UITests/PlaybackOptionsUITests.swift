import XCTest

final class PlaybackOptionsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor private func login(books: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        if books { app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1" }
        else { app.launchEnvironment["ARRIFY_UI_SEARCH_LOCAL_PLAYBACK"] = "1" }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 20))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 20))
        return app
    }
    @MainActor private func select(_ value: String, app: XCUIApplication) {
        let row = app.buttons["playbackOption-\(value)"]
        for _ in 0..<5 {
            if row.exists && row.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
        if value == "360" {
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Music sleep timer with four five and six hour options"; shot.lifetime = .keepAlways; add(shot)
        }
        row.tap()
    }
    @MainActor func testMusicSleepTimerHasPresetsCountdownAndCancellation() {
        let app = login()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 15)); app.buttons["Songs"].firstMatch.tap()
        let current = app.buttons["songRow-1"]
        XCTAssertTrue(current.waitForExistence(timeout: 15)); current.tap()
        expectation(for: NSPredicate(format: "value == %@", "Now playing"), evaluatedWith: current)
        waitForExpectations(timeout: 20)
        XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 15)); app.buttons["expandPlayer"].tap()
        let expanded = app.scrollViews["fullScreenPlayer"].firstMatch
        XCTAssertTrue(expanded.waitForExistence(timeout: 10))
        expanded.buttons["More options for Just Like a Pill"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Sleep timer"].waitForExistence(timeout: 10)); app.buttons["Sleep timer"].tap()
        XCTAssertTrue(app.navigationBars["Sleep timer"].waitForExistence(timeout: 10))
        select("90", app: app)
        XCTAssertTrue(expanded.descendants(matching: .any)["musicSleepTimerStatus"].firstMatch.waitForExistence(timeout: 10))
        expanded.buttons["Close player"].firstMatch.tap()
        XCTAssertTrue(current.waitForExistence(timeout: 15))
        let currentCell = app.collectionViews.cells.containing(.button, identifier: "songRow-1").firstMatch
        let more = currentCell.buttons["More options for Just Like a Pill"].firstMatch
        let timer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sleep timer")).firstMatch
        for minutes in ["240", "300", "360"] {
            XCTAssertTrue(more.waitForExistence(timeout: 10)); more.tap()
            XCTAssertTrue(timer.waitForExistence(timeout: 10)); XCTAssertTrue(timer.isEnabled)
            XCTAssertTrue(timer.label.contains("·"), "The playing row reflects its active timer")
            timer.tap(); select(minutes, app: app)
        }
        more.tap(); XCTAssertTrue(timer.waitForExistence(timeout: 10)); timer.tap()
        select("off", app: app)
        more.tap(); XCTAssertTrue(timer.waitForExistence(timeout: 10)); XCTAssertEqual(timer.label, "Sleep timer")
    }
    @MainActor func testAudiobookPlayerUsesLabeledTimerAndSpeedSheets() {
        let app = login(books: true)
        app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout: 20)); app.buttons["Audiobooks"].firstMatch.tap()
        XCTAssertTrue(app.buttons["audiobook-book-one"].waitForExistence(timeout: 20)); app.buttons["audiobook-book-one"].tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout: 15)); app.buttons["listenAudiobook"].tap()
        let timer = app.buttons["audiobookSleep"]
        XCTAssertTrue(timer.waitForExistence(timeout: 20)); XCTAssertEqual(timer.label, "Sleep timer"); timer.tap()
        XCTAssertTrue(app.navigationBars["Sleep timer"].waitForExistence(timeout: 10))
        let sheet = XCTAttachment(screenshot: app.screenshot()); sheet.name = "Audiobook sleep timer"; sheet.lifetime = .keepAlways; add(sheet)
        select("180", app: app)
        XCTAssertTrue(timer.waitForExistence(timeout: 10)); XCTAssertNotEqual(timer.value as? String, "Off")
        app.buttons["audiobookSpeed"].tap()
        XCTAssertTrue(app.navigationBars["Narration speed"].waitForExistence(timeout: 10))
        select("1.5", app: app)
        XCTAssertEqual(app.buttons["audiobookSpeed"].value as? String, "1.5×")
        let player = XCTAttachment(screenshot: app.screenshot()); player.name = "Audiobook player controls"; player.lifetime = .keepAlways; add(player)
        timer.tap(); select("off", app: app)
        XCTAssertEqual(timer.value as? String, "Off")
    }
}
