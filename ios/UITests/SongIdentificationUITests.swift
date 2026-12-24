import XCTest

final class SongIdentificationUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor private func launch(_ mode: String, largeText: Bool = false, taggedLayout: Bool = false, playing: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_IDENTIFICATION"] = mode
        if taggedLayout { app.launchEnvironment["ARRIFY_UI_TAGGED_LAYOUT"] = "1" }
        if playing { app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1" }
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", largeText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Arrify"].waitForExistence(timeout: 30))
        let address = app.textFields["serverAddress"]
        for _ in 0..<6 where !address.exists || !address.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        for _ in 0..<6 where !app.textFields["username"].isHittable { app.swipeUp(velocity: .slow) }
        app.textFields["username"].tap(); app.textFields["username"].typeText("tag" + UUID().uuidString.prefix(8))
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        for _ in 0..<5 where !app.buttons["signIn"].isHittable { app.swipeUp(velocity: .slow) }
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["identifySong"].waitForExistence(timeout: 30))
        return app
    }
    @MainActor private func capture(_ title: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = title; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor private func scrollOneStep(_ list: XCUIElement, down: Bool = false) {
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.55 : 0.75))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.75 : 0.55))
        // End with a held touch so inertia cannot carry a lazy card past us.
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    @MainActor private func fullyVisible(_ element: XCUIElement, in list: XCUIElement, app: XCUIApplication) -> Bool {
        guard element.exists, element.isHittable else { return false }
        let viewport = list.frame.intersection(app.windows.firstMatch.frame)
        let top = max(viewport.minY, app.navigationBars.firstMatch.frame.maxY)
        return element.frame.minY >= top && element.frame.maxY <= viewport.maxY
    }
    @MainActor private func openTags(_ app: XCUIApplication) {
        let sidebar = app.buttons["Tagged songs"].firstMatch
        if sidebar.exists, sidebar.isHittable { sidebar.tap(); return }
        let navigation = app.buttons["tabletNavigationMenu"]
        if navigation.exists, navigation.isHittable {
            navigation.tap()
            let list = app.descendants(matching: .any)["tabletNavigationList"].firstMatch
            if list.waitForExistence(timeout: 5) {
                let tagged = list.buttons["Tagged songs"].firstMatch
                for _ in 0..<20 where !tagged.exists || !tagged.isHittable { scrollOneStep(list) }
                XCTAssertTrue(tagged.isHittable)
                capture("Tablet navigation with accessibility text", app)
                tagged.tap()
            } else {
                app.buttons["Tagged songs"].firstMatch.tap()
            }
            return
        }
        app.buttons["Library"].firstMatch.tap()
        let library = app.descendants(matching: .any)["libraryHome"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        let link = app.buttons["taggedSongsLibraryLink"]
        for _ in 0..<20 where !link.isHittable { scrollOneStep(library) }
        XCTAssertTrue(link.isHittable); link.tap()
    }
    @MainActor private func assertMusicBadgeStaysBesideContent(_ app: XCUIApplication) {
        let badge = app.descendants(matching: .any)["tagAppleMusicLink-12345"].firstMatch
        let date = app.staticTexts["taggedSongDate-12345"]
        XCTAssertTrue(badge.exists); XCTAssertTrue(date.exists)
        XCTAssertGreaterThanOrEqual(badge.frame.width, 44)
        XCTAssertGreaterThanOrEqual(badge.frame.height, 44)
        XCTAssertLessThanOrEqual(badge.frame.midY, date.frame.maxY, "The badge belongs beside the card content, not in an extra row below its text")
    }
    @MainActor func testHomeIdentifyStartsImmediatelyAndCancelStopsTheAttempt() {
        let app = launch("listening")
        capture("Identify song on Home", app)
        app.buttons["identifySong"].tap()
        XCTAssertTrue(app.staticTexts["songIdentificationListening"].waitForExistence(timeout: 10))
        capture("Listening with explicit Cancel", app)
        app.buttons["closeSongIdentification"].tap()
        XCTAssertTrue(app.buttons["identifySong"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["songIdentificationListening"].exists)
    }
    @MainActor func testMatchIsAutomaticallySavedWithOptionalShazamAndLibraryActions() {
        let app = launch("match", taggedLayout: true, playing: true)
        app.buttons["identifySong"].tap()
        XCTAssertTrue(app.staticTexts["identifiedSongTitle"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["identifiedSongTitle"].label, "Just Like a Pill")
        XCTAssertEqual(app.descendants(matching: .any)["identifiedSongSaveStatus"].firstMatch.label, "Saved to Tagged songs")
        XCTAssertTrue(app.descendants(matching: .any)["tagAppleMusicLink"].firstMatch.exists)
        let librarySong = app.buttons["songRow-1"]
        for _ in 0..<5 where !librarySong.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(librarySong.waitForExistence(timeout: 10))
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Now playing"), object: librarySong)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 10), .completed)
        let card = app.descendants(matching: .any)["identifiedLibrarySong-1"].firstMatch
        XCTAssertTrue(card.exists)
        let more = card.buttons["More options for Just Like a Pill"]
        XCTAssertTrue(more.isHittable)
        XCTAssertGreaterThanOrEqual(librarySong.frame.width, 196, "The song keeps room for artwork and readable metadata")
        XCTAssertGreaterThanOrEqual(more.frame.minX - librarySong.frame.maxX, 7.5)
        XCTAssertFalse(card.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "tagAppleMusicLink")).firstMatch.exists)
        XCTAssertFalse(card.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Popularity:")).firstMatch.exists)
        more.tap()
        for action in ["Add to Liked songs", "Share song", "Add to playlist", "Add to queue"] {
            XCTAssertTrue(app.buttons[action].firstMatch.waitForExistence(timeout: 5), "The recognized library song uses Arrify's standard action menu")
        }
        XCTAssertTrue(app.buttons["Download"].firstMatch.exists || app.buttons["Remove Download"].firstMatch.exists)
        app.buttons["Add to Liked songs"].firstMatch.tap()
        let liked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Liked"), object: librarySong)
        XCTAssertEqual(XCTWaiter.wait(for: [liked], timeout: 10), .completed)
        more.tap()
        XCTAssertTrue(app.buttons["Remove from Liked songs"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Remove from Liked songs"].firstMatch.tap()
        capture("Song recognized and automatically saved", app)
        let shazam = app.buttons["addTagToShazamLibrary"]
        for _ in 0..<5 where !shazam.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(shazam.exists)
        XCTAssertFalse(app.staticTexts["Added to Shazam library"].exists, "Shazam/iCloud saving must be opt-in")
        shazam.tap()
        XCTAssertTrue(app.staticTexts["Added to Shazam library"].waitForExistence(timeout: 10))
        app.buttons["closeSongIdentification"].tap()
        openTags(app)
        XCTAssertTrue(app.buttons["taggedSong-12345"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["taggedSongsCount"].label, "6 songs")
        XCTAssertTrue(app.buttons["taggedSong-90001"].exists, "Long titles need representative card coverage")
        let identify = app.buttons["identifySong"].firstMatch
        let sort = app.buttons["sortTaggedSongs"]
        XCTAssertTrue(identify.isHittable); XCTAssertTrue(sort.isHittable)
        XCTAssertGreaterThanOrEqual(identify.frame.width, 44); XCTAssertGreaterThanOrEqual(sort.frame.width, 44)
        XCTAssertGreaterThanOrEqual(sort.frame.minY - identify.frame.maxY, 7.5, "Identify belongs above the separate sort target")
        let originalOrder = sort.value as? String
        XCTAssertTrue(originalOrder == "Newest first" || originalOrder == "Oldest first")
        capture("Paired sort arrows: \(originalOrder ?? "Unknown")", app)
        sort.tap()
        XCTAssertEqual(sort.value as? String, originalOrder == "Newest first" ? "Oldest first" : "Newest first")
        XCTAssertFalse(app.buttons["Newest first"].exists); XCTAssertFalse(app.buttons["Oldest first"].exists)
        capture("Paired sort arrows after changing direction", app)
        sort.tap(); XCTAssertEqual(sort.value as? String, originalOrder)
        assertMusicBadgeStaysBesideContent(app)
        capture("Tagged songs library", app)
        app.buttons["taggedSong-12345"].tap()
        XCTAssertTrue(app.staticTexts["identifiedSongTitle"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["identifiedSongTitle"].label, "Just Like a Pill")
        capture("Saved tag reopened from history", app)
    }
    @MainActor func testOfflineCaptureShowsSavedPendingTagWithoutClaimingRecognition() {
        let app = launch("pending")
        app.buttons["identifySong"].tap()
        XCTAssertTrue(app.staticTexts["songIdentificationPending"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["identifiedSongTitle"].exists)
        capture("Song signature saved for later retry", app)
        app.buttons["closeSongIdentification"].tap(); openTags(app)
        XCTAssertTrue(app.staticTexts["Saved tag"].waitForExistence(timeout: 10))
        capture("Pending tag retained in library", app)
    }
    @MainActor func testMicrophoneDenialOffersSettingsWithoutAnEmptySavedTag() {
        let app = launch("denied")
        app.buttons["identifySong"].tap()
        XCTAssertTrue(app.staticTexts["Microphone access needed"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Open Settings"].firstMatch.exists)
        XCTAssertTrue(app.buttons["retrySongIdentification"].exists)
        XCTAssertFalse(app.staticTexts["identifiedSongSaveStatus"].exists)
        capture("Contextual microphone access guidance", app)
    }
    @MainActor func testIdentificationKeepsControlsReachableWithLargeText() {
        let app = launch("match", largeText: true, taggedLayout: true, playing: true)
        app.buttons["identifySong"].tap()
        XCTAssertTrue(app.staticTexts["identifiedSongTitle"].waitForExistence(timeout: 10))
        capture("Identified song with accessibility text", app)
        let song = app.buttons["songRow-1"]
        let more = app.buttons["More options for Just Like a Pill"]
        for _ in 0..<12 where !song.isHittable || !more.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(song.isHittable); XCTAssertTrue(more.isHittable)
        XCTAssertGreaterThanOrEqual(song.frame.width, 120); XCTAssertGreaterThanOrEqual(more.frame.width, 44)
        XCTAssertTrue(more.frame.minX - song.frame.maxX >= 7.5 || song.frame.minY - more.frame.maxY >= 7.5,
                      "Large-text metadata and menu must keep separate targets")
        capture("Song actions with accessibility text", app)
        let shazam = app.buttons["addTagToShazamLibrary"]
        for _ in 0..<12 where !shazam.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(shazam.isHittable)
        capture("Recognition actions with accessibility text", app)
        XCTAssertTrue(app.buttons["closeSongIdentification"].isHittable)
        app.buttons["closeSongIdentification"].tap()
        let navigation = app.buttons["tabletNavigationMenu"]
        if navigation.exists {
            XCTAssertTrue(navigation.isHittable); navigation.tap()
            let list = app.descendants(matching: .any)["tabletNavigationList"].firstMatch
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            let tagged = list.buttons["Tagged songs"].firstMatch
            // At accessibility sizes, a clipped row can be hittable while its
            // center lies outside the list. Reveal the complete target first.
            let targetVisible = {
                tagged.exists && tagged.isHittable && list.frame.insetBy(dx: 0, dy: 4).contains(tagged.frame)
            }
            for _ in 0..<20 {
                if targetVisible() { break }
                scrollOneStep(list)
            }
            XCTAssertTrue(targetVisible(), "Reveal the complete navigation row before tapping")
            capture("Tablet navigation with accessibility text", app)
            tagged.tap()
        } else {
            openTags(app)
        }
        let tag = app.buttons["taggedSong-12345"]
        let library = app.descendants(matching: .any)["taggedSongsLibrary"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        // A large header can leave the first lazy card below the viewport.
        // Reveal it in the list before requiring its accessibility element.
        for _ in 0..<20 where !tag.exists || !tag.isHittable { scrollOneStep(library) }
        XCTAssertTrue(tag.waitForExistence(timeout: 10))
        XCTAssertTrue(tag.isHittable)
        assertMusicBadgeStaysBesideContent(app)
        capture("Tagged songs library accessibility", app)
        let date = app.staticTexts["taggedSongDate-12345"]
        for _ in 0..<20 where !fullyVisible(date, in: library, app: app) {
            let above = date.exists && date.frame.minY < app.navigationBars.firstMatch.frame.maxY
            scrollOneStep(library, down: above)
        }
        XCTAssertTrue(fullyVisible(date, in: library, app: app), "A long card's complete date remains visible within its list")
        capture("Tagged songs card metadata accessibility", app)
    }
}
