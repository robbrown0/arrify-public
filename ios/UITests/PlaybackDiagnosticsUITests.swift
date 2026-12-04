import XCTest
import UIKit

final class PlaybackDiagnosticsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor func testDiagnosticsShareSheetSurvivesPlaybackAndLayoutUpdates() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["Audiobooks"].firstMatch.tap()
        XCTAssertTrue(app.buttons["audiobook-book-one"].waitForExistence(timeout: 20))
        app.buttons["audiobook-book-one"].tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout: 10))
        app.buttons["listenAudiobook"].tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pause audiobook"), object: app.buttons["audiobookPlayPause"])
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 20), .completed)
        // Real fixture AVPlayer playback keeps the model and footer updating.
        app.buttons["Close audiobook player"].tap()
        app.buttons["Settings"].firstMatch.tap()
        let diagnostics = app.buttons["Playback diagnostics"].firstMatch
        for _ in 0..<5 {
            if diagnostics.exists && diagnostics.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(diagnostics.isHittable); diagnostics.tap()
        let prepare = app.buttons["exportPlaybackDiagnostics"]
        for _ in 0..<5 {
            if prepare.exists && prepare.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(prepare.isHittable); prepare.tap()
        let share = app.buttons["sharePlaybackDiagnostics"]
        XCTAssertTrue(share.waitForExistence(timeout: 10)); share.tap()
        let sheet = app.descendants(matching: .any)["diagnosticShareSheet"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        // Do not select a destination or transmit any report. A spontaneous
        // dismissal during the user's decision interval is the reported defect.
        XCTAssertFalse(sheet.waitForNonExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertFalse(sheet.waitForNonExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Diagnostics sharing remains open during playback"; shot.lifetime = .keepAlways; add(shot)
    }
}
