import XCTest
import UIKit

@MainActor enum UITestHierarchy {
    struct Entry {
        let snapshot: any XCUIElementSnapshot
        let ancestors: [any XCUIElementSnapshot]
    }
    static func entries(in root: any XCUIElementSnapshot) -> [Entry] {
        var result: [Entry] = []
        func visit(_ node: any XCUIElementSnapshot, ancestors: [any XCUIElementSnapshot]) {
            result.append(Entry(snapshot: node, ancestors: ancestors))
            for child in node.children { visit(child, ancestors: ancestors + [node]) }
        }
        visit(root, ancestors: [])
        return result
    }
}

final class LaunchTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }
    private struct VisibleRowFrames: Equatable {
        let row: CGRect
        let list: CGRect
        let window: CGRect
        let footer: CGRect?
        var fullyVisible: Bool {
            !row.isEmpty && list.contains(row) && window.contains(row) &&
                (footer.map { row.maxY <= $0.minY - 8 } ?? true)
        }
    }
    private struct VisibleRowObservation {
        let matches: Int
        let frames: VisibleRowFrames?
        let status: String
    }
    @MainActor private func visibleRowObservation(_ identifier: String, in snapshot: any XCUIElementSnapshot, clearingFooter: Bool = false) -> VisibleRowObservation {
        let matches = UITestHierarchy.entries(in: snapshot).filter {
            $0.snapshot.elementType == .button && $0.snapshot.identifier == identifier
        }
        guard matches.count == 1, let entry = matches.first else {
            return VisibleRowObservation(matches: matches.count, frames: nil, status: "target-count")
        }
        guard let list = entry.ancestors.reversed().first(where: {
            $0.elementType == .collectionView || ($0.elementType == .scrollView && $0.identifier == "albumGridScroll")
        }), let window = entry.ancestors.reversed().first(where: { $0.elementType == .window }) else {
            return VisibleRowObservation(matches: 1, frames: nil, status: "missing-container")
        }
        var footer: CGRect?
        if clearingFooter {
            let footers = UITestHierarchy.entries(in:snapshot).filter {
                $0.snapshot.elementType == .button && $0.snapshot.label == "Show playing song" &&
                    $0.snapshot.isEnabled && !$0.snapshot.frame.isEmpty && window.frame.contains($0.snapshot.frame)
            }
            guard footers.count == 1 else {
                return VisibleRowObservation(matches: 1, frames: nil, status: "footer-count-\(footers.count)")
            }
            footer = footers[0].snapshot.frame
        }
        let frames = VisibleRowFrames(row: entry.snapshot.frame, list: list.frame, window: window.frame, footer: footer)
        return VisibleRowObservation(matches: 1, frames: frames, status: frames.fullyVisible ? "visible" : "outside-or-empty")
    }
    @MainActor private func waitForVisibleRowToSettle(_ identifier: String, in app: XCUIApplication, clearingFooter: Bool = false) -> Bool {
        var previous: VisibleRowFrames?
        var samples = 0
        var stableSince = ProcessInfo.processInfo.systemUptime
        let started = stableSince
        var observations: [String] = []
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let captureStarted = ProcessInfo.processInfo.systemUptime
            let observation: VisibleRowObservation
            do {
                // One public capture supplies all geometry. Attribute reads on
                // its descendant snapshots do not make separate AX round trips.
                observation = self.visibleRowObservation(identifier, in: try app.snapshot(), clearingFooter: clearingFooter)
            } catch {
                observation = VisibleRowObservation(matches: 0, frames: nil, status: "capture-error")
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let frames = observation.frames, frames.fullyVisible {
                if frames == previous { samples += 1 }
                else { previous = frames; samples = 1; stableSince = now }
            } else {
                previous = nil; samples = 0; stableSince = now
            }
            let geometry = observation.frames.map { "row=\($0.row) list=\($0.list) window=\($0.window) footer=\(String(describing:$0.footer))" } ?? "frames=unavailable"
            observations.append(String(format: "observation=%d elapsed=%.3f capture=%.3f samples=%d stable=%.3f matches=%d status=%@ ",
                observations.count + 1, now - started, now - captureStarted, samples, now - stableSince, observation.matches, observation.status) + geometry)
            return samples >= 3 && now - stableSince >= 1
        }, object: nil)
        // Three identical, fully visible snapshots are still required. A slow
        // AX capture can itself take several seconds on a busy Apple runner;
        // do not reject a stable row because that capture crossed five seconds.
        let completed = XCTWaiter.wait(for: [settled], timeout: 10) == .completed
        let report = "Row settling \(identifier), completed=\(completed)\n" + observations.joined(separator: "\n")
        print(report)
        if !completed {
            let attachment = XCTAttachment(string: report)
            attachment.name = "Row settling observations"; attachment.lifetime = .keepAlways; add(attachment)
        }
        return completed
    }
    @MainActor func testAudiobookShelfRecoversAndKeepsKnownBooksDuringOutage() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launchEnvironment["ARRIFY_UI_SHELF_RECOVERY"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        let book = app.buttons["audiobook-book-one"]
        XCTAssertTrue(book.waitForExistence(timeout:20),"The first failed request must recover without a Retry tap")
        XCTAssertFalse(app.staticTexts["Your books will appear here when available."].exists)
        // Returning to the foreground refreshes the known shelf. This exercises
        // the real reconnect path without relying on a synthetic drag through
        // nested horizontal rails and native navigation-bar hit regions.
        XCUIDevice.shared.press(.home)
        app.activate()
        // The Continue listening rail and failure message can move this row
        // below the phone viewport. Reveal it before checking retention; lazy
        // accessibility membership is not the store's loaded-book membership.
        app.scrollViews["audiobookShelfScroll"].swipeUp()
        let reconnecting = app.staticTexts["Reconnecting to your bookshelf…"]
        XCTAssertTrue(reconnecting.waitForExistence(timeout:20))
        XCTAssertTrue(book.exists,"A failed refresh must retain the known book")
        XCTAssertTrue(book.isHittable,"The retained book must remain available during the failed refresh")
        XCTAssertFalse(app.staticTexts["Your books will appear here when available."].exists)
        XCTAssertTrue(reconnecting.waitForNonExistence(timeout:45),"Recovery continues while this screen is visible")
        XCTAssertTrue(book.exists)
    }
    @MainActor func testAudiobookAuthorSeriesNavigationAndBookNumbers() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        let firstBook = app.buttons["audiobook-book-one"]
        let initialShelf = app.scrollViews["audiobookShelfScroll"]
        XCTAssertTrue(initialShelf.waitForExistence(timeout: 20))
        for _ in 0..<4 where !firstBook.exists {
            let start = initialShelf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = initialShelf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(firstBook.waitForExistence(timeout:20))
        XCTAssertFalse(app.buttons["Listening settings"].exists, "Audiobook preferences belong in Settings")
        let tabletSearch = app.textFields["tabletSearch"]
        let search = tabletSearch.exists ? tabletSearch : app.searchFields.firstMatch
        let shelfScroll = app.scrollViews["audiobookShelfScroll"]
        for _ in 0..<4 where !search.exists || !search.isHittable {
            let start = shelfScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            let end = shelfScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(search.waitForExistence(timeout: 10)); XCTAssertTrue(search.isHittable)
        XCTAssertGreaterThanOrEqual(search.frame.width, 200, "Books search must have a readable field instead of a narrow toolbar capsule")
        if tabletSearch.exists {
            XCTAssertEqual(app.searchFields.count, 0, "iPad must reuse its existing search header")
            XCTAssertEqual(tabletSearch.label, "Search books, authors and narrators")
        }
        let shelf = XCTAttachment(screenshot: app.screenshot()); shelf.name = "Audiobooks with one aligned search and no duplicate settings"; shelf.lifetime = .keepAlways; add(shelf)
        search.tap(); search.typeText("Anomaly\n")
        XCTAssertTrue(app.segmentedControls["audiobookBrowseSections"].waitForExistence(timeout: 10), "Typing in the bookshelf must keep the audiobook search context")
        XCTAssertEqual(search.value as? String, "Anomaly")
        search.tap(); search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7) + "\n")
        let sections = app.segmentedControls["audiobookBrowseSections"]
        sections.buttons["Authors"].tap()
        XCTAssertTrue(app.buttons["A Writer"].waitForExistence(timeout:15)); app.buttons["A Writer"].tap()
        XCTAssertTrue(app.buttons["Stories"].firstMatch.waitForExistence(timeout:15))
        let author = XCTAttachment(screenshot:app.screenshot()); author.name = "Audiobook author and series"; author.lifetime = .keepAlways; add(author)
        app.buttons["Stories"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Book 2.5 · Stories"].firstMatch.waitForExistence(timeout:15))
        let series = XCTAttachment(screenshot:app.screenshot()); series.name = "Audiobook numbered series"; series.lifetime = .keepAlways; add(series)
        app.buttons["audiobook-book-one"].tap()
        XCTAssertTrue(app.staticTexts["Published 2024"].waitForExistence(timeout:10))
    }
    @MainActor func testAudiobookSeriesCoversRecoverUnreadableImagesAndForegroundFailures() {
        let app = openArtworkSeries()
        let rows = (1...4).map { app.buttons["audiobook-series-art-\($0)"] }
        XCTAssertTrue(rows[3].waitForExistence(timeout:15))
        waitForCover(rows[1],number:2)
        waitForCover(rows[0],number:1)
        XCTAssertFalse(hasCover(rows[2],number:3),"The fixture's first missing response must leave a placeholder")
        XCTAssertFalse(hasCover(rows[3],number:4))
        let before = XCTAttachment(screenshot:app.screenshot()); before.name = "Series covers before foreground recovery"; before.lifetime = .keepAlways; add(before)
        XCUIDevice.shared.press(.home); app.activate()
        waitForCover(rows[2],number:3); waitForCover(rows[3],number:4)
        for number in 1...4 { XCTAssertTrue(hasCover(rows[number-1],number:number),"Every visible series row must render its own real cover") }
        let after = XCTAttachment(screenshot:app.screenshot()); after.name = "Four recovered series covers"; after.lifetime = .keepAlways; add(after)
        XCTAssertTrue(app.staticTexts["Book 4 · Stories"].exists)
        XCTAssertFalse(app.buttons["audiobookPlayPause"].exists,"Artwork recovery must not start playback")
    }
    @MainActor func testAudiobookSeriesCoversRetryOnDetailReturnAndPullRefresh() {
        let app = openArtworkSeries(refresh:true)
        let third = app.buttons["audiobook-series-art-3"], fourth = app.buttons["audiobook-series-art-4"]
        XCTAssertTrue(fourth.waitForExistence(timeout:15))
        waitForCover(app.buttons["audiobook-series-art-2"],number:2)
        XCTAssertFalse(hasCover(third,number:3)); XCTAssertFalse(hasCover(fourth,number:4))
        app.buttons["audiobook-series-art-2"].tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10))
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(fourth.waitForExistence(timeout:10))
        // A second missing read on return is deliberate. Refresh must recheck
        // cover state even when the shelf returns the same book IDs and paths.
        let scroll = app.scrollViews["audiobookScopedShelfScroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout:10))
        let start = scroll.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.2))
        let end = scroll.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.85))
        start.press(forDuration:0.1,thenDragTo:end)
        waitForCover(third,number:3); waitForCover(fourth,number:4)
        let image = XCTAttachment(screenshot:app.screenshot()); image.name = "Series covers after details and refresh"; image.lifetime = .keepAlways; add(image)
    }
    @MainActor private func openArtworkSeries(refresh: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launchEnvironment["ARRIFY_UI_SERIES_ARTWORK"] = "1"
        if refresh { app.launchEnvironment["ARRIFY_UI_SERIES_ARTWORK_REFRESH"] = "1" }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        // The real artwork cache survives app relaunch. Each recovery case
        // needs its own account scope so an earlier case cannot supply its art.
        app.textFields["username"].tap(); app.textFields["username"].typeText("artwork-" + String(UUID().uuidString.prefix(8)))
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture"); app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        let sections = app.segmentedControls["audiobookBrowseSections"]
        XCTAssertTrue(sections.waitForExistence(timeout:20)); sections.buttons["Series"].tap()
        XCTAssertTrue(app.buttons["Stories"].firstMatch.waitForExistence(timeout:15)); app.buttons["Stories"].firstMatch.tap()
        return app
    }
    @MainActor private func waitForCover(_ row: XCUIElement, number: Int) {
        let rendered = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in self.hasCover(row,number:number) },object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[rendered],timeout:25),.completed,"The actual row screenshot must contain cover \(number)'s pixels")
    }
    @MainActor private func hasCover(_ row: XCUIElement, number: Int) -> Bool {
        guard row.exists, row.isHittable, let image = row.screenshot().image.cgImage else { return false }
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return false }
        var pixels = [UInt8](repeating:0,count:width*height*4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data:bytes.baseAddress,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image,in:CGRect(x:0,y:0,width:width,height:height)); return true
        }
        guard drawn else { return false }
        let colors = [(240,32,180),(32,210,235),(250,145,20),(70,50,235)]
        let target = colors[number-1]
        var matches = 0
        for pixel in stride(from:0,to:pixels.count,by:4) {
            if abs(Int(pixels[pixel])-target.0) < 12 && abs(Int(pixels[pixel+1])-target.1) < 12 && abs(Int(pixels[pixel+2])-target.2) < 12 { matches += 1 }
        }
        return matches > 500
    }
    @MainActor func testAudiobookShelfPlayerAndOptionalSettings() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20))
        app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20))
        app.buttons["Audiobooks"].firstMatch.tap()
        let book = app.buttons["audiobook-book-one"]
        XCTAssertTrue(book.waitForExistence(timeout:20)); book.tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10)); app.buttons["listenAudiobook"].tap()
        let control = app.buttons["audiobookPlayPause"]
        XCTAssertTrue(control.waitForExistence(timeout:20))
        let playing = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@", "Pause audiobook"), object:control)
        XCTAssertEqual(XCTWaiter.wait(for:[playing], timeout:20), .completed)
        app.buttons["Skip forward 30 seconds"].tap()
        let cursor = app.sliders["audiobookPosition"]
        let advanced = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
            guard let text = cursor.value as? String else { return false }
            let parts = text.split(separator:":").compactMap { Int($0) }
            return parts.count == 2 && parts[0]*60+parts[1] >= 70
        }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[advanced], timeout:10), .completed)
        control.tap()
        let paused = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@", "Play audiobook"), object:control)
        XCTAssertEqual(XCTWaiter.wait(for:[paused], timeout:10), .completed)
        app.buttons["Save bookmark"].tap()
        app.buttons["Bookmarks"].tap()
        XCTAssertTrue(app.buttons.containing(.staticText, identifier:"The next chapter").firstMatch.waitForExistence(timeout:10))
        app.buttons["Up Next"].tap()
        let continuous = app.switches["Continue to the next queued book"]
        if !continuous.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(continuous.waitForExistence(timeout:10)); XCTAssertEqual(continuous.value as? String,"0")
        let attachment = XCTAttachment(screenshot:app.screenshot()); attachment.name = "Audiobook player"; attachment.lifetime = .keepAlways; add(attachment)
        app.buttons["Close audiobook player"].tap()
        XCTAssertTrue(app.buttons["audiobookMiniPlayer"].waitForExistence(timeout:10))
        app.buttons["audiobookMiniPlayer"].tap()
        XCTAssertTrue(app.buttons["audiobookPlayPause"].waitForExistence(timeout:10))
    }
    @MainActor func testAudiobookChapterJumpHighlightsPlayingChapterAndCanMarkUnread() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launchEnvironment["ARRIFY_UI_UNREAD_READ_RACE"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        let book = app.buttons["audiobook-book-one"]
        XCTAssertTrue(book.waitForExistence(timeout:20)); book.tap()
        let chapter = app.buttons["audiobookChapter-60.0"]
        let detailScroll = app.scrollViews["audiobookDetailScroll"]
        for _ in 0..<5 {
            if chapter.isHittable && chapter.frame.maxY <= detailScroll.frame.maxY-24 { break }
            detailScroll.swipeUp()
        }
        XCTAssertTrue(chapter.waitForExistence(timeout:10))
        XCTAssertGreaterThanOrEqual(chapter.frame.height,44)
        XCTAssertLessThanOrEqual(chapter.frame.maxY,detailScroll.frame.maxY-24,"The whole row must be above the bottom player before tapping its center")
        chapter.coordinate(withNormalizedOffset:CGVector(dx:0.65,dy:0.5)).tap()
        let player = app.buttons["audiobookPlayPause"]
        XCTAssertTrue(player.waitForExistence(timeout:20))
        let playingChapter = app.buttons["audiobookPlayerChapter-60.0"]
        for _ in 0..<5 where !playingChapter.isHittable { app.swipeUp() }
        XCTAssertTrue(playingChapter.waitForExistence(timeout:10))
        let selected = XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Playing"),object:playingChapter)
        let result = XCTWaiter.wait(for:[selected],timeout:20)
        let screenshot = XCTAttachment(screenshot:app.screenshot()); screenshot.name = "Playing chapter and download indicator"; screenshot.lifetime = .keepAlways; add(screenshot)
        XCTAssertEqual(result,.completed,"Chapter selected=\(playingChapter.isSelected), value=\(String(describing:playingChapter.value)), player=\(player.label)")
        XCTAssertTrue(playingChapter.isSelected)
        playingChapter.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Paused"),object:playingChapter)],timeout:10),.completed,"The playing chapter pauses instead of restarting")
        XCTAssertEqual(player.label,"Play audiobook")
        playingChapter.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Playing"),object:playingChapter)],timeout:20),.completed)
        playingChapter.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Paused"),object:playingChapter)],timeout:10),.completed)
        let download = app.descendants(matching:.any).matching(identifier:"audiobookPlayerDownload").firstMatch
        for _ in 0..<5 where !download.isHittable { app.swipeDown() }
        XCTAssertTrue(download.waitForExistence(timeout:10))
        XCTAssertGreaterThanOrEqual(download.frame.height,44)
        XCTAssertTrue(download.label.lowercased().contains("download"))
        let downloadScreenshot = XCTAttachment(screenshot:app.screenshot()); downloadScreenshot.name = "Audiobook cover and download circle"; downloadScreenshot.lifetime = .keepAlways; add(downloadScreenshot)
        let cover = app.buttons["audiobookPlayerCoverDetails"]
        for _ in 0..<5 where !cover.isHittable { app.scrollViews["audiobookPlayerScroll"].swipeDown() }
        XCTAssertTrue(cover.isHittable); cover.tap()
        let embeddedScroll = app.scrollViews["audiobookPlayerDetailScroll"]
        let detailsListen = embeddedScroll.buttons["listenAudiobookFromPlayer"]
        XCTAssertTrue(detailsListen.waitForExistence(timeout:10))
        XCTAssertEqual(detailsListen.label,"Play audiobook")
        detailsListen.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@","Pause audiobook"),object:detailsListen)],timeout:20),.completed,"Details follows live playback without reopening the player")
        detailsListen.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@","Play audiobook"),object:detailsListen)],timeout:10),.completed)
        let embeddedChapter = embeddedScroll.buttons["audiobookPlayerDetailChapter-60.0"]
        for _ in 0..<5 where !embeddedChapter.isHittable { embeddedScroll.swipeUp() }
        XCTAssertTrue(embeddedChapter.isHittable); XCTAssertTrue(embeddedChapter.isSelected)
        embeddedChapter.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Playing"),object:embeddedChapter)],timeout:20),.completed)
        embeddedChapter.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","Paused"),object:embeddedChapter)],timeout:10),.completed,"The current chapter also toggles safely from book details")
        let controls = XCTAttachment(screenshot:app.screenshot()); controls.name = "Current chapter pauses without leaving book details"; controls.lifetime = .keepAlways; add(controls)
        let embeddedBack = app.navigationBars.matching(identifier:"Audiobook").allElementsBoundByIndex.last(where:{ $0.isHittable })?.buttons.element(boundBy:0)
        XCTAssertTrue(embeddedBack?.isHittable == true); embeddedBack?.tap()
        app.buttons["Close audiobook player"].tap()
        app.buttons["detailBookActions"].tap()
        // Native menus on iOS 27 expose labels but omit these SwiftUI action identifiers.
        let unread = app.buttons["Mark as unread"]
        XCTAssertTrue(unread.waitForExistence(timeout:10)); unread.tap()
        let listen = app.buttons["listenAudiobook"]
        let reset = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in listen.exists && listen.label.contains("Listen now") },object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[reset],timeout:20),.completed)
        let stale = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in listen.label.contains("Continue listening") },object:nil)
        stale.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for:[stale],timeout:2),.completed)
    }
    @MainActor func testHomeAudiobookPlayAndMenuContinueStartWithoutSecondPlay() {
        for fromMenu in [false,true] {
            let app = openBookFixture(["ARRIFY_UI_STALE_BOOK_PROGRESS":"1"])
            app.buttons["Home"].firstMatch.tap()
            let resume = app.buttons["homeResumeBook-book-one"]
            XCTAssertTrue(resume.waitForExistence(timeout:15))
            if fromMenu {
                app.buttons["homeContinueBookActions-book-one"].tap()
                let action = app.buttons["Continue listening"]
                XCTAssertTrue(action.waitForExistence(timeout:5)); action.tap()
            } else { resume.tap() }
            let control = app.buttons["audiobookPlayPause"]
            XCTAssertTrue(control.waitForExistence(timeout:15))
            let playing = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@","Pause audiobook"),object:control)
            XCTAssertEqual(XCTWaiter.wait(for:[playing],timeout:15),.completed)
            let position = app.sliders["audiobookPosition"]
            XCTAssertTrue(position.exists)
            let first = position.value as? String ?? ""
            let advancing = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
                (position.value as? String ?? "") != first
            },object:nil)
            XCTAssertEqual(XCTWaiter.wait(for:[advancing],timeout:10),.completed,"One Home action must start real player progress")
            app.terminate()
        }
    }

    @MainActor func testAudiobookActionsUnreadAndFinishedStayConsistentAcrossShelves() {
        let app = openBookFixture(["ARRIFY_UI_STALE_BOOK_PROGRESS":"1"],arguments:["-audiobookListLayout","YES"])
        @MainActor func chooseMenuAction(_ title: String) {
            let action = app.buttons[title]
            XCTAssertTrue(action.waitForExistence(timeout: 5), title)
            // Native menu accessibility activation points can miss an item
            // on iPad. Tap its visible center and require delivery before
            // interacting with the shelf behind the popover.
            XCTAssertFalse(action.frame.isEmpty)
            action.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: action)
            XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed, "The \(title) menu action must be delivered")
        }
        app.buttons["Home"].firstMatch.tap()
        let homeBook = app.buttons["homeContinueBook-book-one"]
        XCTAssertTrue(homeBook.waitForExistence(timeout:10))
        homeBook.tap()
        XCTAssertTrue(app.buttons["detailBookActions"].waitForExistence(timeout:10))
        XCTAssertFalse(app.buttons["audiobookPlayPause"].exists,"Home title navigation must not autoplay either")
        app.navigationBars["Audiobook"].buttons.element(boundBy:0).tap()
        XCTAssertFalse(app.descendants(matching:.any)["homePullRefresh"].exists,"Navigation/layout must not arm refresh")
        app.buttons["Library"].firstMatch.tap()
        if !app.scrollViews["audiobookShelfScroll"].exists {
            XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:10))
            app.buttons["Audiobooks"].firstMatch.tap()
        }
        let card = app.buttons["continue-audiobook-book-one"]
        XCTAssertTrue(card.waitForExistence(timeout:15))
        app.buttons["continueBookActions-book-one"].tap()
        for title in ["Book details","Play next","Add to Up Next","Mark as unread","Mark as finished"] { XCTAssertTrue(app.buttons[title].waitForExistence(timeout:5),title) }
        chooseMenuAction("Book details")
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10))
        XCTAssertFalse(app.buttons["audiobookPlayPause"].exists,"Opening details must not start playback")
        XCTAssertTrue(app.buttons["detailBookActions"].exists)
        app.navigationBars["Audiobook"].buttons.element(boundBy:0).tap()
        app.buttons["audiobookFilter-started"].tap()
        let row = app.buttons["audiobook-book-one"]
        XCTAssertTrue(row.waitForExistence(timeout:10))
        app.buttons["shelfBookActions-book-one"].tap()
        for title in ["Book details","Play next","Add to Up Next","Mark as unread","Mark as finished"] { XCTAssertTrue(app.buttons[title].waitForExistence(timeout:5),title) }
        chooseMenuAction("Book details")
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10))
        app.buttons["detailBookActions"].tap()
        XCTAssertTrue(app.buttons["Mark as finished"].waitForExistence(timeout:5))
        chooseMenuAction("Mark as unread")
        let reset = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label CONTAINS %@","Listen now"),object:app.buttons["listenAudiobook"])
        XCTAssertEqual(XCTWaiter.wait(for:[reset],timeout:15),.completed)
        app.navigationBars["Audiobook"].buttons.element(boundBy:0).tap()
        XCTAssertTrue(app.staticTexts["No books in progress"].waitForExistence(timeout:10))
        app.scrollViews["audiobookShelfScroll"].swipeDown()
        XCTAssertFalse(row.exists,"A stale refresh must not resurrect a reset book")
        app.buttons["audiobookFilter-unstarted"].tap()
        XCTAssertTrue(row.waitForExistence(timeout:10))
        app.buttons["audiobookFilter-all"].tap()
        XCTAssertTrue(row.waitForExistence(timeout:10))
        XCTAssertFalse(card.exists,"Unread must leave Continue listening too")
        app.buttons["shelfBookActions-book-one"].tap(); chooseMenuAction("Mark as finished")
        XCTAssertTrue(row.staticTexts["Finished"].waitForExistence(timeout: 10), "Wait for the reading-status action before switching shelves")
        app.buttons["audiobookFilter-finished"].tap()
        XCTAssertTrue(row.waitForExistence(timeout:10))
        XCTAssertTrue(row.staticTexts["Finished"].exists)
        XCTAssertFalse(app.buttons["audiobookPlayPause"].exists,"Reading-status changes must never autoplay")
        let image = XCTAttachment(screenshot:XCUIScreen.main.screenshot()); image.name = "Consistent audiobook actions and reading shelves"; image.lifetime = .keepAlways; add(image)
    }

    @MainActor func testAudiobookRecoveryKeepsChaptersAndPlayerOpensBookDetails() {
        let app = openBookFixture(["ARRIFY_UI_BOOK_EDITION_CONFLICT":"1"])
        app.buttons["audiobook-book-one"].tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10)); app.buttons["listenAudiobook"].tap()
        let review = app.buttons["reviewAudiobookPlace"]
        XCTAssertTrue(review.waitForExistence(timeout:15))
        let scroll = app.scrollViews["audiobookPlayerScroll"]
        for _ in 0..<5 where !review.isHittable { scroll.swipeUp() }
        XCTAssertTrue(app.buttons["audiobookPlayerChapter-0.0"].exists)
        XCTAssertTrue(app.buttons["audiobookPlayerChapter-60.0"].exists)
        XCTAssertFalse(app.buttons["Resume server position"].exists)
        XCTAssertFalse(app.buttons["Keep this device’s position"].exists)
        let player = XCTAttachment(screenshot:XCUIScreen.main.screenshot()); player.name = "Audiobook recovery card with intact chapters"; player.lifetime = .keepAlways; add(player)
        review.tap()
        XCTAssertTrue(app.buttons["useRemoteAudiobookPlace"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["0:40"].exists); XCTAssertTrue(app.staticTexts["0:20"].exists)
        let sheet = XCTAttachment(screenshot:XCUIScreen.main.screenshot()); sheet.name = "Choose an audiobook saved place"; sheet.lifetime = .keepAlways; add(sheet)
        app.buttons["Done"].tap()
        let cover = app.buttons["audiobookPlayerCoverDetails"]
        for _ in 0..<6 where !cover.isHittable { scroll.swipeDown() }
        XCTAssertTrue(cover.isHittable); cover.tap()
        XCTAssertTrue(app.buttons["listenAudiobookFromPlayer"].waitForExistence(timeout:10))
        XCTAssertTrue(app.buttons["playerDetailBookActions"].exists)
        let detail = XCTAttachment(screenshot:XCUIScreen.main.screenshot()); detail.name = "Book details directly from the audiobook player"; detail.lifetime = .keepAlways; add(detail)
    }

    @MainActor func testAudiobookListLoadsPagesRetriesAndKeepsPositionAfterDetails() {
        let app = openBookFixture(["ARRIFY_UI_BOOK_PAGING":"1","ARRIFY_UI_BOOK_PAGE_FAILURE":"1"],expectedBook:"book-page-001",arguments:["-audiobookListLayout","YES"])
        XCTAssertTrue(app.buttons["Show cover grid"].exists)
        let shelf = app.scrollViews["audiobookShelfScroll"]
        let last = app.buttons["audiobook-book-page-036"]
        XCTAssertFalse(app.buttons["More books"].exists)
        XCTAssertFalse(last.exists,"A prefetched footer must not drain the library before scrolling")
        let retry = app.buttons["audiobookPageRetry"]
        for _ in 0..<20 where !retry.isHittable { shelf.swipeUp() }
        XCTAssertTrue(retry.waitForExistence(timeout:10)); XCTAssertTrue(retry.isHittable)
        XCTAssertTrue(app.buttons["audiobook-book-page-012"].exists,"A failed page must keep the loaded page at its scroll position")
        retry.tap()
        for _ in 0..<24 where !last.isHittable { shelf.swipeUp() }
        XCTAssertTrue(last.isHittable,"Continuous scrolling must reach the final book without a More tap")
        XCTAssertFalse(retry.exists); XCTAssertFalse(app.buttons["More books"].exists)
        let beforeDetails = last.frame.minY
        last.tap()
        XCTAssertTrue(app.buttons["listenAudiobook"].waitForExistence(timeout:10))
        app.navigationBars["Audiobook"].buttons.element(boundBy:0).tap()
        XCTAssertTrue(last.isHittable,"Returning from details must retain all loaded pages")
        XCTAssertEqual(last.frame.minY,beforeDetails,accuracy:3,"Returning from details must preserve the browsing position")
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        XCTAssertTrue(last.isHittable, "Foreground refresh must retain every loaded shelf page")
        XCTAssertEqual(last.frame.minY, beforeDetails, accuracy: 3, "Foreground metadata refresh must preserve the book being viewed")
        let list = XCTAttachment(screenshot:app.screenshot()); list.name = "Audiobook continuous list reaches final page"; list.lifetime = .keepAlways; add(list)
    }

    @MainActor func testAudiobookGridLoadsPagesAfterChangingFilters() {
        let app = openBookFixture(["ARRIFY_UI_BOOK_PAGING":"1"],expectedBook:"book-page-001",arguments:["-audiobookListLayout","NO"])
        let shelf = app.scrollViews["audiobookShelfScroll"]
        let last = app.buttons["audiobook-book-page-036"]
        XCTAssertTrue(app.buttons["Show book list"].exists)
        app.buttons["audiobookFilter-started"].tap()
        XCTAssertTrue(app.buttons["audiobook-book-page-001"].waitForExistence(timeout:15))
        XCTAssertFalse(last.exists,"Changing filters starts a new page sequence")
        for _ in 0..<30 where !last.isHittable { shelf.swipeUp() }
        XCTAssertTrue(last.isHittable,"The cover grid must use the same continuous paging")
        XCTAssertFalse(app.buttons["More books"].exists)
        let covers = XCTAttachment(screenshot:app.screenshot()); covers.name = "Audiobook continuous cover grid reaches final page"; covers.lifetime = .keepAlways; add(covers)
    }

    @MainActor private func openBookFixture(_ environment: [String:String],expectedBook: String = "book-one",arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        for (key,value) in environment { app.launchEnvironment[key] = value }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        XCTAssertTrue(app.buttons["audiobook-" + expectedBook].waitForExistence(timeout:15))
        return app
    }

    @MainActor func testAudiobookDownloadPiePausesAndResumesWithoutPausingPlayback() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_AUDIOBOOKS"] = "1"
        app.launchEnvironment["ARRIFY_UI_DOWNLOAD_CONTROL"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout:30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout:20)); app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Audiobooks"].firstMatch.waitForExistence(timeout:20)); app.buttons["Audiobooks"].firstMatch.tap()
        let book = app.buttons["audiobook-book-one"]
        XCTAssertTrue(book.waitForExistence(timeout:20)); book.tap()
        let detailDownload = app.buttons["audiobookDetailDownload"]
        XCTAssertTrue(detailDownload.waitForExistence(timeout:10)); detailDownload.tap()
        let halfDownloaded = XCTNSPredicateExpectation(predicate:NSPredicate(format:"value CONTAINS %@","50%"),object:detailDownload)
        XCTAssertEqual(XCTWaiter.wait(for:[halfDownloaded],timeout:15),.completed)
        app.buttons["listenAudiobook"].tap()
        let playback = app.buttons["audiobookPlayPause"]
        XCTAssertTrue(playback.waitForExistence(timeout:20))
        let playing = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@","Pause audiobook"),object:playback)
        XCTAssertEqual(XCTWaiter.wait(for:[playing],timeout:20),.completed)
        let download = app.buttons["audiobookPlayerDownload"]
        XCTAssertTrue(download.waitForExistence(timeout:10)); XCTAssertEqual(download.label,"Pause download")
        XCTAssertEqual(download.frame.width,44,accuracy:1); XCTAssertEqual(download.frame.height,44,accuracy:1)
        let title = app.buttons["audiobookPlayerTitle"]
        XCTAssertTrue(title.waitForExistence(timeout:10))
        XCTAssertLessThanOrEqual(title.frame.maxX,download.frame.minX)
        XCTAssertEqual(title.frame.midY,download.frame.midY,accuracy:1)
        XCTAssertLessThanOrEqual(download.frame.maxX,app.scrollViews["audiobookPlayerScroll"].frame.maxX-32)
        let active = XCTAttachment(screenshot:app.screenshot()); active.name = "Title download pie at 50 percent"; active.lifetime = .keepAlways; add(active)
        download.tap()
        let paused = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@ AND value CONTAINS %@","Resume download","50%"),object:download)
        XCTAssertEqual(XCTWaiter.wait(for:[paused],timeout:15),.completed)
        XCTAssertEqual(playback.label,"Pause audiobook","Download Pause must not pause listening")
        let stopped = XCTAttachment(screenshot:app.screenshot()); stopped.name = "Title download pie paused yellow"; stopped.lifetime = .keepAlways; add(stopped)
        download.tap()
        let resumed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label == %@","Pause download"),object:download)
        XCTAssertEqual(XCTWaiter.wait(for:[resumed],timeout:15),.completed)
        XCTAssertEqual(playback.label,"Pause audiobook")
        download.tap()
    }
    @MainActor func testSongsInitialFailureAndVisiblePageRetry() { checkCatalogPaging("Songs") }
    @MainActor func testAlbumsSelectDistinctItemsAndVisiblePageRetry() { checkCatalogPaging("Albums") }
    @MainActor func testArtistsSelectDistinctItemsAndVisiblePageRetry() { checkCatalogPaging("Artists") }
    @MainActor func testAlbumGridKeepsPositionWhenTitlePagesAppendAndRetry() { checkAlbumGridPosition(sort: "title") }
    @MainActor func testAlbumGridKeepsPositionWhenRecentPagesAppendAndRetry() { checkAlbumGridPosition(sort: "recent") }
    @MainActor private func checkAlbumGridPosition(sort: String) {
        // This covers twelve pages plus details/foregrounding. A hosted phone
        // can legitimately take nearly ten minutes for the same600 assertions.
        executionTimeAllowance = 900
        let app = XCUIApplication()
        app.launchArguments = ["-albumGrid", "YES", "-librarySort-albums", sort]
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_CATALOG_PAGING"] = "1"
        app.launchEnvironment["ARRIFY_UI_ALBUM_LONG_SCROLL"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Albums"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["Albums"].firstMatch.tap()
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10)); retry.tap()
        func album(_ id: Int) -> XCUIElement { app.buttons["catalogEntry-albums:\(id)"] }
        let first = album(1), last = album(600)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let nativeGrid = app.scrollViews["albumGridScroll"]
        let scroll = nativeGrid.exists ? nativeGrid : app.collectionViews.firstMatch
        func retryVisible() -> Bool { retry.exists && !retry.frame.isEmpty && scroll.frame.contains(retry.frame) }
        for _ in 0..<35 {
            if retryVisible() { break }
            scroll.swipeUp(velocity: .fast)
        }
        let boundary = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in retryVisible() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [boundary], timeout: 10), .completed)
        // A row can still exist after the containing List cell jumps to its top.
        // Verify its on-screen position at the append, before any further swipe.
        XCTAssertTrue(album(50).isHittable)
        let before = album(50).frame.minY
        retry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(album(51).waitForExistence(timeout: 15))
        XCTAssertTrue(album(50).isHittable, "Appending albums must not return the cover grid to its beginning")
        XCTAssertEqual(album(50).frame.minY, before, accuracy: 3, "A page retry must keep the same album at the same position")
        XCTAssertFalse(first.exists && first.isHittable, "The first album must stay offscreen after a page append")
        // Traverse twelve real-sized pages. The import/revision change lands
        // after album500, matching the reported reset far into the library.
        for _ in 0..<150 {
            if last.exists && last.isHittable { break }
            scroll.swipeUp(velocity: .fast)
            XCTAssertFalse(first.exists && first.isHittable, "Further pages and a catalog revision change must not reset the grid")
        }
        XCTAssertTrue(album(600).isHittable, "Both sort orders must reach album600 without resetting after ten pages")
        let end = album(600).frame.minY
        album(600).tap()
        XCTAssertTrue(app.staticTexts["Album song 600"].waitForExistence(timeout: 10))
        app.navigationBars["Catalog Album 600"].buttons["BackButton"].tap()
        XCTAssertTrue(album(600).isHittable)
        XCTAssertEqual(album(600).frame.minY, end, accuracy: 3, "Returning from album details must retain the loaded grid position")
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(album(600).waitForExistence(timeout: 15))
        XCTAssertTrue(album(600).isHittable)
        XCTAssertEqual(album(600).frame.minY, end, accuracy: 3, "Returning to the app must retain the album grid position")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Album grid \(sort) retains its position after paging and details"; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor private func checkCatalogPaging(_ section: String) {
        // This traverses three pages, retries a failed page and opens distinct
        // details. Hosted iPhones can exceed the default five-minute allowance
        // after all assertions pass; retain a bounded ten-minute test budget.
        executionTimeAllowance = 600
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_CATALOG_PAGING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons[section].firstMatch.waitForExistence(timeout: 15))
        app.buttons[section].firstMatch.tap()
        XCTAssertTrue(app.buttons["Retry"].waitForExistence(timeout: 10))
        app.buttons["Retry"].tap()
        func rowIdentifier(_ id: Int) -> String { section == "Songs" ? "songRow-\(id)" : "catalogEntry-\(section.lowercased()):\(id)" }
        func row(_ id: Int) -> XCUIElement { app.buttons[rowIdentifier(id)] }
        let first = row(1)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        // A prefetched footer must not drain the next page before the user scrolls.
        let quiet = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.buttons["Retry"].exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [quiet], timeout: 3), .timedOut)
        if section != "Songs" {
            for id in [1, 2] {
                XCTAssertTrue(row(id).isHittable)
                row(id).tap()
                if section == "Artists" {
                    let album = app.buttons["catalogEntry-albums:\(id)"]
                    XCTAssertTrue(album.waitForExistence(timeout: 10)); album.tap()
                }
                XCTAssertTrue(app.staticTexts["Album song \(id)"].waitForExistence(timeout: 10), "Each selection must open its own album")
                let albumBar = app.navigationBars[String(format: "Catalog Album %03d", id)]
                XCTAssertTrue(albumBar.waitForExistence(timeout: 5))
                albumBar.buttons["BackButton"].tap()
                if section == "Artists" {
                    let artistBar = app.navigationBars[String(format: "Catalog Artist %03d", id)]
                    XCTAssertTrue(artistBar.waitForExistence(timeout: 5))
                    artistBar.buttons["BackButton"].tap()
                }
                XCTAssertTrue(first.waitForExistence(timeout: 5), "Back must return to the catalog without reopening a detail")
            }
        }
        let albumGrid = app.scrollViews["albumGridScroll"]
        let list = section == "Albums" && albumGrid.exists ? albumGrid : app.collectionViews.firstMatch
        let retry = app.buttons["Retry"]
        func retryFullyVisible() -> Bool {
            guard retry.exists else { return false }
            let frame = retry.frame
            return !frame.isEmpty && list.frame.contains(frame)
        }
        // Traverse the full 120-item fixture with deliberate flings. Default
        // short swipes need dozens of accessibility round trips on iPhone.
        // Keep the same visible Retry/final-row assertions.
        for _ in 0..<35 {
            if retryFullyVisible() { break }
            list.swipeUp(velocity: .fast)
        }
        // Inserting the failure footer during a fling changes the content bounds.
        // Let that layout settle, then bring the actual Retry row into view.
        let visibleRetry = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in retryFullyVisible() }, object:nil)
        if XCTWaiter.wait(for:[visibleRetry], timeout:2) != .completed {
            list.swipeUp(velocity:.slow)
        }
        let settledRetry = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in retryFullyVisible() }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[settledRetry], timeout:5), .completed, "Reaching the boundary must show the next-page retry")
        // The frame is verified inside the list; avoid UIKit's transient invalid
        // suggested activation point while the newly inserted footer settles.
        retry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let next = row(51)
        XCTAssertTrue(next.waitForExistence(timeout: 10), "Retry must resume the failed page, not reset to page one")
        let last = row(120)
        let lastIdentifier = rowIdentifier(120)
        // A fast fling can expose a newly inserted row before XCTest can
        // compute its activation point. Use geometry only to stop scrolling;
        // retain the interaction assertion after consecutive stable snapshots.
        for _ in 0..<55 {
            if let snapshot = try? app.snapshot(), visibleRowObservation(lastIdentifier, in: snapshot).frames?.fullyVisible == true { break }
            list.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(waitForVisibleRowToSettle(lastIdentifier, in: app), "The final item must settle fully inside the list and window")
        XCTAssertTrue(last.isHittable, "Continuous paging must reach the final item")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(section) final catalog page"; screenshot.lifetime = .keepAlways; add(screenshot)
        XCTAssertFalse(app.buttons["Retry"].exists)
        if section == "Artists" {
            last.tap()
            XCTAssertTrue(app.navigationBars["Catalog Artist 120"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["catalogEntry-albums:120"].waitForExistence(timeout: 10), "The final artist must open its own albums")
        }
    }
    @MainActor func testLongSongsListCentersCurrentAndManualBrowsingSuspendsFollowing() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
        app.launchEnvironment["ARRIFY_UI_LONG_LIST"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Songs"].firstMatch.tap()
        let current = app.buttons["songRow-75"]
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: current)
        waitForExpectations(timeout: 10)
        XCTAssertLessThan(abs(current.frame.midY - app.frame.midY), app.frame.height * 0.25)
        XCTAssertFalse(app.buttons["Earlier items"].exists)
        XCTAssertFalse(app.buttons["Show playing song"].exists)
        // Song 1 is outside the initial window around song 75. Reaching it
        // requires automatic previous-page loading as well as actual scrolling.
        let listX = current.frame.midX / app.frame.width
        let first = app.buttons["songRow-1"]
        for _ in 0..<24 {
            if first.isHittable { break }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: listX, dy: 0.34))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: listX, dy: 0.72))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(first.isHittable, "Scrolling upward must load songs before the initial window")
        XCTAssertFalse(current.isHittable, "Manual browsing must not recenter on the playing song")
        XCTAssertFalse(app.buttons["Show playing song"].exists, "Songs must not reserve space for a return bar")
        app.buttons["Next song"].firstMatch.tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", "Song 110"), evaluatedWith: app.buttons["expandPlayer"])
        waitForExpectations(timeout: 10)
        XCTAssertTrue(first.isHittable, "Changing tracks after manual scrolling must preserve the browsing position")
        app.buttons["Home"].firstMatch.tap()
        app.buttons["Songs"].firstMatch.tap()
        let next = app.buttons["songRow-110"]
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: next)
        waitForExpectations(timeout: 10)
        XCTAssertLessThan(abs(next.frame.midY - app.frame.midY), app.frame.height * 0.25)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Songs reopens at current song without return bar"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Pause"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Home"].firstMatch.tap()
        app.buttons["Songs"].firstMatch.tap()
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: first)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(next.isHittable, "A paused selection must not override the normal sorted starting point")
    }
    @MainActor func testCollectionShuffleStartsPlaybackAndReflectsState() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Albums"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Albums"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].firstMatch.waitForExistence(timeout: 10))
        app.staticTexts["M!ssundaztood"].firstMatch.tap()
        let shuffle = app.buttons["shuffleCollection"]
        let play = app.buttons["playCollection"]
        XCTAssertTrue(shuffle.waitForExistence(timeout: 10))
        XCTAssertEqual(shuffle.value as? String, "off")
        XCTAssertEqual(shuffle.label, "Shuffle")
        shuffle.tap()
        expectation(for: NSPredicate(format: "value == 'on' AND enabled == true"), evaluatedWith: shuffle)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(play.label, "Pause")
        XCTAssertEqual(shuffle.label, "Shuffle", "The label stays stable when enabled")
        XCTAssertTrue(app.navigationBars["M!ssundaztood"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Collection shuffle active"; shot.lifetime = .keepAlways; add(shot)
        play.tap()
        expectation(for: NSPredicate(format: "label == 'Play' AND enabled == true"), evaluatedWith: play)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(shuffle.value as? String, "on")
        shuffle.tap()
        expectation(for: NSPredicate(format: "label == 'Pause' AND enabled == true"), evaluatedWith: play)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(shuffle.value as? String, "on", "Resume must retain shuffle")
        app.buttons["expandPlayer"].tap()
        let playerShuffle = app.buttons["Shuffle upcoming songs"]
        XCTAssertTrue(playerShuffle.waitForExistence(timeout: 10))
        XCTAssertEqual(playerShuffle.value as? String, "on")
        playerShuffle.tap()
        expectation(for: NSPredicate(format: "value == 'off'"), evaluatedWith: playerShuffle)
        waitForExpectations(timeout: 10)
        let closePlayer = app.buttons["Close player"]
        closePlayer.tap()
        XCTAssertTrue(closePlayer.waitForNonExistence(timeout: 10))
        XCTAssertEqual(shuffle.value as? String, "off", "Both shuffle controls must reflect the same state")
        shuffle.tap()
        expectation(for: NSPredicate(format: "value == 'on' AND enabled == true"), evaluatedWith: shuffle)
        waitForExpectations(timeout: 20)
        shuffle.tap()
        expectation(for: NSPredicate(format: "value == 'off' AND enabled == true"), evaluatedWith: shuffle)
        waitForExpectations(timeout: 20)
        XCTAssertEqual(play.label, "Pause", "Turning shuffle off must not stop playback")
    }
    @MainActor func testCurrentTrackIsMarkedInListAndQueue() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Library"].firstMatch.tap()
        app.buttons["Songs"].firstMatch.tap()
        let current = app.buttons["songRow-1"]
        let other = app.buttons["songRow-2"]
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        XCTAssertEqual(current.value as? String, "Now playing")
        XCTAssertEqual(other.value as? String ?? "", "")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Current song highlighted in list"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Pause"].firstMatch.tap()
        let paused = NSPredicate(format: "value == %@", "Paused")
        expectation(for: paused, evaluatedWith: current)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.buttons["Close player"].exists, "Playback controls must not open the player")
        let expand = app.buttons["expandPlayer"]
        expand.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.85)).tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 5), "The open metadata area must open the player")
        XCTAssertTrue(app.buttons["upNext"].waitForExistence(timeout: 5))
        app.buttons["upNext"].tap()
        let queueCurrent = app.descendants(matching: .any)["queueCurrentTrack"].firstMatch
        XCTAssertTrue(queueCurrent.waitForExistence(timeout: 10))
        XCTAssertEqual(queueCurrent.value as? String, "Paused")
        XCTAssertTrue(app.buttons["Play queued Family Portrait"].exists)
        XCTAssertEqual(app.buttons["Play queued Just Like a Pill"].value as? String ?? "", "", "An upcoming duplicate must not be marked current")
        let queueShot = XCTAttachment(screenshot: app.screenshot()); queueShot.name = "Queue current track and context"; queueShot.lifetime = .keepAlways; add(queueShot)
    }
    @MainActor func testSongRowsKeepMetadataReadableWithPopularityAndLargerText() {
        for category in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryXXXL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = XCUIApplication()
            app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
            app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
            app.launchEnvironment["ARRIFY_UI_ROW_LAYOUT"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", category]
            app.launch()
            XCTAssertTrue(app.navigationBars["Arrify"].waitForExistence(timeout: 30))
            let username = app.textFields["username"]
            for _ in 0..<6 where !username.exists || !username.isHittable { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(username.isHittable); username.tap(); username.typeText("row-layout")
            let password = app.secureTextFields["password"]
            for _ in 0..<6 where !password.isHittable { app.swipeUp(velocity: .slow) }
            password.tap(); password.typeText("fixture")
            for _ in 0..<6 where !app.buttons["signIn"].isHittable { app.swipeUp(velocity: .slow) }
            app.buttons["signIn"].tap()
            XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 20) || app.buttons["tabletNavigationMenu"].waitForExistence(timeout: 5))
            let songs = app.buttons["Songs"].firstMatch
            if !songs.exists || !songs.isHittable {
                let navigation = app.buttons["tabletNavigationMenu"]
                if navigation.exists, navigation.isHittable { navigation.tap() }
                else { app.buttons["Library"].firstMatch.tap() }
            }
            XCTAssertTrue(songs.waitForExistence(timeout: 10)); songs.tap()
            let current = app.buttons["songRow-1"]
            XCTAssertTrue(current.waitForExistence(timeout: 10))
            XCTAssertEqual(current.label, "Play Tom and Jerry by John Mayer")
            XCTAssertEqual(current.value as? String, "Now playing")
            XCTAssertGreaterThanOrEqual(current.frame.width, 188, "Artwork and metadata must not collapse into a few letters per line")
            if category == "UICTContentSizeCategoryL" { XCTAssertLessThanOrEqual(current.frame.height, 110) }
            if category == "UICTContentSizeCategoryXXXL" { XCTAssertLessThanOrEqual(current.frame.height, 160) }
            let like = app.buttons["Add to Liked songs: Tom and Jerry"]
            let more = app.buttons["More options for Tom and Jerry"]
            for _ in 0..<8 where !like.isHittable || !more.isHittable {
                let list = app.collectionViews.firstMatch
                let footer = app.descendants(matching: .any)["phonePlaybackFooter"].firstMatch
                let top = max(list.frame.minY, app.navigationBars.firstMatch.frame.maxY)
                let bottom = min(list.frame.maxY, footer.exists ? footer.frame.minY : app.frame.maxY - 100)
                XCTAssertGreaterThan(bottom - top, 60, "Compact controls must leave a usable browsing viewport")
                let down = like.exists && like.frame.maxY < top
                let x = list.frame.midX
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: top + (bottom - top) * (down ? 0.3 : 0.75)))
                let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: top + (bottom - top) * (down ? 0.75 : 0.3)))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            XCTAssertTrue(like.isHittable); XCTAssertTrue(more.isHittable)
            XCTAssertGreaterThanOrEqual(like.frame.width, 44); XCTAssertGreaterThanOrEqual(more.frame.width, 44)
            XCTAssertGreaterThanOrEqual(more.frame.minX - like.frame.maxX, 7.5)
            XCTAssertTrue(app.buttons["Popularity: 3 of 3. View sources"].exists)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Readable current song with three coins — \(category)"; shot.lifetime = .keepAlways; add(shot)
            like.tap()
            XCTAssertTrue(app.buttons["Remove from Liked songs: Tom and Jerry"].waitForExistence(timeout: 10))
            XCTAssertEqual(current.value as? String, "Now playing", "Liking must not interrupt playback")
            app.terminate()
        }
    }
    @MainActor func testAccountDeletionRequiresConfirmationAndPassword() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let settings = app.buttons["Settings"].firstMatch
        let signedIn = settings.waitForExistence(timeout: 10)
        if !signedIn { print("Account deletion sign-in failure hierarchy:\n" + app.debugDescription) }
        XCTAssertTrue(signedIn)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let entry = app.descendants(matching: .any)["deleteAccountSettings"].firstMatch
        // SwiftUI can report off-screen Form rows as hittable on iPad.
        // Require the entire row to be visible before tapping it.
        for _ in 0..<8 {
            if entry.exists && entry.isHittable && app.frame.insetBy(dx: 0, dy: 90).contains(entry.frame) { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(entry.exists && entry.isHittable)
        XCTAssertTrue(app.frame.insetBy(dx: 0, dy: 90).contains(entry.frame))
        entry.tap()
        XCTAssertTrue(app.navigationBars["Delete account"].waitForExistence(timeout: 10))
        let password = app.secureTextFields["deletionPassword"]
        for _ in 0..<5 { if password.exists && password.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(password.exists); password.tap(); password.typeText("wrong")
        let submit = app.buttons["requestAccountDeletion"]
        for _ in 0..<4 { if submit.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
        submit.tap()
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Delete account"].exists)
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
        for _ in 0..<6 {
            if submit.exists && submit.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(submit.exists && submit.isHittable)
        submit.tap(); app.buttons["Permanently delete account"].tap()
        let deletionError = app.staticTexts["deletionError"]
        for _ in 0..<6 {
            if deletionError.waitForExistence(timeout: 1) && deletionError.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(deletionError.exists && deletionError.isHittable)
        for _ in 0..<4 { if password.isHittable { break }; app.collectionViews.firstMatch.swipeDown() }
        password.tap(); password.typeText("fixture")
        for _ in 0..<4 { if submit.isHittable { break }; app.collectionViews.firstMatch.swipeUp() }
        submit.tap(); app.buttons["Permanently delete account"].tap()
        XCTAssertTrue(app.alerts["Account deleted"].waitForExistence(timeout: 10))
        app.alerts["Account deleted"].buttons["OK"].tap()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
    }
    @MainActor func testHomeRecoversBriefFailureAndPlayerCanRetrySavedSongs() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchEnvironment["ARRIFY_UI_READ_RECOVERY"] = "1"
        app.launchEnvironment["ARRIFY_UI_MANUAL_READ_RETRY"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["recentlyPlayedAll"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["retryHomeRefresh"].exists)
        app.buttons["expandPlayer"].tap()
        let retry = app.buttons["retrySavedSongsRefresh"]
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Saved songs couldn’t be refreshed. Pull to retry."].exists)
        retry.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.sliders["Playback position"].exists)
    }
    @MainActor func testHomePullRefreshRecoversSavedSongsWithoutVisitingLikedSongs() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchEnvironment["ARRIFY_UI_READ_RECOVERY"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 15))
        app.buttons["expandPlayer"].tap()
        XCTAssertTrue(app.buttons["retrySavedSongsRefresh"].waitForExistence(timeout: 15))
        app.buttons["Close player"].tap()
        let home = app.scrollViews["homeContent"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let recent = app.buttons["homeRecentTrack-1"]
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        let beforePull = recent.label
        XCTAssertFalse(app.descendants(matching:.any)["homePullRefresh"].exists,"Player dismissal must not leave a layout-triggered spinner")
        // Start above the horizontal rails and pull beyond the native refresh threshold.
        // ScrollView's accessibility frame extends under the status bar. Anchor
        // the touch to visible content so this tests Home instead of system chrome.
        let heading = app.staticTexts["On the record"]
        XCTAssertTrue(heading.isHittable)
        let start = heading.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: 300))
        start.press(forDuration: 0.1, thenDragTo: end)
        expectation(for: NSPredicate(format: "label != %@", beforePull), evaluatedWith: recent)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.descendants(matching:.any)["homePullRefresh"].waitForNonExistence(timeout:10),"Completed refresh must clear its indicator")
        XCTAssertTrue(app.buttons["recentlyPlayedAll"].exists)
        app.buttons["expandPlayer"].tap()
        XCTAssertFalse(app.buttons["retrySavedSongsRefresh"].exists)
        XCTAssertFalse(app.staticTexts["Saved songs couldn’t be refreshed."].exists)
    }
    @MainActor func testHomeScrollPositionSurvivesFullScreenPlayerDismissal() {
        let app = XCUIApplication()
        // Larger text gives Home real overflow even on a 13-inch iPad.
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchEnvironment["ARRIFY_UI_PERSONAL_PLAYLIST"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let title = app.staticTexts["On the record"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let takeover = app.buttons["Play here"]
        XCTAssertTrue(takeover.waitForExistence(timeout: 10))
        let playlist = app.otherElements["collectionCard-playlists-1"]
        let initialTitleY = title.frame.minY
        // Move well away from the top and keep a visible card as a position
        // anchor. Drag inside content, avoiding the sidebar and player footer.
        for _ in 0..<12 {
            if (!title.exists || title.frame.minY < initialTitleY - 100) && playlist.isHittable && playlist.frame.maxY < takeover.frame.minY { break }
            let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0))
            let start = origin.withOffset(CGVector(dx: 0, dy: takeover.frame.minY - 40))
            let end = origin.withOffset(CGVector(dx: 0, dy: max(180, takeover.frame.minY - 340)))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        // Lazy content may remove the heading's accessibility node after it
        // scrolls offscreen. Keep verifying the visible playlist anchor below.
        XCTAssertTrue(!title.exists || title.frame.minY < initialTitleY - 100, "Home must be scrolled before opening the player")
        XCTAssertTrue(playlist.isHittable)
        let scrolledY = playlist.frame.minY
        for _ in 0..<2 {
            app.buttons["expandPlayer"].tap()
            let close = app.buttons["Close player"]
            XCTAssertTrue(close.waitForExistence(timeout: 10))
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 10))
            expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: playlist)
            waitForExpectations(timeout: 10)
            XCTAssertTrue(!title.exists || title.frame.minY < initialTitleY - 100, "Minimizing the player must not reset Home to the top")
            XCTAssertEqual(playlist.frame.minY, scrolledY, accuracy: 3,
                           "Home must retain its exact browsing position after player dismissal")
            XCTAssertFalse(app.descendants(matching:.any)["homePullRefresh"].exists,"Returning to Home must not create a refresh without a pull")
        }
    }
    @MainActor func testHomeRecentSongsAndFullScreenSongActions() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let recent = app.buttons["Play recently played song Just Like a Pill by P!nk"]
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Playlists"].exists)
        XCTAssertFalse(app.staticTexts["Set the mood"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["homePlaylistsAll"].exists)
        recent.tap()
        XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 10)); app.buttons["expandPlayer"].tap()
        XCTAssertTrue(app.buttons["More options for Just Like a Pill"].waitForExistence(timeout: 10))
        app.buttons["serverConnection"].tap()
        XCTAssertTrue(app.navigationBars["Server connection"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["connectionStatus"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["connectionRoute"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["connectionAddress"].exists)
        XCTAssertFalse(app.buttons["Copy address"].exists)
        let connectionShot = XCTAttachment(screenshot: app.screenshot())
        connectionShot.name = "Server connection details"; connectionShot.lifetime = .keepAlways; add(connectionShot)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["More options for Just Like a Pill"].isHittable)
        app.buttons["More options for Just Like a Pill"].tap()
        for title in ["Add to Liked songs", "Add to playlist", "Add to queue", "Go to song radio", "Go to artist radio", "Go to artist", "Go to album", "Go to queue", "Browse original album"] {
            XCTAssertTrue(app.buttons[title].exists, title)
        }
        let likeAction = app.buttons.matching(NSPredicate(format: "label == %@", "Add to Liked songs")).firstMatch
        XCTAssertTrue(likeAction.isHittable)
        XCTAssertFalse(likeAction.waitForNonExistence(timeout: 12), "Menu must stay presented across refreshes")
        likeAction.press(forDuration: 0.15)
        XCTAssertTrue(likeAction.waitForNonExistence(timeout: 5), "The song action must dismiss its menu")
        XCTAssertTrue(app.buttons["Remove from Liked songs: Just Like a Pill"].waitForExistence(timeout: 5))
    }
    @MainActor func testEmptyPlayerAndSingleTapAlbumActions() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Browse music"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Choose something to play"].exists)
        let emptyShot = XCTAttachment(screenshot: app.screenshot()); emptyShot.name = "Empty player footer"; emptyShot.lifetime = .keepAlways; add(emptyShot)
        XCTAssertFalse(app.buttons["expandPlayer"].exists)
        app.buttons["Browse music"].tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        app.buttons["Home"].firstMatch.tap()
        let recent = app.buttons["Play recently played song Just Like a Pill by P!nk"]
        XCTAssertTrue(recent.waitForExistence(timeout: 10)); recent.tap()
        XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 10)); app.buttons["expandPlayer"].tap()
        for _ in 0..<2 {
            app.buttons["More options for Just Like a Pill"].tap()
            let album = app.buttons["Go to album"]
            XCTAssertTrue(album.waitForExistence(timeout: 5)); album.tap()
            XCTAssertTrue(app.navigationBars["M!ssundaztood"].waitForExistence(timeout: 10))
            assertFullWindowOnPad(app, title: "M!ssundaztood")
            app.buttons["Done"].tap()
            XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 5))
        }
        app.buttons["More options for Just Like a Pill"].tap()
        let original = app.buttons["Browse original album"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        if !original.isHittable { app.swipeUp() }
        XCTAssertTrue(original.isHittable)
        let originalFrame = original.frame
        XCTAssertFalse(original.waitForNonExistence(timeout: 12), "Open menu must survive background refreshes")
        XCTAssertTrue(original.isHittable, "Refresh must not reset the menu scroll position")
        XCTAssertEqual(original.frame.midY, originalFrame.midY, accuracy: 3)
        original.tap()
        XCTAssertTrue(app.navigationBars["Original album"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].waitForExistence(timeout: 10))
        assertFullWindowOnPad(app, title: "Original album")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Original album from one tap"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 5)); app.buttons["Close player"].tap()
        app.buttons["Songs"].firstMatch.tap()
        let menu = app.buttons["More options for Just Like a Pill"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        for (action, title) in [("Go to artist", "P!nk"), ("Go to album", "M!ssundaztood")] {
            menu.tap(); app.buttons[action].tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            assertFullWindowOnPad(app, title: title)
            app.buttons["Done"].tap()
            XCTAssertTrue(menu.waitForExistence(timeout: 5), "Done must return to the original song list")
        }
    }
    @MainActor private func assertFullWindowOnPad(_ app: XCUIApplication, title: String) {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let bar = app.navigationBars[title]
        XCTAssertEqual(bar.frame.width, app.frame.width, accuracy: 4, "Music destination must fill the iPad window")
        XCTAssertLessThan(bar.frame.minY - app.frame.minY, 100)
        XCTAssertTrue(app.buttons["Done"].isHittable)
    }

    @MainActor func testSearchPopularityAndSongOptions() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Songs"].firstMatch.tap()
        let popularity = app.buttons["Popularity: 2 of 3. View sources"]
        XCTAssertTrue(popularity.waitForExistence(timeout: 10))
        popularity.tap()
        XCTAssertTrue(app.descendants(matching: .any)["Fixture chart"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        app.buttons["More options for Just Like a Pill"].tap()
        for title in ["Add to Liked songs", "Add to playlist", "Add to queue", "Go to song radio", "Go to artist radio", "Go to artist", "Go to album", "Go to queue", "Browse original album"] {
            XCTAssertTrue(app.buttons[title].exists, title)
        }
        let likeAction = app.buttons.matching(NSPredicate(format: "label == %@", "Add to Liked songs")).firstMatch
        XCTAssertTrue(likeAction.isHittable)
        XCTAssertFalse(likeAction.waitForNonExistence(timeout: 12), "Menu must stay presented across refreshes")
        likeAction.press(forDuration: 0.15)
        XCTAssertTrue(likeAction.waitForNonExistence(timeout: 5), "The song action must dismiss its menu")
        XCTAssertTrue(app.buttons["Remove from Liked songs: Just Like a Pill"].waitForExistence(timeout: 5))
    }
    @MainActor func testTabletNewSearchLeavesPreviousDetail() throws {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let search = app.textFields["tabletSearch"]
        guard search.waitForExistence(timeout: 5) else { throw XCTSkip("iPad search navigation regression") }
        search.tap(); search.typeText("pink")
        app.segmentedControls.buttons["Albums"].tap()
        XCTAssertEqual(search.value as? String, "pink", "Changing scope preserves the query")
        XCTAssertFalse(app.textFields["librarySearch"].exists)
        // EntryRow is exposed as a navigation link; use its album text.
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].firstMatch.waitForExistence(timeout: 10))
        app.staticTexts["M!ssundaztood"].firstMatch.tap()
        XCTAssertTrue(app.buttons["playCollection"].waitForExistence(timeout: 10))
        search.tap(); search.typeText("missing")
        XCTAssertTrue(app.staticTexts["No matching albums"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["playCollection"].exists)
    }
    @MainActor func testSignInIsAccessibleAndDoesNotAutoplay() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["serverAddress"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["username"].exists)
        XCTAssertTrue(app.secureTextFields["password"].exists)
        XCTAssertFalse(app.buttons["signIn"].isEnabled)
        XCTAssertFalse(app.buttons["Pause"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Arrify sign-in"; attachment.lifetime = .keepAlways
        add(attachment)
    }
    @MainActor func testSignInBrowseSearchAndSignOut() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        let username = app.textFields["username"]
        XCTAssertTrue(username.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["privacyPolicy"].firstMatch.exists)
        username.tap(); username.typeText("listener")
        let password = app.secureTextFields["password"]
        password.tap(); password.typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["On the record"].waitForExistence(timeout: 5))
        let homeShot = XCTAttachment(screenshot: app.screenshot()); homeShot.name = "Artwork-led Home"; homeShot.lifetime = .keepAlways; add(homeShot)
        XCTAssertFalse(app.buttons["refreshLibrary"].exists)
        app.scrollViews.firstMatch.swipeDown()
        XCTAssertFalse(app.staticTexts["Library updated"].exists)
        app.buttons["Songs"].tap()
        XCTAssertTrue(app.buttons["Play Just Like a Pill by P!nk"].waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Arrify library"; attachment.lifetime = .keepAlways; add(attachment)
        let tabletSearch = app.textFields["tabletSearch"]
        let search = tabletSearch.exists ? tabletSearch : app.searchFields.firstMatch
        if !search.waitForExistence(timeout: 5) {
            app.buttons["Search"].firstMatch.tap()
        }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap(); search.typeText("missing")
        XCTAssertTrue(app.staticTexts["No matching songs"].waitForExistence(timeout: 10))
        if tabletSearch.exists {
            search.typeText("\n")
        } else {
            let closeSearch = app.buttons["Close"].exists ? app.buttons["Close"] : app.buttons["Cancel"]
            closeSearch.tap()
        }
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["privacyPolicy"].firstMatch.exists)
        let signOut = app.buttons["Sign out"]
        for _ in 0..<5 {
            if signOut.exists && signOut.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        XCTAssertTrue(signOut.isHittable)
        signOut.tap()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 5))
    }
}

extension LaunchTests {
    @MainActor func testAlbumsChannelsAndMoodNavigation() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Albums"].waitForExistence(timeout: 10))
        app.buttons["Albums"].tap()
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].waitForExistence(timeout: 10))
        app.staticTexts["M!ssundaztood"].firstMatch.tap()
        XCTAssertTrue(app.buttons["playCollection"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["shuffleCollection"].exists)
        let primary = app.buttons["playCollection"]
        primary.tap()
        XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pause"), object: primary)], timeout: 10) == .completed)
        primary.tap()
        XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Play"), object: primary)], timeout: 10) == .completed)
        let album = XCTAttachment(screenshot: app.screenshot()); album.name = "Album detail"; album.lifetime = .keepAlways; add(album)
        app.buttons["Channels"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Play 80s on 8"].waitForExistence(timeout: 10))
        let channels = XCTAttachment(screenshot: app.screenshot()); channels.name = "Channels"; channels.lifetime = .keepAlways; add(channels)
        app.buttons["Library"].firstMatch.tap()
        app.buttons["Moods"].firstMatch.tap()
        XCTAssertTrue(app.buttons["mood-feel-good"].waitForExistence(timeout: 10))
        app.buttons["mood-feel-good"].tap()
        XCTAssertTrue(app.buttons["Play Feel Good Favorites"].waitForExistence(timeout: 10))
        let mood = XCTAttachment(screenshot: app.screenshot()); mood.name = "Mood playlists"; mood.lifetime = .keepAlways; add(mood)
    }
}

extension LaunchTests {
    @MainActor func testLastChannelClearsMiniPlayerAndRepeatControls() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].waitForExistence(timeout: 10))
        app.buttons["Songs"].tap()
        let play = app.buttons["Play Just Like a Pill by P!nk"]
        XCTAssertTrue(play.waitForExistence(timeout: 10)); play.tap()
        let nowPlaying = app.buttons["expandPlayer"]
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Channels"].firstMatch.tap()
        let last = app.buttons["Play Station 12"]
        for _ in 0..<10 {
            if last.exists && last.isHittable && last.frame.maxY < nowPlaying.frame.minY { break }
            app.scrollViews.containing(.button, identifier: "Play Station 12").firstMatch.swipeUp()
        }
        XCTAssertTrue(last.isHittable)
        XCTAssertLessThan(last.frame.maxY, nowPlaying.frame.minY)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Last channel above player"; shot.lifetime = .keepAlways; add(shot)
        nowPlaying.tap()
        let close = app.buttons["Close player"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertLessThan(close.frame.minY, app.frame.height * 0.15, "Expanded player must occupy the full screen")
        let repeatButton = app.buttons["Repeat"]
        XCTAssertTrue(repeatButton.waitForExistence(timeout: 10), app.debugDescription)
        if !repeatButton.isHittable { app.scrollViews.firstMatch.swipeUp() }
        let shuffleButton = app.buttons["Shuffle upcoming songs"]
        XCTAssertTrue(shuffleButton.exists)
        XCTAssertEqual(shuffleButton.value as? String, "off")
        shuffleButton.tap()
        expectation(for: NSPredicate(format: "value == 'on'"), evaluatedWith: shuffleButton)
        waitForExpectations(timeout: 5)
        shuffleButton.tap()
        expectation(for: NSPredicate(format: "value == 'off'"), evaluatedWith: shuffleButton)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(repeatButton.value as? String, "off")
        repeatButton.tap()
        expectation(for: NSPredicate(format: "value == 'all'"), evaluatedWith: repeatButton)
        waitForExpectations(timeout: 5)
        XCTAssertLessThan(app.buttons["upNext"].frame.maxY, app.frame.maxY - 12, "Footer must fit above the home indicator")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let outputDescription = app.staticTexts["playerOutputDescription"].firstMatch
            XCTAssertTrue(outputDescription.exists)
            let bottomGap = app.frame.maxY - outputDescription.frame.maxY
            XCTAssertGreaterThan(bottomGap, 16, "Keep output controls clear of the bottom safe area")
            XCTAssertLessThan(bottomGap, 100, "Avoid a large unused strip beneath the iPad player controls")
        }
        let playerShot = XCTAttachment(screenshot: app.screenshot()); playerShot.name = "Redesigned player"; playerShot.lifetime = .keepAlways; add(playerShot)
        app.buttons["upNext"].tap()
        XCTAssertTrue(app.staticTexts["Family Portrait"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["artworkDisplayButton"].exists)
        app.buttons["Show artwork"].tap()
        XCTAssertTrue(app.buttons["Close artwork"].waitForExistence(timeout: 5))
        app.buttons["Close artwork"].tap()
    }
}

extension LaunchTests {
    @MainActor func testLikedSongsCanBeSavedAndRemoved() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].waitForExistence(timeout: 10)); app.buttons["Songs"].tap()
        let addSong = app.buttons["Add to Liked songs: Just Like a Pill"]
        XCTAssertTrue(addSong.waitForExistence(timeout: 10)); addSong.tap()
        XCTAssertTrue(app.buttons["Remove from Liked songs: Just Like a Pill"].waitForExistence(timeout: 5))
        app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Liked songs"].firstMatch.waitForExistence(timeout: 5)); app.buttons["Liked songs"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Play Just Like a Pill by P!nk"].waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Liked songs"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Remove from Liked songs: Just Like a Pill"].tap()
        XCTAssertTrue(app.buttons["Add to Liked songs: Just Like a Pill"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Play Just Like a Pill by P!nk"].exists, "Unliking should retain the row until refresh")
        app.buttons["Add to Liked songs: Just Like a Pill"].tap()
        XCTAssertTrue(app.buttons["Remove from Liked songs: Just Like a Pill"].waitForExistence(timeout: 5))
    }
}

extension LaunchTests {
    @MainActor func testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_VOLUME_LAYOUT"] = "1"
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        guard app.textFields["tabletSearch"].waitForExistence(timeout: 5) else { throw XCTSkip("iPad layout only") }
        app.buttons["Songs"].firstMatch.tap()
        let play = app.buttons["Play Just Like a Pill by P!nk"]
        XCTAssertTrue(play.waitForExistence(timeout: 10)); play.tap()
        let slider = app.sliders["nativeVolumeLayoutFixture"]
        let previous = app.buttons["Previous song"]
        @MainActor func assertVisibleAlignment(_ name: String) {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                slider.exists && previous.exists && (slider.value as? String) == "Late native layout" &&
                slider.frame.height > 0 && previous.frame.height > 0 &&
                app.frame.contains(slider.frame) && app.frame.contains(previous.frame) &&
                abs(slider.frame.midY - previous.frame.midY) <= 1
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed)
            XCTAssertTrue(previous.waitForExistence(timeout: 5))
            XCTAssertEqual(slider.frame.midY, previous.frame.midY, accuracy: 1,
                           "Check the visible UIKit slider, not its always-centered 44-point wrapper")
            // Capture the complete screen: app-element cropping can combine
            // landscape AX bounds with a panel-native buffer and lose controls.
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
        }
        assertVisibleAlignment("iPad late native volume alignment portrait")
        app.buttons["Channels"].firstMatch.tap()
        assertVisibleAlignment("iPad late native volume alignment Channels")
        XCUIDevice.shared.orientation = .landscapeLeft
        assertVisibleAlignment("iPad late native volume alignment landscape")
        XCUIDevice.shared.orientation = .portrait
        assertVisibleAlignment("iPad late native volume alignment restored portrait")
    }

    @MainActor func testTabletSearchKeepsHeaderAndPlayerVisible() throws {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        guard app.textFields["tabletSearch"].waitForExistence(timeout: 5) else { throw XCTSkip("iPad layout only") }
        XCTAssertTrue(app.staticTexts["Another spin"].exists)
        XCTAssertFalse(app.staticTexts["Made for listening"].exists)
        app.buttons["Songs"].firstMatch.tap()
        let play = app.buttons["Play Just Like a Pill by P!nk"]
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        XCTAssertEqual(app.searchFields.count, 0, "iPad uses one persistent header search, not a second navigation-bar field")
        XCTAssertFalse(app.textFields["librarySearch"].exists, "Section search must reuse the header")
        XCTAssertTrue(app.segmentedControls.buttons["Songs"].isSelected)
        play.tap()
        let player = app.otherElements["tabletPlayer"]
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        let volumeShot = XCTAttachment(screenshot: app.screenshot())
        volumeShot.name = "iPad mini-player volume alignment"
        volumeShot.lifetime = .keepAlways
        add(volumeShot)
        let search = app.textFields["tabletSearch"]
        search.tap(); search.typeText("pink")
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(app.buttons["Home"].firstMatch.isHittable)
        XCTAssertTrue(app.buttons["Previous song"].isHittable, "Keyboard must not replace the tablet player with phone controls")
        XCTAssertLessThan(search.frame.maxY, app.keyboards.firstMatch.frame.minY)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "iPad stable search with keyboard"; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor func testCreatePlaylist() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 10)); app.buttons["Library"].firstMatch.tap()
        app.buttons["Playlists"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Driving favourites"].waitForExistence(timeout: 5), "Curated playlists remain available outside Home")
        app.buttons["Create playlist"].firstMatch.tap()
        XCTAssertTrue(app.textFields["playlistName"].waitForExistence(timeout: 5))
        app.textFields["playlistName"].tap(); app.textFields["playlistName"].typeText("Evening mix")
        app.buttons["savePlaylist"].tap()
        XCTAssertTrue(app.staticTexts["Evening mix"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Done"].exists)
    }
}


extension LaunchTests {
    @MainActor private func openLargeMusicFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_LARGE_LISTS"] = "1"
        app.launchEnvironment["ARRIFY_UI_PERSONAL_PLAYLIST"] = "1"
        app.launchEnvironment["ARRIFY_UI_ROW_PLAYBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 30))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 20))
        return app
    }
    @MainActor func testLargePlaylistKeepsOccurrencesAndPositionAfterImportAndPlayerDismissal() {
        executionTimeAllowance = 600
        let app = openLargeMusicFixture()
        app.buttons["Library"].firstMatch.tap()
        let playlist = app.buttons["libraryPersonal-1"]
        for _ in 0..<12 {
            if playlist.exists && playlist.isHittable { break }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.7,dy: 0.7)).press(forDuration: 0.05,thenDragTo:app.coordinate(withNormalizedOffset:CGVector(dx:0.7,dy:0.3)))
        }
        XCTAssertTrue(playlist.isHittable); playlist.tap()
        XCTAssertTrue(app.buttons["playCollection"].waitForExistence(timeout: 15))
        let list = app.collectionViews.firstMatch
        let last = app.buttons["songRow-180"]
        let lastOptions = app.buttons["More options for Final playlist song"]
        // Xcode can fail to calculate an activation point for a recycled
        // SwiftUI song button while the final page settles. Verify the whole
        // row's visible bounds and its native menu target instead; this test
        // must not select another song just to inspect the retained position.
        @MainActor func finalRowIsVisible() -> Bool {
            guard last.exists, lastOptions.exists else { return false }
            let viewport = list.frame.insetBy(dx: 0, dy: 8)
            return !last.frame.isEmpty && viewport.contains(last.frame)
                && viewport.contains(lastOptions.frame)
        }
        for _ in 0..<55 {
            if finalRowIsVisible() { break }
            list.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(finalRowIsVisible(), "A revision change during a large repeated-song playlist must not restart pagination")
        XCTAssertTrue(lastOptions.isHittable, "The final playlist row must expose its native actions")
        let before = last.frame.minY
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Final repeated-playlist row remains visible and interactive"
        shot.lifetime = .keepAlways; add(shot)
        let deadline = Date().timeIntervalSince1970 + 31
        let elapsed = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in Date().timeIntervalSince1970 >= deadline },object:nil)
        let expand = app.buttons["expandPlayer"]
        XCTAssertTrue(expand.waitForExistence(timeout: 10)); expand.coordinate(withNormalizedOffset:CGVector(dx:0.95,dy:0.85)).tap()
        XCTAssertTrue(app.buttons["Close player"].waitForExistence(timeout: 10))
        XCTAssertEqual(XCTWaiter.wait(for:[elapsed], timeout:35), .completed)
        app.buttons["Close player"].tap()
        XCTAssertTrue(finalRowIsVisible(), "Returning after thirty seconds must retain the large playlist window")
        XCTAssertTrue(lastOptions.isHittable, "Returning from the player must retain the final row's native actions")
        XCTAssertEqual(last.frame.minY,before,accuracy:3)
    }
    @MainActor func testBrowseCategoryLoadsFurtherPagesOnlyWhenScrolledIntoView() {
        executionTimeAllowance = 600
        let app = openLargeMusicFixture()
        app.buttons["Library"].firstMatch.tap()
        app.buttons["Browse"].firstMatch.tap()
        for _ in 0..<8 {
            if app.staticTexts["Pop"].firstMatch.exists && app.staticTexts["Pop"].firstMatch.isHittable { break }
            app.swipeUp()
        }
        app.staticTexts["Pop"].firstMatch.tap()
        let first = app.buttons["songRow-1"], last = app.buttons["songRow-60"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertFalse(last.exists, "An offscreen footer must not drain every category page")
        XCTAssertFalse(app.buttons["Load more"].exists)
        for _ in 0..<30 {
            if last.exists && last.isHittable { break }
            app.collectionViews.firstMatch.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(last.isHittable)
        XCTAssertFalse(app.buttons["Retry"].exists)
    }
    @MainActor func testLargeQueueLoadsEveryOccurrenceAtVisiblePageBoundaries() {
        executionTimeAllowance = 600
        // The blank center and the accessibility-selected point must each
        // select the intended occurrence, independently in a fresh session.
        for kind in ["center", "accessibility"] {
            let app = openLargeMusicFixture()
            let expand = app.buttons["expandPlayer"]
            XCTAssertTrue(expand.waitForExistence(timeout: 15)); expand.coordinate(withNormalizedOffset:CGVector(dx:0.95,dy:0.85)).tap()
            XCTAssertTrue(app.buttons["upNext"].waitForExistence(timeout: 10)); app.buttons["upNext"].tap()
            let first = app.buttons["queueEntry-0"], last = app.buttons["queueEntry-249"]
            XCTAssertTrue(first.waitForExistence(timeout: 15))
            XCTAssertFalse(last.exists, "Opening the queue must not drain its remaining pages")
            let list = app.collectionViews.firstMatch
            for _ in 0..<60 {
                if let snapshot = try? app.snapshot(), visibleRowObservation("queueEntry-249", in: snapshot, clearingFooter: true).frames?.fullyVisible == true { break }
                list.swipeUp(velocity: .fast)
            }
            XCTAssertTrue(waitForVisibleRowToSettle("queueEntry-249", in: app, clearingFooter: true), "The final queue occurrence must settle fully inside the list and window")
            guard let snapshot = try? app.snapshot(),
                  let frames = visibleRowObservation("queueEntry-249", in:snapshot, clearingFooter: true).frames else { XCTFail("Missing footer-clear queue geometry"); return }
            let row = frames.row
            let center = CGPoint(x:row.midX,y:row.midY)
            let before = XCTAttachment(screenshot:app.screenshot()); before.name = "Queue interaction before — " + kind; before.lifetime = .keepAlways; add(before)
            XCTAssertTrue(last.isHittable, "Repeated songs must retain distinct queue occurrences across pages")
            func selected(_ timeout: TimeInterval) -> Bool {
                let result = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
                    let current = app.descendants(matching:.any).matching(identifier:"queueCurrentTrack").firstMatch
                    return current.exists && current.label.contains("Queue occurrence 250") &&
                        app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","queueEntry-")).count == 0
                },object:nil)
                return XCTWaiter.wait(for:[result],timeout:timeout) == .completed
            }
            guard let live = try? app.snapshot(),
                  let liveFrames = visibleRowObservation("queueEntry-249", in:live, clearingFooter:true).frames,
                  liveFrames.fullyVisible, liveFrames == frames else {
                XCTFail("Queue row/footer pose changed before touch"); app.terminate(); return
            }
            if kind == "center" {
                app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:center.x,dy:center.y)).tap()
            } else {
                last.tap()
            }
            let didSelect = selected(15)
            let result = "QUEUE_INTERACTION kind=\(kind) center=(\(center.x),\(center.y)) selected=\(didSelect)"
            print(result)
            let receipt = XCTAttachment(string:result); receipt.name = "Queue interaction receipt — " + kind; receipt.lifetime = .keepAlways; add(receipt)
            let after = XCTAttachment(screenshot:app.screenshot()); after.name = "Queue interaction after — " + kind; after.lifetime = .keepAlways; add(after)
            XCTAssertTrue(didSelect,"A real \(kind) touch must select occurrence250 and consume the queue through index249")
            XCTAssertFalse(app.buttons["Retry"].exists)
            app.terminate()
        }
    }

    @MainActor private func openTakeoverFooterFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchEnvironment["ARRIFY_UI_PERSONAL_PLAYLIST"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let takeover = app.buttons["Play here"]
        XCTAssertTrue(takeover.waitForExistence(timeout: 10))
        return app
    }

    @MainActor private func checkTakeoverBottom(_ element: XCUIElement, _ name: String, in app: XCUIApplication) {
        let takeover = app.buttons["Play here"]
        for _ in 0..<12 {
            if element.exists && element.isHittable && element.frame.maxY < takeover.frame.minY { break }
            // Start inside content, not over the persistent footer or iPad sidebar.
            let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0))
            let start = top.withOffset(CGVector(dx: 0, dy: takeover.frame.minY - 40))
            let end = top.withOffset(CGVector(dx: 0, dy: max(180, takeover.frame.minY - 340)))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(element.exists, name)
        XCTAssertTrue(element.isHittable, name)
        XCTAssertLessThan(element.frame.maxY, takeover.frame.minY, name)
        XCTAssertTrue(takeover.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Takeover footer — " + name; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testTakeoverFooterClearsLibraryAlbumAndChannelDestinations() {
        let app = openTakeoverFooterFixture()
        checkTakeoverBottom(app.otherElements["collectionCard-playlists-1"], "Home personal playlist", in: app)
        app.buttons["Library"].firstMatch.tap()
        let playlist = app.buttons["libraryPersonal-1"]
        checkTakeoverBottom(playlist, "Library final playlist", in: app)
        playlist.tap()
        let lastSong = app.buttons["Play Try by P!nk"]
        XCTAssertTrue(app.buttons["playCollection"].waitForExistence(timeout: 10))
        checkTakeoverBottom(lastSong, "Playlist detail final song", in: app)
        app.buttons["Home"].firstMatch.tap()
        if !app.textFields["tabletSearch"].exists {
            for _ in 0..<8 where !app.buttons["Albums"].firstMatch.isHittable { app.swipeDown() }
        }
        app.buttons["Albums"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].firstMatch.waitForExistence(timeout: 10))
        app.staticTexts["M!ssundaztood"].firstMatch.tap()
        XCTAssertTrue(app.buttons["playCollection"].waitForExistence(timeout: 10))
        checkTakeoverBottom(lastSong, "Album detail final song", in: app)
        app.buttons["Channels"].firstMatch.tap()
        checkTakeoverBottom(app.buttons["Play Station 12"], "Channels final station", in: app)
    }

    @MainActor func testTakeoverFooterClearsSearchKeyboardAndSettingsDestinations() {
        let app = openTakeoverFooterFixture()
        let takeover = app.buttons["Play here"]
        let lastSong = app.buttons["Play Try by P!nk"]
        app.buttons["Channels"].firstMatch.tap()
        checkTakeoverBottom(app.buttons["Play Station 12"], "Channels final station", in: app)
        let tabletSearch = app.textFields["tabletSearch"]
        if tabletSearch.exists {
            tabletSearch.tap(); tabletSearch.typeText("pink")
        } else {
            app.buttons["Search"].firstMatch.tap()
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap(); search.typeText("pink")
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        if tabletSearch.exists {
            XCTAssertTrue(takeover.isHittable)
            XCTAssertLessThan(takeover.frame.maxY, app.keyboards.firstMatch.frame.minY)
        } else {
            XCTAssertTrue(app.buttons["expandPlayer"].waitForNonExistence(timeout: 5))
            XCTAssertFalse(takeover.exists, "Phone Search keeps the native keyboard input area clear")
        }
        let keyboardShot = XCTAttachment(screenshot: app.screenshot())
        keyboardShot.name = "Takeover footer — Search keyboard"; keyboardShot.lifetime = .keepAlways; add(keyboardShot)
        if tabletSearch.exists { tabletSearch.typeText("\n") }
        else { app.searchFields.firstMatch.typeText("\n") }
        XCTAssertTrue(takeover.waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Songs"].tap()
        XCTAssertTrue(lastSong.waitForExistence(timeout: 10))
        checkTakeoverBottom(lastSong, "Search final result", in: app)
        if !tabletSearch.exists {
            app.buttons["Close"].tap()
            // Closing input leaves iOS's search-role tab bar collapsed.
            let collapsed = app.tabBars.buttons["Channels"]
            if !app.buttons["Settings"].firstMatch.exists && collapsed.exists { collapsed.tap() }
        }
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Settings"].firstMatch.tap()
        checkTakeoverBottom(app.staticTexts["settingsBuildVersion"], "Settings final row", in: app)
    }

    @MainActor func testSettingsClearsPlaybackFooterWithLargeText() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let takeover = app.buttons["Play here"]
        XCTAssertTrue(takeover.waitForExistence(timeout: 10))
        app.buttons["Settings"].firstMatch.tap()
        let version = app.staticTexts["settingsBuildVersion"]
        for _ in 0..<10 {
            if version.exists && version.frame.maxY < takeover.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(version.isHittable)
        XCTAssertLessThan(version.frame.maxY, takeover.frame.minY)
        XCTAssertTrue(app.buttons["Sign out"].isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Large-text Settings clears playback footer"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testRemotePlaybackOffersTakeoverFromBrowsing() {
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let takeover = app.buttons["Play here"]
        XCTAssertTrue(takeover.waitForExistence(timeout: 10))
        XCTAssertTrue(takeover.isHittable)
        XCTAssertFalse(app.otherElements["localVolumeControl"].exists)
        if app.textFields["tabletSearch"].exists {
            XCTAssertGreaterThan(takeover.frame.minY, app.textFields["tabletSearch"].frame.maxY)
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Remote playback takeover available"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 10)); app.buttons["expandPlayer"].tap()
        let fullTakeover = app.buttons["fullScreenTakeOverPlayback"]
        XCTAssertTrue(fullTakeover.waitForExistence(timeout: 10))
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: fullTakeover)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed)
        let route = app.descendants(matching: .any)["playerAirPlay"].firstMatch
        XCTAssertTrue(route.exists); XCTAssertFalse(route.isEnabled)
        XCTAssertFalse(app.staticTexts["Adjust volume on the playing device"].exists)
        let fullShot = XCTAttachment(screenshot: app.screenshot()); fullShot.name = "Full-screen remote playback banner"; fullShot.lifetime = .keepAlways; add(fullShot)
        app.buttons["Close player"].tap()
        app.buttons["Settings"].firstMatch.tap()
        let version = app.staticTexts["settingsBuildVersion"]
        for _ in 0..<8 {
            if version.exists && version.frame.maxY < takeover.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(version.exists)
        XCTAssertTrue(version.isHittable)
        XCTAssertLessThan(version.frame.maxY, takeover.frame.minY, "The last Settings row must scroll above the entire playback footer")
        XCTAssertTrue(app.buttons["Sign out"].isHittable)
        let settingsShot = XCTAttachment(screenshot: app.screenshot())
        settingsShot.name = "Settings clears takeover banner"; settingsShot.lifetime = .keepAlways; add(settingsShot)
        takeover.tap()
        let disappeared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: takeover)
        XCTAssertEqual(XCTWaiter.wait(for: [disappeared], timeout: 10), .completed)
        // This fixture never supplies playable media. Takeover must succeed,
        // then preparation must time out with truthful, retryable controls.
        // Waiting for this state also avoids depending on simulator speed.
        let status = app.staticTexts["playbackStatusMessage"]
        XCTAssertTrue(status.waitForExistence(timeout: 35))
        XCTAssertEqual(status.label, "This song could not be prepared. Tap Retry or choose another song.")
        XCTAssertTrue(app.buttons["Play"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Pause"].firstMatch.exists)
        XCTAssertFalse(takeover.exists)
        if app.textFields["tabletSearch"].exists {
            XCTAssertTrue(app.buttons["retryPlayback"].isHittable)
            XCTAssertGreaterThan(status.frame.minY, app.textFields["tabletSearch"].frame.maxY)
        }
    }
}

extension LaunchTests {
    @MainActor func testSearchFirstFocusDuringLocalPlayback() {
        // Two search/keyboard round trips during real AVPlayer playback can
        // include several bounded 60-second XCTest animation-idle waits.
        // Keep each interaction's short deadline; allow the whole sequence to finish.
        executionTimeAllowance = 600
        checkSearchFirstFocus(remoteOwner: false)
    }

    @MainActor func testSearchFirstFocusWithRemotePlaybackAndTakeover() {
        checkSearchFirstFocus(remoteOwner: true)
    }

    @MainActor private func checkSearchFirstFocus(remoteOwner: Bool) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        if remoteOwner { app.launchEnvironment["ARRIFY_UI_REMOTE_OWNER"] = "1" }
        else { app.launchEnvironment["ARRIFY_UI_SEARCH_LOCAL_PLAYBACK"] = "1" }
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 10))
        let tabletSearch = app.textFields["tabletSearch"]
        let isTablet = tabletSearch.exists
        if remoteOwner {
            XCTAssertTrue(app.buttons["Play here"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 10))
        } else {
            app.buttons["Songs"].firstMatch.tap()
            let play = app.buttons["Play Just Like a Pill by P!nk"]
            XCTAssertTrue(play.waitForExistence(timeout: 10)); play.tap()
            // A finalized local WAV drives the real AVPlayer. The row's playing
            // state reflects AVPlayer playback, rather than just server play intent.
            expectation(for: NSPredicate(format: "value == %@", "Now playing"), evaluatedWith: play)
            waitForExpectations(timeout: 15)
            XCTAssertTrue(app.buttons["expandPlayer"].waitForExistence(timeout: 10))
            app.buttons["Home"].firstMatch.tap()
        }
        for attempt in 0..<2 {
            if !isTablet {
                let searchTab = app.buttons["Search"].firstMatch
                XCTAssertTrue(searchTab.waitForExistence(timeout: 5)); searchTab.tap()
            }
            let field = isTablet ? tabletSearch : app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap()
            // typeText may itself focus a field: establish keyboard presentation
            // before typing so it cannot conceal a failed initial focus transition.
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "One field tap must present the keyboard before any text input")
            if attempt > 0 { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4)) }
            field.typeText(attempt == 0 ? "pink" : "missing")
            app.segmentedControls.buttons["Songs"].tap()
            if attempt == 0 {
                XCTAssertTrue(app.buttons["Play Just Like a Pill by P!nk"].waitForExistence(timeout: 10))
            } else {
                XCTAssertTrue(app.staticTexts["No matching songs"].waitForExistence(timeout: 10))
            }
            if app.keyboards.firstMatch.exists { field.typeText("\n") }
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
            if !isTablet {
                let closeSearch = app.buttons["Close"].firstMatch
                XCTAssertTrue(closeSearch.waitForExistence(timeout: 5)); closeSearch.tap()
            }
            let home = app.buttons["Home"].firstMatch
            XCTAssertTrue(home.waitForExistence(timeout: 5)); home.tap()
            XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 5), "Search dismissal must leave navigation responsive")
            if remoteOwner {
                XCTAssertTrue(app.buttons["Play here"].waitForExistence(timeout: 5), "Search must not transfer playback ownership")
            }
        }
    }

    @MainActor func testLongTitlePlayerDismissalRestoresSearchResponsiveness() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"
        app.launchEnvironment["ARRIFY_UI_LONG_TITLE"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Songs"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Songs"].firstMatch.tap()
        let title = "A Very Long Song Title That Wraps Onto Two Lines in the Expanded Player During Keyboard Restoration"
        let play = app.buttons["Play \(title) by P!nk"]
        XCTAssertTrue(play.waitForExistence(timeout: 10)); play.tap()
        let tabletSearch = app.textFields["tabletSearch"]
        let search = tabletSearch.exists ? tabletSearch : app.searchFields.firstMatch
        if !search.waitForExistence(timeout: 5) { app.buttons["Search"].firstMatch.tap() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap(); search.typeText("pink")
        for _ in 0..<3 {
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            // iPhone's system tab accessory is covered while search is editing.
            // Submit there; iPad keeps its player visible above the keyboard.
            if !tabletSearch.exists { search.typeText("\n") }
            let expand = app.buttons["expandPlayer"]
            XCTAssertTrue(expand.waitForExistence(timeout: 5))
            XCTAssertTrue(expand.isHittable)
            expand.tap()
            let close = app.buttons["Close player"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts[title].firstMatch.exists)
            let pause = app.buttons["expandedPlayPause"]
            let output = app.descendants(matching: .any)["playerAirPlay"].firstMatch
            XCTAssertTrue(pause.exists)
            XCTAssertTrue(output.exists)
            XCTAssertEqual(pause.frame.midX, output.frame.midX, accuracy: 1, "Output picker must be centered beneath play/pause")
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5), "Wait for full-screen dismissal before focusing the underlying search")
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            XCTAssertTrue(search.isHittable, "Closing the long-title player must return a responsive search UI")
            search.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        }
        // The fixture intentionally never finishes preparation. Its timeout
        // banner must not cover the navigation search field or intercept input.
        if !tabletSearch.exists {
            let status = app.staticTexts["playbackStatusMessage"]
            XCTAssertTrue(status.waitForExistence(timeout: 35))
            XCTAssertGreaterThan(status.frame.minY, search.frame.maxY)
            search.tap()
        }
        // An actual interaction, not just an existence query, verifies the UI
        // still services input after keyboard restoration and dismissal.
        search.typeText("missing")
        XCTAssertTrue(app.staticTexts["No matching songs"].waitForExistence(timeout: 10))
    }
}


extension LaunchTests {
    @MainActor func testCreateAccountShowsApprovalAndReturnsToSignIn() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        let create = app.buttons["createAccount"]
        for _ in 0..<4 {
            if create.exists && create.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(create.exists && create.isHittable)
        create.tap()
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "administrator")).firstMatch.exists)
        app.textFields["newUsername"].tap(); app.textFields["newUsername"].typeText("newlistener")
        app.textFields["newEmail"].tap(); app.textFields["newEmail"].typeText("new@example.invalid")
        app.secureTextFields["newPassword"].tap(); app.secureTextFields["newPassword"].typeText("long-new-password")
        let confirmation = app.secureTextFields["confirmPassword"]
        for _ in 0..<5 {
            if confirmation.exists && confirmation.isHittable { break }
            if app.collectionViews.firstMatch.exists { app.collectionViews.firstMatch.swipeUp() }
            else { app.swipeUp() }
        }
        XCTAssertTrue(confirmation.exists && confirmation.isHittable)
        confirmation.tap(); confirmation.typeText("long-new-password")
        if !app.buttons["submitAccount"].isHittable { app.swipeUp() }
        app.buttons["submitAccount"].tap()
        XCTAssertTrue(app.staticTexts["registrationMessage"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["registrationMessage"].label.contains("approve"))
        app.buttons["Return to sign in"].tap()
        XCTAssertTrue(app.buttons["signIn"].waitForExistence(timeout: 5))
    }
    @MainActor func testBrowseCategoriesChartsAndRequests() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        XCTAssertTrue(app.buttons["Library"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Library"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Browse"].firstMatch.waitForExistence(timeout: 10)); app.buttons["Browse"].firstMatch.tap()
        for _ in 0..<5 {
            if app.staticTexts["Pop"].exists && app.staticTexts["Pop"].firstMatch.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(app.buttons["Pop, 2 songs"].waitForExistence(timeout: 5) || app.staticTexts["Pop"].exists)
        app.staticTexts["Pop"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Play Just Like a Pill by P!nk"].waitForExistence(timeout: 10))
        app.segmentedControls.buttons["Albums"].tap()
        XCTAssertTrue(app.staticTexts["M!ssundaztood"].waitForExistence(timeout: 10))
        let categoryBar = app.navigationBars["Pop"]
        XCTAssertTrue(categoryBar.waitForExistence(timeout: 5))
        categoryBar.buttons["BackButton"].tap()
        let hot = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "What’s Hot,")).firstMatch
        for _ in 0..<5 {
            if hot.exists && hot.isHittable { break }
            app.swipeDown()
        }
        XCTAssertTrue(hot.isHittable); hot.tap()
        XCTAssertTrue(app.staticTexts["Unavailable fixture song"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Refresh chart"].exists)
        app.buttons["Chart info"].tap()
        XCTAssertTrue(app.staticTexts["Fixture chart 1"].waitForExistence(timeout: 5))
        let chartArea = app.staticTexts["Unavailable fixture song"].frame.midX / app.frame.width
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: chartArea, dy: 0.35))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: chartArea, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertTrue(app.staticTexts["Fixture chart 2"].waitForExistence(timeout: 10), "Pull to refresh must reload the active chart")
        app.buttons["Request"].tap()
        XCTAssertTrue(app.buttons["Requested"].waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Native Browse chart"; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor func testLibraryTabAlwaysReturnsToRoot() {
        let app = XCUIApplication(); app.launchEnvironment["ARRIFY_UI_TESTING"] = "1"; app.launch()
        XCTAssertTrue(app.textFields["username"].waitForExistence(timeout: 10))
        app.textFields["username"].tap(); app.textFields["username"].typeText("listener")
        app.secureTextFields["password"].tap(); app.secureTextFields["password"].typeText("fixture")
        app.buttons["signIn"].tap()
        let library = app.buttons["Library"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 10)); library.tap()
        let browse = app.buttons["Browse"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 5)); browse.tap()
        library.tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Browse"].firstMatch.exists)
    }

}
