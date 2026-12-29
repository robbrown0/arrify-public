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

    @MainActor func testSongsRotationWithSearchKeyboardKeepsNavigationResponsive() {
        exerciseSongsRotation(playing: true, searching: true)
    }

    @MainActor func testPopulatedSongsRotationAfterForegroundReturnKeepsNavigationResponsive() {
        exerciseSongsRotation(playing: true, searching: false, populatedRows: true, foregroundReturn: true)
    }

    @MainActor func testAlbumGridAndDetailControlsSurviveRotationAndBackNavigation() {
        exerciseEntryRotation(section: "Albums", grid: true)
    }

    @MainActor func testAlbumListAndDetailControlsSurviveRotationAndBackNavigation() {
        exerciseEntryRotation(section: "Albums", grid: false)
    }

    @MainActor func testArtistsAlbumsAndAllSongsControlsSurviveRotationAndBackNavigation() {
        exerciseEntryRotation(section: "Artists", grid: true)
    }

    @MainActor private func exerciseEntryRotation(section: String, grid: Bool) {
        executionTimeAllowance = 600
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_CATALOG_PAGING"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROTATION_ROWS"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
        app.launchArguments = ["-albumGrid", grid ? "YES" : "NO",
                               "-librarySort-albums", "title", "-librarySort-artists", "title"]
        app.launch()
        signIn(app)
        let library = app.buttons["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 20)); library.tap()
        let destination = app.buttons[section].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10)); destination.tap()
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10)); retry.tap()
        let first = app.buttons["catalogEntry-\(section.lowercased()):1"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        if section == "Albums" {
            XCTAssertEqual(app.scrollViews["albumGridScroll"].exists, grid)
        }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
            rotate(app, to: orientation, title: section)
            assertLibraryOptionsRespond(app)
        }
        for id in [1, 2] {
            let entry = app.buttons["catalogEntry-\(section.lowercased()):\(id)"]
            reveal(entry, in: app); entry.tap()
            let artistTitle = String(format: "Catalog Artist %03d", id)
            if section == "Artists" {
                rotate(app, to: .landscapeLeft, title: artistTitle)
                assertLibraryOptionsRespond(app)
                rotate(app, to: .portrait, title: artistTitle)
                let album = app.buttons["catalogEntry-albums:\(id)"]
                XCTAssertTrue(album.waitForExistence(timeout: 10)); reveal(album, in: app); album.tap()
            }
            let albumTitle = String(format: "Catalog Album %03d", id)
            exerciseDetailControls(app, id: id, title: albumTitle)
            app.navigationBars[albumTitle].buttons["BackButton"].tap()
            if section == "Artists" {
                XCTAssertTrue(app.navigationBars[artistTitle].waitForExistence(timeout: 10))
                let allSongs = app.buttons["All songs"]
                XCTAssertTrue(allSongs.waitForExistence(timeout: 10)); reveal(allSongs, in: app); allSongs.tap()
                exerciseDetailControls(app, id: id, title: artistTitle)
                app.navigationBars[artistTitle].buttons["BackButton"].tap()
                XCTAssertTrue(app.buttons["catalogEntry-albums:\(id)"].waitForExistence(timeout: 10))
                app.navigationBars[artistTitle].buttons["BackButton"].tap()
            }
            XCTAssertTrue(app.navigationBars[section].waitForExistence(timeout: 10))
            XCTAssertTrue(first.waitForExistence(timeout: 10), "Back must return to the original catalog")
        }
    }

    @MainActor private func exerciseDetailControls(_ app: XCUIApplication, id: Int, title: String) {
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        let songTitle = "Album song \(id) — Long recording title for rotating album and artist details"
        let song = app.buttons["songRow-\(id)"]
        // List mounts cells lazily. With the artwork header and playback footer
        // visible, the first recording can start below the phone's viewport.
        reveal(song, in: app)
        XCTAssertTrue(song.waitForExistence(timeout: 15), "The chosen album/artist must contain its own recording")
        let like = app.buttons["Add to Liked songs: \(songTitle)"]
        let unlike = app.buttons["Remove from Liked songs: \(songTitle)"]
        let more = app.buttons["More options for \(songTitle)"]
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
            rotate(app, to: orientation, title: title)
            reveal(more, in: app)
            XCTAssertGreaterThanOrEqual(more.frame.width, 44)
            XCTAssertGreaterThanOrEqual(more.frame.height, 44)
            more.tap()
            XCTAssertTrue(app.buttons["Share song"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Add to queue"].exists)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
            let action = like.exists ? like : unlike
            reveal(action, in: app)
            let wasLiked = action.label.hasPrefix("Remove")
            action.tap()
            XCTAssertTrue((wasLiked ? like : unlike).waitForExistence(timeout: 10),
                          "The original favorite control must still work after rotation")
        }
        for identifier in ["playCollection", "shuffleCollection"] {
            let control = app.buttons[identifier]
            reveal(control, in: app, missingAbove: true)
            XCTAssertTrue(control.isEnabled && control.isHittable)
        }
        let download = app.buttons["downloadMusicCollection"]
        if title.hasPrefix("Catalog Album") {
            XCTAssertTrue(download.exists && download.isHittable)
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Rotated \(title) retains song controls and collection actions"
        shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor private func rotate(_ app: XCUIApplication, to orientation: UIDeviceOrientation, title: String) {
        XCUIDevice.shared.orientation = orientation
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = app.frame
            let rotated = orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
            return app.state == .runningForeground && rotated && app.navigationBars[title].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed,
                       "\(title) must survive orientation \(orientation.rawValue)")
    }

    @MainActor private func assertLibraryOptionsRespond(_ app: XCUIApplication) {
        let options = app.buttons["Library options"]
        XCTAssertTrue(options.isHittable); options.tap()
        XCTAssertTrue(app.buttons["Jump to letter"].waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
    }

    @MainActor private func signIn(_ app: XCUIApplication) {
        let username = app.textFields["username"]
        XCTAssertTrue(username.waitForExistence(timeout: 20)); reveal(username, in: app)
        username.tap(); username.typeText("listener")
        let password = app.secureTextFields["password"]
        reveal(password, in: app); password.tap(); password.typeText("fixture")
        let submit = app.buttons["signIn"]
        reveal(submit, in: app); submit.tap()
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication, missingAbove: Bool = false) {
        for _ in 0..<10 {
            let frame = element.exists ? element.frame : .zero
            let window = app.frame
            let keyboard = app.keyboards.firstMatch
            let footer = app.descendants(matching: .any)["phonePlaybackFooter"].firstMatch
            let top = max(window.minY + 12, app.navigationBars.firstMatch.frame.maxY + 8)
            let bottom = min(window.maxY - 70, keyboard.exists ? keyboard.frame.minY - 8 : window.maxY,
                             footer.exists ? footer.frame.minY - 8 : window.maxY)
            if !frame.isEmpty, frame.minY >= top, frame.maxY <= bottom, element.isHittable { return }
            // A recycled header has no frame; its known position is above the
            // recording controls, whereas an unmounted song starts below it.
            let down = frame.isEmpty ? missingAbove : frame.midY < top
            let x = window.minX + window.width * (UIDevice.current.userInterfaceIdiom == .pad ? 0.7 : 0.5)
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: top + (bottom-top) * (down ? 0.3 : 0.75)))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: top + (bottom-top) * (down ? 0.75 : 0.3)))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(element.isHittable, "The original control must remain reachable")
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
        signIn(app)
        let library = app.buttons["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 20)); library.tap()
        let songs = app.buttons["Songs"].firstMatch
        XCTAssertTrue(songs.waitForExistence(timeout: 10)); songs.tap()
        let initial = app.buttons[playing ? "songRow-75" : "songRow-1"]
        XCTAssertTrue(initial.waitForExistence(timeout: 15))
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        let search = tablet ? app.textFields["tabletSearch"] : app.searchFields.firstMatch
        if searching {
            XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("Song")
            if tablet {
                // The persistent header moves to global Search. Select Songs
                // there instead of testing the phone-only drawer on an iPad.
                let scope = app.segmentedControls.buttons["Songs"]
                XCTAssertTrue(scope.waitForExistence(timeout: 10)); scope.tap()
                search.tap()
            }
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
                    XCTAssertTrue(search.isHittable)
                    search.tap()
                    search.typeText(" ")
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
        if searching { search.typeText("\n") }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Songs after twelve rotations; playing=\(playing), searching=\(searching)"
        shot.lifetime = .keepAlways; add(shot)
        if searching && !tablet {
            // Submitting a native search dismisses the keyboard but keeps its
            // Close control in place of Back until search itself is closed.
            let closeSearch = app.navigationBars["Songs"].buttons["Close"]
            XCTAssertTrue(closeSearch.waitForExistence(timeout: 10)); closeSearch.tap()
        }
        // Songs is a sidebar destination on iPad, including when entered
        // through Library. Its root does not expose the phone's Back button.
        if tablet { app.buttons["Library"].firstMatch.tap() }
        else {
            let back = app.navigationBars["Songs"].buttons["BackButton"]
            XCTAssertTrue(back.waitForExistence(timeout: 10)); back.tap()
        }
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10),
                      "The original catalog must still support returning to Library")
    }
}
