import XCTest

final class MusicDownloadUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor private func openAlbum(mode: String, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_MUSIC_DOWNLOADS"] = mode
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", largeText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"]
        app.launch()
        _ = app.textFields["serverAddress"].waitForExistence(timeout: 30)
        for _ in 0..<6 where !app.textFields["username"].exists || !app.textFields["username"].isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(app.textFields["username"].exists)
        app.textFields["username"].tap(); app.textFields["username"].typeText("dl" + UUID().uuidString.prefix(8))
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        let signIn = app.buttons["signIn"]
        for _ in 0..<5 where !signIn.exists || !signIn.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(signIn.isEnabled); signIn.tap()
        // Finish the initial Home refresh before opening its native menu.
        let home = app.scrollViews["homeContent"]
        XCTAssertTrue(home.waitForExistence(timeout: 30))
        // Home's quick actions and larger text can put this rail below the fold.
        for _ in 0..<6 where !app.buttons["recentlyPlayedAll"].exists { home.swipeUp(velocity: .slow) }
        XCTAssertTrue(app.buttons["recentlyPlayedAll"].waitForExistence(timeout: 30))
        // Large accessibility text collapses the iPad sidebar into Navigation.
        let navigation = app.buttons["tabletNavigationMenu"]
        if navigation.waitForExistence(timeout: largeText ? 20 : 2), navigation.isHittable { navigation.tap() }
        let albums = app.buttons["Albums"].firstMatch
        if !albums.waitForExistence(timeout: 45) {
            let library = app.buttons["Library"].firstMatch
            XCTAssertTrue(library.waitForExistence(timeout: 30)); library.tap()
        }
        XCTAssertTrue(albums.waitForExistence(timeout: 20)); albums.tap()
        let album = app.staticTexts["M!ssundaztood"].firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 20)); album.tap()
        XCTAssertTrue(app.buttons["downloadMusicCollection"].waitForExistence(timeout: 20))
        return app
    }
    @MainActor private func capture(_ name: String, app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor func testDownloadStartsInlineAndPauseResumeKeepsProgressVisible() {
        let app = openAlbum(mode: "progress")
        let download = app.buttons["downloadMusicCollection"]
        download.tap()
        let status = app.descendants(matching: .any)["collectionDownloadStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["closeMusicDownloads"].exists, "Starting a download keeps the album visible")
        capture("Album downloads inline", app: app)
        download.tap()
        let control = app.buttons["pauseResumeMusicDownload"]
        XCTAssertTrue(control.waitForExistence(timeout: 20))
        XCTAssertEqual(control.label, "Pause download")
        XCTAssertFalse(app.buttons["playDownloadedMusic"].exists, "Do not show a disabled Play action before files are ready")
        XCTAssertTrue(app.descendants(matching: .any)["musicDownloadStatus"].firstMatch.exists)
        control.tap()
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Resume download"), object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 10), .completed)
        capture("Download paused", app: app)
        control.tap()
        let resumed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pause download"), object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [resumed], timeout: 10), .completed)
        capture("Download progress", app: app)
        app.buttons["closeMusicDownloads"].tap()
        XCTAssertTrue(download.waitForExistence(timeout: 10))
    }
    @MainActor func testCompletedDownloadShowsOfflinePlayAndConfirmedRemoval() {
        let app = openAlbum(mode: "complete")
        app.buttons["downloadMusicCollection"].tap()
        let status = app.descendants(matching: .any)["collectionDownloadStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Downloaded"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 20), .completed)
        app.buttons["downloadMusicCollection"].tap()
        XCTAssertTrue(app.buttons["playDownloadedMusic"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["playDownloadedMusic"].isEnabled)
        XCTAssertFalse(app.buttons["pauseResumeMusicDownload"].exists)
        capture("Downloaded music available offline", app: app)
        app.buttons["More download options"].tap()
        XCTAssertTrue(app.buttons["removeMusicDownload"].waitForExistence(timeout: 5))
        app.buttons["removeMusicDownload"].tap()
        let confirmation = app.staticTexts["Remove this download?"].firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        capture("Confirm removal of downloaded music", app: app)
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap() }
        else {
            // Native popover confirmations dismiss outside their bounds.
            // The captured dialog is centered; keep this tap inside the page.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8)).tap()
        }
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: confirmation)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["playDownloadedMusic"].exists)
        XCTAssertTrue(app.buttons["playDownloadedMusic"].isEnabled)
        let downloadRow = app.descendants(matching: .any)["musicDownloadSong-1"].firstMatch
        let like = downloadRow.buttons["Add to Liked songs: Just Like a Pill"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 10)); like.tap()
        XCTAssertTrue(downloadRow.buttons["Remove from Liked songs: Just Like a Pill"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["playDownloadedMusic"].label, "Play", "Liking a download must not also play the row")
        capture("Downloaded songs with matching saved and liked icons", app: app)
        app.buttons["playDownloadedMusic"].tap()
        app.buttons["closeMusicDownloads"].tap()
        let expand = app.buttons["expandPlayer"]
        XCTAssertTrue(expand.waitForExistence(timeout: 20)); expand.tap()
        let player = app.scrollViews["fullScreenPlayer"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 20))
        let badge = player.descendants(matching: .any)["nowPlayingDownloadedBadge"].firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        let liked = player.buttons["Remove from Liked songs: Just Like a Pill"].firstMatch
        XCTAssertTrue(liked.waitForExistence(timeout: 10))
        let badgeX = badge.frame.midX, likeX = liked.frame.midX
        capture("Now Playing saved song and liked icon", app: app)
        liked.tap()
        let unliked = player.buttons["Add to Liked songs: Just Like a Pill"].firstMatch
        XCTAssertTrue(unliked.waitForExistence(timeout: 10))
        XCTAssertEqual(badge.frame.midX, badgeX, accuracy: 0.5)
        XCTAssertEqual(unliked.frame.midX, likeX, accuracy: 0.5)
        capture("Now Playing saved song and unliked icon in the same position", app: app)
    }
    @MainActor func testSingleSongDownloadSupportsLongTitleAndLargeText() {
        let app = openAlbum(mode: "one-song", largeText: true)
        app.buttons["downloadMusicCollection"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["collectionDownloadStatus"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["downloadMusicCollection"].tap()
        XCTAssertTrue(app.buttons["closeMusicDownloads"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Rain — Quiet Evenings and Peaceful Nights"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["playDownloadedMusic"].exists)
        capture("Single song download with accessibility text", app: app)
        app.swipeUp(velocity: .slow)
        let song = app.descendants(matching: .any)["musicDownloadSong-1"].firstMatch
        for _ in 0..<4 where !song.exists || !song.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(song.exists)
        capture("Single song download rows with accessibility text", app: app)
    }
    @MainActor func testIndividualSongDownloadsWithoutDownloadingTheAlbum() throws {
        let app = openAlbum(mode: "complete")
        let options = app.buttons["More options for Just Like a Pill"].firstMatch
        for _ in 0..<5 {
            if options.exists, options.isHittable, options.frame.maxY < app.frame.height * 0.8 { break }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(options.isHittable); options.tap()
        let actions = app.buttons.matching(NSPredicate(format: "label == %@", "Download"))
        let download = try XCTUnwrap(actions.allElementsBoundByIndex.first { $0.isHittable })
        download.tap()
        let song = app.buttons["songRow-1"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Downloaded"), object: song)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        XCTAssertFalse((app.buttons["songRow-2"].value as? String ?? "").contains("Downloaded"))
        XCTAssertFalse(app.descendants(matching: .any)["collectionDownloadStatus"].firstMatch.exists,
                       "Saving one song must not mark the whole album downloaded")
        capture("Individual song downloaded from its menu", app: app)
        let badge = app.descendants(matching: .any)["downloadedSongBadge-1"].firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        let like = app.buttons["Add to Liked songs: Just Like a Pill"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 10))
        let badgeX = badge.frame.midX, likeX = like.frame.midX
        like.tap()
        let liked = app.buttons["Remove from Liked songs: Just Like a Pill"].firstMatch
        XCTAssertTrue(liked.waitForExistence(timeout: 10))
        XCTAssertEqual(badge.frame.midX, badgeX, accuracy: 0.5)
        XCTAssertEqual(liked.frame.midX, likeX, accuracy: 0.5)
        capture("Saved badge stays beside Like when the song becomes liked", app: app)
        options.tap()
        XCTAssertTrue(app.buttons["Remove Download"].waitForExistence(timeout: 5)); app.buttons["Remove Download"].tap()
        XCTAssertTrue(app.staticTexts["Remove song download?"].firstMatch.waitForExistence(timeout: 5))
        capture("Confirm individual song removal", app: app)
        app.buttons["Remove Download"].tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "NOT (value CONTAINS %@)", "Downloaded"), object: song)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 10), .completed)
    }
}
