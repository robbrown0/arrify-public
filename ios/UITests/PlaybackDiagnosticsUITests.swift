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
        // This runtime exposes the chooser's contents from a system process,
        // without the identifier assigned to the activity controller's root view.
        // Observe real destination actions, not an app-owned presentation shell.
        @MainActor func shareAction(_ label: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        @MainActor func assertChooserRemainsOpen(for duration: TimeInterval) {
            // Re-query the native actions on each observation: rotation can rebuild
            // the system process's accessibility subtree independently of the app.
            let disappeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !shareAction("Save to Files").exists || !shareAction("Copy").exists
            }, object: nil)
            disappeared.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [disappeared], timeout: duration), .completed,
                           "Both native destination actions must remain available while choosing")
            XCTAssertTrue(shareAction("Save to Files").exists)
            XCTAssertTrue(shareAction("Copy").exists)
        }
        XCTAssertTrue(shareAction("Save to Files").waitForExistence(timeout: 10))
        XCTAssertTrue(shareAction("Copy").exists)
        // Do not select a destination or transmit any report. A spontaneous
        // dismissal during the user's decision interval is the reported defect.
        assertChooserRemainsOpen(for: 10)
        XCUIDevice.shared.orientation = .landscapeLeft
        // Existence alone can succeed on the pre-rotation accessibility snapshot.
        // Start the decision interval only after landscape and native action layout
        // settle, within the same five-second readiness allowance.
        // The iPad popover exposes both actions onscreen. A compact phone sheet
        // may scroll, so its actions need stable geometry, not simultaneous visibility.
        let expectsVisibleActions = UIDevice.current.userInterfaceIdiom == .pad
        var previousFrames: [CGRect] = []
        var unchangedSince = ProcessInfo.processInfo.systemUptime
        let landscapeReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let appFrame = app.frame
            let save = shareAction("Save to Files")
            let copy = shareAction("Copy")
            guard appFrame.width > appFrame.height,
                  save.exists, copy.exists else {
                previousFrames = []
                return false
            }
            let frames = [appFrame, save.frame, copy.frame]
            guard frames.dropFirst().allSatisfy({ !$0.isEmpty && (!expectsVisibleActions || appFrame.contains($0)) }) else {
                previousFrames = []
                return false
            }
            guard frames == previousFrames else {
                previousFrames = frames
                unchangedSince = ProcessInfo.processInfo.systemUptime
                return false
            }
            return ProcessInfo.processInfo.systemUptime - unchangedSince >= 1 &&
                (!expectsVisibleActions || (save.isHittable && copy.isHittable))
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscapeReady], timeout: 5), .completed,
                       "Landscape layout and both native destination actions must settle")
        assertChooserRemainsOpen(for: 5)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Diagnostics sharing remains open during playback"; shot.lifetime = .keepAlways; add(shot)
    }
}
