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
        var observationCount = 0
        var observationNotes: [String] = []
        let observationsStarted = ProcessInfo.processInfo.systemUptime
        @MainActor func recordObservation(started: TimeInterval, outcome: String) {
            observationCount += 1
            if observationNotes.count < 40 {
                observationNotes.append(String(format: "sample=%d t=%.3fs duration=%.3fs %@", observationCount,
                                               started - observationsStarted,
                                               ProcessInfo.processInfo.systemUptime - started, outcome))
            }
        }
        @MainActor func chooserActionsExist() -> Bool {
            let started = ProcessInfo.processInfo.systemUptime
            let saveExists = shareAction("Save to Files").exists
            let copyExists = shareAction("Copy").exists
            recordObservation(started: started, outcome: "presence save=\(saveExists) copy=\(copyExists)")
            return saveExists && copyExists
        }
        @MainActor func chooserFrames() -> [CGRect]? {
            let started = ProcessInfo.processInfo.systemUptime
            var outcome = "app-snapshot-error"
            defer { recordObservation(started: started, outcome: outcome) }
            // The native actions can resolve through a system process even when
            // they are absent from app.snapshot().children. Snapshot each queried
            // action directly; do not infer dismissal from the app's descendant list.
            guard let appSnapshot = try? app.snapshot() else { return nil }
            let appCaptured = ProcessInfo.processInfo.systemUptime
            outcome = "save-snapshot-error"
            guard let save = try? shareAction("Save to Files").snapshot() else { return nil }
            let saveCaptured = ProcessInfo.processInfo.systemUptime
            outcome = "copy-snapshot-error"
            guard let copy = try? shareAction("Copy").snapshot() else { return nil }
            let copyCaptured = ProcessInfo.processInfo.systemUptime
            guard save.label == "Save to Files", copy.label == "Copy" else {
                outcome = "native-action-label-mismatch"
                return nil
            }
            let frames = [appSnapshot.frame, save.frame, copy.frame]
            outcome = String(format: "captures app=%.3fs save=%.3fs copy=%.3fs ",
                             appCaptured - started, saveCaptured - appCaptured, copyCaptured - saveCaptured) +
                "app=\(frames[0]) save=\(frames[1]) copy=\(frames[2])"
            return frames
        }
        @MainActor func attachObservations(_ phase: String, failed: Bool) {
            let attachment = XCTAttachment(string: "observations=\(observationCount)\n" + observationNotes.joined(separator: "\n"))
            attachment.name = "Diagnostic chooser \(phase) observations"
            attachment.lifetime = .keepAlways
            add(attachment)
            if failed {
                let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                screenshot.name = "Diagnostic chooser \(phase) failure"
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }
        }
        @MainActor func assertChooserRemainsOpen(for duration: TimeInterval, phase: String) {
            // Keep the original live native-action membership checks for the
            // entire decision interval, including actions hosted by another process.
            let disappeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !chooserActionsExist()
            }, object: nil)
            disappeared.isInverted = true
            let result = XCTWaiter.wait(for: [disappeared], timeout: duration)
            let finalPresence = chooserActionsExist()
            attachObservations(phase, failed: result != .completed || !finalPresence)
            XCTAssertEqual(result, .completed,
                           "Both native destination actions must remain available while choosing")
            XCTAssertTrue(finalPresence, "Both native destination actions must remain available at the end")
        }
        XCTAssertTrue(shareAction("Save to Files").waitForExistence(timeout: 10))
        XCTAssertTrue(shareAction("Copy").exists)
        // Do not select a destination or transmit any report. A spontaneous
        // dismissal during the user's decision interval is the reported defect.
        assertChooserRemainsOpen(for: 10, phase: "portrait")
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
            guard let frames = chooserFrames(), !frames[0].isEmpty, frames[0].width > frames[0].height else {
                previousFrames = []
                return false
            }
            guard frames.dropFirst().allSatisfy({ !$0.isEmpty && (!expectsVisibleActions || frames[0].contains($0)) }) else {
                previousFrames = []
                return false
            }
            guard frames == previousFrames else {
                previousFrames = frames
                unchangedSince = ProcessInfo.processInfo.systemUptime
                return false
            }
            return ProcessInfo.processInfo.systemUptime - unchangedSince >= 1
        }, object: nil)
        let readiness = XCTWaiter.wait(for: [landscapeReady], timeout: 5)
        attachObservations("landscape readiness", failed: readiness != .completed)
        XCTAssertEqual(readiness, .completed,
                       "Landscape layout and both native destination actions must settle")
        assertChooserRemainsOpen(for: 5, phase: "landscape")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Diagnostics sharing remains open during playback"; shot.lifetime = .keepAlways; add(shot)
    }
}
