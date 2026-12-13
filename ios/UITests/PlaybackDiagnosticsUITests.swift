import XCTest
import UIKit

final class PlaybackDiagnosticsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor func testDiagnosticsShareSheetSurvivesPlaybackAndLayoutUpdates() async throws {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_DIAGNOSTIC_STORAGE"] = "memory"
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
        let playingResult = await XCTWaiter.fulfillment(of: [playing], timeout: 20)
        XCTAssertEqual(playingResult, .completed)
        // Real fixture AVPlayer playback keeps the model and footer updating.
        app.buttons["Close audiobook player"].tap()
        app.buttons["Settings"].firstMatch.tap()
        // Full-screen swipes can fling a Form row behind the translucent
        // navigation bar. XCTest may still report that row as hittable. Reveal
        // the complete row in the clear center of the screen before tapping.
        @MainActor func reveal(_ element: XCUIElement) -> Bool {
            for _ in 0..<12 {
                let window = app.frame
                let top = window.minY + window.height * 0.24
                let bottom = window.minY + window.height * 0.72
                let frame = element.exists ? element.frame : .zero
                if !frame.isEmpty, frame.minY >= top, frame.maxY <= bottom,
                   element.isHittable { return true }
                let moveDown = !frame.isEmpty && frame.midY < top
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: moveDown ? 0.38 : 0.58))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: moveDown ? 0.58 : 0.38))
                start.press(forDuration: 0.05, thenDragTo: end,
                            withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            return false
        }
        let diagnostics = app.buttons["Playback diagnostics"].firstMatch
        XCTAssertTrue(reveal(diagnostics)); diagnostics.tap()
        XCTAssertTrue(app.navigationBars["Playback diagnostics"].waitForExistence(timeout: 10))
        let prepare = app.buttons["exportPlaybackDiagnostics"]
        XCTAssertTrue(prepare.waitForExistence(timeout: 10))
        XCTAssertTrue(reveal(prepare)); prepare.tap()
        let share = app.buttons["sharePlaybackDiagnostics"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        XCTAssertTrue(reveal(share)); share.tap()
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
        @MainActor func assertChooserRemainsOpen(for duration: TimeInterval, phase: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(duration))
            var succeeded = false
            defer { attachObservations(phase, failed: !succeeded) }
            // Query outside a timed predicate waiter: its deadline must not discard
            // a missing-action result from an in-flight native accessibility query.
            while clock.now < deadline {
                try Task.checkCancellation()
                let present = chooserActionsExist()
                _ = try XCTUnwrap(present ? true : nil,
                                 "Both native destination actions must remain available while choosing")
                let remaining = clock.now.duration(to: deadline)
                if remaining > .zero {
                    try await Task.sleep(for: min(.milliseconds(100), remaining), clock: clock)
                }
            }
            try Task.checkCancellation()
            let finalPresence = chooserActionsExist()
            _ = try XCTUnwrap(finalPresence ? true : nil,
                             "Both native destination actions must remain available at the end")
            try Task.checkCancellation()
            succeeded = true
        }
        XCTAssertTrue(shareAction("Save to Files").waitForExistence(timeout: 10))
        XCTAssertTrue(shareAction("Copy").exists)
        // Do not select a destination or transmit any report. A spontaneous
        // dismissal during the user's decision interval is the reported defect.
        try await assertChooserRemainsOpen(for: 10, phase: "portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        // Existence alone can succeed on the pre-rotation accessibility snapshot.
        // Start the decision interval only after landscape and native action layout
        // settle, within the same five-second readiness allowance.
        // The iPad popover exposes both actions onscreen. A compact phone sheet
        // may scroll, so its actions need stable geometry, not simultaneous visibility.
        let expectsVisibleActions = UIDevice.current.userInterfaceIdiom == .pad
        var previousFrames: [CGRect] = []
        var unchangedSince = ProcessInfo.processInfo.systemUptime
        // Native accessibility queries are synchronous and can finish after a
        // waiter's deadline. Evaluate every observation we started, just as the
        // persistence checks above do, rather than discard its valid result.
        let readinessClock = ContinuousClock()
        let readinessDeadline = readinessClock.now.advanced(by: .seconds(5))
        var landscapeReady = false
        while readinessClock.now < readinessDeadline {
            try Task.checkCancellation()
            if let frames = chooserFrames(), !frames[0].isEmpty,
               frames[0].width > frames[0].height,
               frames.dropFirst().allSatisfy({ !$0.isEmpty && (!expectsVisibleActions || frames[0].contains($0)) }) {
                if frames == previousFrames {
                    landscapeReady = ProcessInfo.processInfo.systemUptime - unchangedSince >= 1
                } else {
                    previousFrames = frames
                    unchangedSince = ProcessInfo.processInfo.systemUptime
                }
            } else {
                previousFrames = []
            }
            if landscapeReady { break }
            let remaining = readinessClock.now.duration(to: readinessDeadline)
            if remaining > .zero {
                try await Task.sleep(for: min(.milliseconds(100), remaining), clock: readinessClock)
            }
        }
        try Task.checkCancellation()
        attachObservations("landscape readiness", failed: !landscapeReady)
        XCTAssertTrue(landscapeReady,
                      "Landscape layout and both native destination actions must settle")
        try await assertChooserRemainsOpen(for: 5, phase: "landscape")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Diagnostics sharing remains open during playback"; shot.lifetime = .keepAlways; add(shot)
    }
}
