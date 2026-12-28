import XCTest
import UIKit

/// Exercise rotation while the catalog navigation is mounted, rather than only
/// rotating the expanded player. Fixtures do not contact a user's server.
final class CatalogRotationTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor func testSongsRotationWithoutPlaybackKeepsNavigationResponsive() {
        exerciseSongsRotation(playing: false, searching: false)
    }

    @MainActor func testSongsRotationWithPlaybackAndManualScrollingKeepsNavigationResponsive() {
        exerciseSongsRotation(playing: true, searching: false)
    }

    @MainActor func testSongsRotationWithSearchKeyboardKeepsNavigationResponsive() throws {
        guard UIDevice.current.userInterfaceIdiom != .pad else {
            throw XCTSkip("The iPhone Songs drawer owns this keyboard; iPad has a separate persistent search header.")
        }
        exerciseSongsRotation(playing: true, searching: true)
    }

    @MainActor func testPopulatedSongsRotationAfterForegroundReturnKeepsNavigationResponsive() {
        exerciseSongsRotation(playing: true, searching: false, populatedRows: true, foregroundReturn: true)
    }

    @MainActor private func exerciseSongsRotation(playing: Bool, searching: Bool,
                                                  populatedRows: Bool = false, foregroundReturn: Bool = false) {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_LONG_LIST"] = "1"
        if playing { app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1" }
        if populatedRows {
            app.launchEnvironment["ARRIFY_UI_ROTATION_ROWS"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 20))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let library = app.buttons["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 20)); library.tap()
        let songs = app.buttons["Songs"].firstMatch
        XCTAssertTrue(songs.waitForExistence(timeout: 10)); songs.tap()
        let initial = app.buttons[playing ? "songRow-75" : "songRow-1"]
        XCTAssertTrue(initial.waitForExistence(timeout: 15))
        if searching {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("Song")
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        } else {
            // A real drag suspends automatic following and also exercises the
            // list's native scroll observer before its viewport changes size.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: initial.frame.midX / app.frame.width, dy: 0.55))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: initial.frame.midX / app.frame.width, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        let sequence: [UIDeviceOrientation] = [.landscapeLeft, .portrait, .landscapeRight, .portrait]
        for cycle in 0..<3 {
            if foregroundReturn {
                XCUIDevice.shared.press(.home)
                app.activate()
            }
            for orientation in sequence {
                XCUIDevice.shared.orientation = orientation
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    let frame = app.frame
                    let rotated = orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
                    return app.state == .runningForeground && rotated && app.navigationBars["Songs"].exists
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed,
                               "Songs must survive rotation cycle \(cycle), orientation \(orientation.rawValue)")
                if searching {
                    XCTAssertTrue(app.searchFields.firstMatch.isHittable)
                    app.searchFields.firstMatch.tap()
                    app.searchFields.firstMatch.typeText(" ")
                } else {
                    let options = app.buttons["Library options"]
                    XCTAssertTrue(options.isHittable); options.tap()
                    XCTAssertTrue(app.buttons["Jump to letter"].waitForExistence(timeout: 5),
                                  "Opening a native menu proves the list remains responsive")
                    // Dismiss the menu without changing catalog selection.
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
                }
            }
        }
        if searching { app.searchFields.firstMatch.typeText("\n") }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Songs after twelve rotations; playing=\(playing), searching=\(searching)"
        shot.lifetime = .keepAlways; add(shot)
        app.navigationBars["Songs"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10),
                      "The original navigation stack must still support Back")
    }
}
