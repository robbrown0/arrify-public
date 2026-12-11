import XCTest
import ArrifyCore
import UIKit
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
@testable import Arrify

final class AudiobookSessionTests: XCTestCase {
    @MainActor func testHomeContinueResumesCurrentBookWithoutReopeningOrPausingIt() async throws {
        let audio = BookSessionAudio()
        let (books, music, transport, file) = try await lifecycleBook(audio:audio)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        let current = try XCTUnwrap(books.book)
        var summary = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(current)) as? [String:Any])
        summary["sourceRevision"] = "metadata-only-update"
        summary.removeValue(forKey:"parts"); summary.removeValue(forKey:"chapters")
        var homeBook = try JSONDecoder().decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:summary))
        XCTAssertNotEqual(homeBook.sourceRevision,current.sourceRevision)
        XCTAssertEqual(homeBook.audioRevision,current.audioRevision)
        homeBook.progress = AudiobookProgress(currentTime:0,lastUpdate:0,isFinished:false)
        books.pause()
        let saved = books.position
        books.presented = false
        books.continueListening(to:homeBook)
        XCTAssertTrue(books.presented)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(books.playing,books.message ?? "Home Continue did not resume")
        XCTAssertGreaterThanOrEqual(books.position,saved-0.05,"Use the live cursor, not the stale Home cursor")
        let player = try XCTUnwrap(books.systemSession.session.players.first)
        let activations = audio.activationAttempts
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID()
        var olderExecutions = 0, olderResult: Bool?
        inbox.bind(authentication:authentication,executor:{ _,_ in olderExecutions += 1; return true },report:{ _ in })
        books.onUserPlaybackIntent = { inbox.userPlaybackIntent() }
        inbox.receive(UIApplicationShortcutItem(type:HomeScreenQuickAction.music.rawValue,localizedTitle:"Resume Music")) { olderResult = $0 }
        XCTAssertTrue(inbox.hasPendingAction)
        books.continueListening(to:homeBook)
        inbox.restored(authentication:authentication,signedIn:true)
        await Task.yield()
        XCTAssertEqual(olderResult,false); XCTAssertEqual(olderExecutions,0)
        XCTAssertFalse(inbox.hasPendingAction,"An idempotent Home tap still supersedes an older delayed shortcut")
        XCTAssertTrue(books.playing,"Continue must not toggle an already playing book to Pause")
        XCTAssertTrue(books.systemSession.session.players.first === player)
        XCTAssertEqual(audio.activationAttempts,activations)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1,"Home Continue retains the current playback lease")
    }

    @MainActor func testHomeContinueAdoptsPreparingBookWhenOlderShortcutIsCancelled() async throws {
        let transport = BookSessionTransport(), audio = LifecycleAudioSession()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId); await transport.setResumePosition(20)
        let file = try UITestAudiobookAudio.make()
        let engine = AVPlayer()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file },player:engine)
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        let inbox = HomeScreenQuickActionInbox(), authentication = UUID()
        defer { audio.release(); inbox.cancel(); books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        books.onUserPlaybackIntent = { inbox.userPlaybackIntent() }
        inbox.bind(authentication:authentication,executor:{ _,_ in
            await books.resumeLastFromQuickAction(lastBookID:"book-one")
        },report:{ _ in })
        inbox.restored(authentication:authentication,signedIn:true)
        audio.hold = true
        var shortcutResult: Bool?
        inbox.receive(UIApplicationShortcutItem(type:HomeScreenQuickAction.audiobook.rawValue,localizedTitle:"Resume Audiobook")) { shortcutResult = $0 }
        for _ in 0..<500 where !audio.waiting { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(audio.waiting); XCTAssertTrue(books.preparing)
        let selected = try XCTUnwrap(books.book)
        let player = try XCTUnwrap(books.systemSession.session.players.first)
        books.continueListening(to:selected)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(shortcutResult,false); XCTAssertFalse(inbox.hasPendingAction)
        XCTAssertTrue(books.preparing,"Cancelling old shortcut delivery must not cancel adopted preparation")
        XCTAssertTrue(books.systemSession.session.players.first === player)
        audio.release()
        for _ in 0..<500 where books.position < 20.25 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(books.playing,books.message ?? "The adopted first Play stopped")
        XCTAssertGreaterThanOrEqual(books.position,20.25)
        let pausedAt = books.position
        engine.pause() // A decoder/output stop without a user Pause intent.
        for _ in 0..<1000 where books.position < pausedAt+1 { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(books.playing,books.message ?? "Adopted playback lost its recovery monitor")
        XCTAssertGreaterThanOrEqual(books.position,pausedAt+1,"Recovery must run even though cancelled shortcut delivery skipped full restore")
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1)
    }

    @MainActor func testColdHomeAndMenuContinueStartOnFirstAction() async throws {
        for fromHome in [true,false] {
            let transport = BookSessionTransport(), audio = BookSessionAudio()
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            await transport.owner(music.deviceId); await transport.setResumePosition(42)
            let file = try UITestAudiobookAudio.make()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
            let automatic = books.automaticDownloads; books.automaticDownloads = false
            defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
            let expanded = try await api.audiobook("book-one")
            var summary = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(expanded)) as? [String:Any])
            summary.removeValue(forKey:"parts"); summary.removeValue(forKey:"chapters")
            let book = try JSONDecoder().decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:summary))
            if fromHome { books.continueListening(to:book) } else { books.togglePlayback(for:book) }
            for _ in 0..<500 where books.position < 42.25 { try await Task.sleep(for:.milliseconds(10)) }
            XCTAssertTrue(books.playing,books.message ?? "The first Continue action did not play")
            XCTAssertTrue(books.presented)
            XCTAssertGreaterThanOrEqual(books.position,42.25,"Verify actual player progress after the saved cursor")
            let begins = await transport.beginRequests
            XCTAssertEqual(begins,1); XCTAssertEqual(audio.activationAttempts,1)
        }
    }

    @MainActor func testRepeatedContinueCannotDismissEditionReviewAfterMetadataRefresh() async throws {
        let transport = BookSessionTransport(), audio = BookSessionAudio()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        // Exercise a foreground/Home refresh racing ahead of full restore.
        // The public refresh path must initialize durable places before rows appear.
        await transport.exposeContinueBook()
        await books.refresh()
        let original = try XCTUnwrap(books.resumeBooks.first)
        await transport.rejectEditionOnBegin(); books.play(original,startingAt:20)
        for _ in 0..<500 where books.recoveryBook == nil { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(books.recovery,.edition)
        let fresh = try XCTUnwrap(books.recoveryBook)
        XCTAssertFalse(AudiobookEdition.matches(original,fresh))
        let saved = try XCTUnwrap(books.recoveryCheckpoint)
        XCTAssertEqual(saved.position,20,accuracy:0.01)
        for action in 0..<4 {
            books.presented = false
            switch action {
            case 0: books.continueListening(to:original)
            case 1: books.togglePlayback(for:fresh)
            case 2: books.toggle()
            default: books.play(fresh)
            }
            XCTAssertTrue(books.presented)
            XCTAssertTrue(books.conflict,"An ordinary Play cannot choose an edition or cursor")
            XCTAssertEqual(books.recovery,.edition)
            XCTAssertFalse(books.preparing); XCTAssertFalse(books.playing)
            XCTAssertEqual(books.recoveryCheckpoint?.position,saved.position)
            XCTAssertEqual(audio.activationAttempts,0)
        }
        let beforeChoice = await transport.beginRequests
        XCTAssertEqual(beforeChoice,1,"Repeated Play cannot acquire a new edition's lease before Review")
        books.useDevicePlaceInUpdatedBook()
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(books.playing,books.message ?? "An explicit saved-place choice should play")
        XCTAssertFalse(books.conflict)
        XCTAssertGreaterThanOrEqual(books.position,19.95)
        XCTAssertTrue(books.savedPlaces(for:original.id).contains {
            AudiobookEdition.matches($0.checkpoint,original) && abs($0.checkpoint.position-20) < 0.01
        },"Explicit recovery must retain the earlier edition's saved place")
    }

    @MainActor func testBookPriorityKeepsSupportingReadsBehindActualProgressAcrossMusicHandoff() async throws {
        let transport = BookSessionTransport(), audio = LifecycleAudioSession()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: api, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api: api, music: music, audioSession: audio, localMedia: { _, _ in file })
        defer { audio.release(); books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        audio.hold = true
        books.play(try await api.audiobook("book-one"))
        for _ in 0..<500 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(audio.waiting); XCTAssertTrue(books.active, "Exercise installation's real music handoff before activation")
        let reading = Task { await books.shelf.load() }
        try await Task.sleep(for: .milliseconds(100))
        let premature = await transport.libraryRequests
        XCTAssertEqual(premature, 0, "Ending the older music token cannot admit support work while the book awaits progress")
        audio.release()
        for _ in 0..<500 where books.position < 0.25 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(books.playing); XCTAssertGreaterThanOrEqual(books.position, 0.25)
        await reading.value
        let completed = await transport.libraryRequests
        XCTAssertEqual(completed, 1, "Actual book progress releases the surviving book token")
    }

    @MainActor func testHomeResumeBookUsesItsSavedCursorAfterMusicHandoffWithoutProviderWarmup() async throws {
        let transport = BookSessionTransport()
        let client = APIClient(transport: transport, store: UITestStore())
        try await client.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: client, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api: client, music: music, audioSession: UITestAudioSession(), localMedia: { _, _ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        await transport.setResumePosition(42.25)
        await transport.holdLibraryRead()
        let warming = Task { await books.shelf.load() }
        defer { warming.cancel() }
        await transport.waitForLibraryRead()
        let resumed = await books.resumeLastFromQuickAction(lastBookID: "book-one")
        XCTAssertTrue(resumed, books.message ?? "Book did not resume")
        XCTAssertEqual(books.book?.id, "book-one")
        XCTAssertGreaterThanOrEqual(books.position, 42.20)
        XCTAssertLessThan(books.position, 45)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins, 1)
        await transport.releaseLibraryRead(); await warming.value
    }

    @MainActor func testHomeBookResumeWaitsForPreparedPlayerToActuallyStart() async throws {
        try await homeBookResumeWithHeldStart(cancel: false)
    }

    @MainActor func testCancellingPreparedHomeBookResumeCannotStartAfterOutputBecomesReady() async throws {
        try await homeBookResumeWithHeldStart(cancel: true)
    }

    @MainActor private func homeBookResumeWithHeldStart(cancel: Bool) async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: api, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId)
        await transport.setResumePosition(42.25)
        let file = try UITestAudiobookAudio.make(), player = HeldStartBookPlayer()
        let books = AudiobookStore(api: api, music: music, audioSession: UITestAudioSession(),
                                  localMedia: { _, _ in file }, player: player)
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        var result: Bool?
        let resume = Task { let value = await books.resumeLastFromQuickAction(lastBookID: "book-one"); result = value; return value }
        defer { resume.cancel() }
        for _ in 0..<500 where !player.startHeld { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.startHeld, "Exercise the prepared player before output starts")
        XCTAssertTrue(books.active); XCTAssertFalse(books.preparing); XCTAssertFalse(books.playing)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(result, "A prepared shortcut must remain pending until its player actually starts")
        if cancel {
            resume.cancel()
            let resumed = await resume.value
            XCTAssertFalse(resumed)
            for _ in 0..<100 where books.showsPauseControl { try await Task.sleep(for: .milliseconds(10)) }
            let saved = books.position
            player.releaseStart()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(books.playing); XCTAssertFalse(books.showsPauseControl)
            XCTAssertEqual(player.rate, 0, "Cancelling the waiting shortcut must discard the held Play")
            XCTAssertEqual(books.position, saved, accuracy: 0.05)
        } else {
            player.releaseStart()
            let resumed = await resume.value
            XCTAssertTrue(resumed, books.message ?? "The prepared shortcut did not confirm actual playback")
            for _ in 0..<500 where books.position < 42.5 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(books.playing)
            XCTAssertGreaterThanOrEqual(books.position, 42.5, "The real player clock must advance beyond the saved cursor")
        }
        let begins = await transport.beginRequests
        XCTAssertEqual(begins, 1)
    }

    @MainActor func testCancelledHomeBookResumeCannotInstallLateOwnershipResponse() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: api, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make(), audio = BookSessionAudio()
        let books = AudiobookStore(api: api, music: music, audioSession: audio, localMedia: { _, _ in file })
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        await transport.holdBeginResponse()
        let resume = Task { await books.resumeLastFromQuickAction(lastBookID: "book-one") }
        for _ in 0..<200 { if await transport.beginWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.beginWaiting; XCTAssertTrue(waiting)
        resume.cancel()
        for _ in 0..<200 where books.preparing { try await Task.sleep(for: .milliseconds(5)) }
        await transport.releaseBeginResponse()
        let result = await resume.value
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(result); XCTAssertFalse(books.active); XCTAssertFalse(books.playing)
        XCTAssertEqual(audio.activationAttempts, 0, "A canceled shortcut must never activate late playback")
    }

    @MainActor func testSiriBookTimerSpeedAndPauseUseExistingLocalBook() async throws {
        let (books, music, _, file) = try await lifecycleBook(audio: BookSessionAudio())
        let model = AppModel(api: music.api, playback: music, books: books, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        try await model.performSiri(.sleep(.threeHours))
        XCTAssertEqual(books.sleepChoice, "180")
        XCTAssertTrue(books.sleepTimerRemaining().hasPrefix("2:59:") || books.sleepTimerRemaining() == "3:00:00")
        try await model.performSiri(.sleep(.end))
        XCTAssertEqual(books.sleepChoice, "chapter")
        try await model.performSiri(.cancelSleep)
        XCTAssertEqual(books.sleepChoice, "off")
        try await model.performSiri(.speed(.oneAndHalf))
        XCTAssertEqual(books.preferences.speed, 1.5)
        try await model.performSiri(.transport(.pause))
        XCTAssertFalse(books.showsPauseControl)
        XCTAssertFalse(music.sleepTimer.isActive)
    }

    @MainActor func testNewSiriIntentCancelsBookResumeWaitingForOwnership() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: api, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId); await transport.exposeContinueBook()
        let file = try UITestAudiobookAudio.make(), audio = BookSessionAudio()
        let books = AudiobookStore(api: api, music: music, audioSession: audio, localMedia: { _, _ in file })
        let model = AppModel(api: api, playback: music, books: books, quickActions: HomeScreenQuickActionInbox())
        model.signedIn = true; model.restoring = false
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        await transport.holdBeginResponse()
        let resume = Task { try await model.performSiri(.resumeAudiobook) }
        for _ in 0..<200 { if await transport.beginWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.beginWaiting; XCTAssertTrue(waiting)
        try await model.performSiri(.cancelSleep)
        await transport.releaseBeginResponse()
        do { try await resume.value; XCTFail("The superseded voice request must not succeed") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(books.playing)
        XCTAssertEqual(audio.activationAttempts, 0, "A late ownership response cannot play after a newer Siri action")
    }

    @MainActor private func lifecycleBook(audio: any PlaybackAudioSession) async throws -> (AudiobookStore, PlaybackCoordinator, BookSessionTransport, URL) {
        let transport = BookSessionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let music = PlaybackCoordinator(api: api, audioSession: UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api: api, music: music, audioSession: audio, localMedia: { _, _ in file })
        let automatic = books.automaticDownloads
        books.automaticDownloads = false
        defer { books.automaticDownloads = automatic }
        await books.restore()
        books.play(try await api.audiobook("book-one"), startingAt: 20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(books.playing, books.message ?? "Book did not start")
        return (books, music, transport, file)
    }

    @MainActor func testModernBookRecommendationResumesWithoutLegacyEndAndPreservesPlayer() async throws {
        let audio = BookSessionAudio()
        let (books, music, transport, file) = try await lifecycleBook(audio: audio)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        let player = try XCTUnwrap(books.systemSession.session.players.first)
        books.handleAudioSessionLifecycle(.inactive(.system))
        books.handleAudioSessionLifecycle(.inactive(.system))
        let position = books.position, activations = audio.activationAttempts
        books.handleAudioSessionLifecycle(.active)
        XCTAssertFalse(books.playing)
        XCTAssertEqual(audio.activationAttempts, activations)
        books.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        for _ in 0..<500 where !books.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(books.playing, books.message ?? "Modern resume failed")
        XCTAssertGreaterThanOrEqual(books.position, position - 0.05)
        XCTAssertTrue(books.systemSession.session.players.first === player)
        XCTAssertEqual(audio.activationAttempts, activations + 1)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins, 1, "System consent does not begin another ownership session")
    }

    @MainActor func testPendingBookStartCannotOutliveInactiveSessionAndDeniedRecommendation() async throws {
        for source in [AudioSessionLifecycleEvent.Deactivation.system, .unknown] {
            let audio = BookSessionAudio()
            let (books, music, transport, file) = try await lifecycleBook(audio:audio)
            let automatic = books.automaticDownloads
            books.automaticDownloads = false
            defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
            let book = try XCTUnwrap(books.book)
            books.stopForMusic()
            let activations = audio.activationAttempts, begins = await transport.beginRequests
            await transport.holdBeginResponse()
            books.play(book,startingAt:35)
            for _ in 0..<500 {
                if await transport.beginWaiting { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            let waiting = await transport.beginWaiting
            XCTAssertTrue(waiting)
            XCTAssertTrue(books.preparing); XCTAssertFalse(books.active)
            books.handleAudioSessionLifecycle(.inactive(source))
            books.handleAudioSessionLifecycle(.resumption(shouldResume:false))
            XCTAssertFalse(books.preparing); XCTAssertFalse(books.showsPauseControl)
            await transport.releaseBeginResponse()
            try await Task.sleep(for:.milliseconds(150))
            XCTAssertFalse(books.active); XCTAssertFalse(books.playing)
            XCTAssertEqual(audio.activationAttempts,activations,"A stale ownership response cannot activate audio")
            let cancelledBegins = await transport.beginRequests
            XCTAssertEqual(cancelledBegins,begins+1,"A system event cannot acquire another lease")

            books.play(book,startingAt:35)
            for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(10)) }
            XCTAssertTrue(books.playing,books.message ?? "An explicit retry should remain available")
            XCTAssertGreaterThanOrEqual(books.position,34.95)
            XCTAssertEqual(audio.activationAttempts,activations+1)
        }
    }

    @MainActor func testModernBookRecommendationCannotOverridePauseDepartureHandoffOrDenial() async throws {
        for action in ["pause", "departure", "music", "signout", "denied", "unknown"] {
            let audio = BookSessionAudio()
            let (books, music, _, file) = try await lifecycleBook(audio: audio)
            defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
            books.handleAudioSessionLifecycle(.inactive(.system))
            let activations = audio.activationAttempts
            switch action {
            case "pause": books.pause()
            case "departure":
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            case "music": books.stopForMusic()
            case "signout": books.clear()
            case "denied": books.handleAudioSessionLifecycle(.resumption(shouldResume: false))
            default: books.handleAudioSessionLifecycle(.inactive(.unknown))
            }
            books.handleAudioSessionLifecycle(.active)
            books.handleAudioSessionLifecycle(.resumption(shouldResume: true))
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(books.playing, action)
            XCTAssertFalse(books.showsPauseControl, action)
            XCTAssertEqual(audio.activationAttempts, activations, action)
        }
    }

    @MainActor func testModernBookRecommendationCannotTakeOverMovedLease() async throws {
        let audio = BookSessionAudio()
        let (books, music, transport, file) = try await lifecycleBook(audio: audio)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        books.handleAudioSessionLifecycle(.inactive(.system))
        let activations = audio.activationAttempts
        await transport.moveLease()
        books.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        for _ in 0..<500 where books.preparing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(books.playing)
        XCTAssertEqual(audio.activationAttempts, activations)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins, 1, "Only explicit user playback may claim a new lease")
    }

    @MainActor func testExplicitBookResumeAfterMissingRecommendationRequiresSuccessfulActivation() async throws {
        let audio = BookSessionAudio()
        let (books, music, transport, file) = try await lifecycleBook(audio: audio)
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        books.handleAudioSessionLifecycle(.inactive(.system))
        audio.rejectActivation = true
        let activations = audio.activationAttempts
        books.resume()
        for _ in 0..<500 where books.preparing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(books.playing)
        XCTAssertEqual(audio.activationAttempts, activations + 1)
        audio.rejectActivation = false
        books.resume()
        for _ in 0..<500 where !books.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(books.playing, books.message ?? "Explicit resume could not clear the missing recommendation")
        // A late denial belongs to the old interruption, not this explicit play.
        books.handleAudioSessionLifecycle(.resumption(shouldResume: false))
        XCTAssertTrue(books.playing)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins, 1)
    }

    @MainActor func testModernBookResumeActivationCannotOutliveNewInterruptionOrPause() async throws {
        for action in ["interruption", "pause", "music"] {
            let audio = LifecycleAudioSession()
            let (books, music, _, file) = try await lifecycleBook(audio: audio)
            defer { audio.release(); books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
            books.handleAudioSessionLifecycle(.inactive(.system))
            audio.hold = true
            books.handleAudioSessionLifecycle(.resumption(shouldResume: true))
            for _ in 0..<500 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(audio.waiting, action)
            if action == "interruption" { books.handleAudioSessionLifecycle(.inactive(.system)) }
            else if action == "pause" { books.pause() }
            else { books.stopForMusic() }
            audio.release()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(books.playing, action)
            XCTAssertFalse(books.showsPauseControl, action)
        }
    }

    @MainActor func testRepeatedInactiveFencesExplicitBookActivation() async throws {
        let audio = LifecycleAudioSession()
        let (books, music, _, file) = try await lifecycleBook(audio: audio)
        defer { audio.release(); books.clear(); music.stop(); try? FileManager.default.removeItem(at: file) }
        books.handleAudioSessionLifecycle(.inactive(.system))
        audio.hold = true
        books.resume() // Explicit recovery while the old interruption has no end.
        for _ in 0..<500 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(audio.waiting)
        books.handleAudioSessionLifecycle(.inactive(.system))
        audio.release()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(books.playing)
        XCTAssertFalse(books.showsPauseControl)
    }

    @MainActor func testInvalidatedActivationSettlesCurrentBookAndWaitsForExplicitRetry() async throws {
        guard #available(iOS 27.0, *) else { return }
        for event in ["route", "inactive", "user-pause"] {
            let transport = BookSessionTransport(), probe = HeldBookActivation()
            let notifications = NotificationCenter()
            let audio = SystemPlaybackAudioSession(activate:{ probe.activate() },deactivate:{},notifications:notifications)
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
            await transport.owner(music.deviceId)
            let file = try UITestAudiobookAudio.make()
            let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
            let automatic = books.automaticDownloads; books.automaticDownloads = false
            defer { probe.release(); books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
            await books.restore(); books.play(try await api.audiobook("book-one"),startingAt:20)
            for _ in 0..<500 where probe.attempts == 0 { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertEqual(probe.attempts,1,event)
            XCTAssertTrue(books.preparing,event)
            if event == "route" {
                NotificationCenter.default.post(name:AVAudioSession.routeChangeNotification,object:nil,
                    userInfo:[AVAudioSessionRouteChangeReasonKey:AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue])
            } else {
                if event == "user-pause" { books.pause() }
                notifications.post(name:AVAudioSession.didBecomeInactiveNotification,object:nil)
            }
            probe.release()
            for _ in 0..<500 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertFalse(books.preparing,event)
            XCTAssertFalse(books.showsPauseControl,event)
            XCTAssertFalse(books.playing,event)
            let player = try XCTUnwrap(books.systemSession.session.players.first)
            XCTAssertEqual(player.rate,0,event)
            let position = books.position
            try await Task.sleep(for:.milliseconds(150))
            XCTAssertEqual(books.position,position,accuracy:0.01,event)
            XCTAssertEqual(probe.attempts,1,"Invalidation cannot retry activation automatically")
            if event == "user-pause" { XCTAssertNil(books.message,"Cancelled old work must not replace the user's paused state") }
            else { XCTAssertEqual(books.message,"Audio output changed. Your place is saved. Tap Play to retry.") }
            books.resume()
            for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertTrue(books.playing,books.message ?? event)
            XCTAssertEqual(probe.attempts,2,event)
            XCTAssertTrue(books.systemSession.session.players.first === player)
            let begins = await transport.beginRequests
            XCTAssertEqual(begins,1,event)
        }
    }

    @MainActor func testWiredRouteReconnectWaitsForExplicitResumeAndReactivatesSession() async throws {
        let transport = BookSessionTransport(), audio = BookSessionAudio()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); books.play(try await api.audiobook("book-one"),startingAt:20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Book did not start")
        let player = try XCTUnwrap(books.systemSession.session.players.first)
        let attempts = audio.activationAttempts
        NotificationCenter.default.post(name:AVAudioSession.routeChangeNotification,object:nil,
            userInfo:[AVAudioSessionRouteChangeReasonKey:AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
        let position = books.position
        NotificationCenter.default.post(name:AVAudioSession.routeChangeNotification,object:nil,
            userInfo:[AVAudioSessionRouteChangeReasonKey:AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue])
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertFalse(books.playing,"Reconnecting the car cannot resume audio by itself")
        XCTAssertEqual(audio.activationAttempts,attempts)
        books.resume()
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Resume failed")
        XCTAssertEqual(audio.activationAttempts,attempts+1,"Explicit resume must obtain system audio focus again")
        XCTAssertGreaterThanOrEqual(books.position,position-0.05)
        XCTAssertTrue(books.systemSession.session.players.first === player,"Reconnect does not rebuild the player or queue")
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1,"Resume retains the existing ownership lease")
    }

    @MainActor func testExplicitResumeRequiresFreshActivationEvenWithoutRouteNotification() async throws {
        let transport = BookSessionTransport(), audio = BookSessionAudio()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); books.play(try await api.audiobook("book-one"),startingAt:20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Book did not start")
        books.pause()
        let attempts = audio.activationAttempts
        audio.rejectActivation = true
        books.resume()
        for _ in 0..<500 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(audio.activationAttempts,attempts+1,"Do not trust the pre-suspension activation cache")
        XCTAssertFalse(books.playing,"Failed system activation must not set the player running")
        XCTAssertFalse(books.preparing); XCTAssertNotNil(books.message)
        let position = books.position
        try await Task.sleep(for:.milliseconds(150))
        XCTAssertEqual(books.position,position,accuracy:0.01)
        audio.rejectActivation = false
        books.resume()
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Retry failed")
        XCTAssertEqual(audio.activationAttempts,attempts+2)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1)
    }

    @MainActor func testLocalM4BAdvancesAfterResumeAndChapterSeek() async throws {
        let wave = try UITestAudiobookAudio.make()
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4b")
        defer { try? FileManager.default.removeItem(at:wave); try? FileManager.default.removeItem(at:exported); try? FileManager.default.removeItem(at:audio) }
        let export = try XCTUnwrap(AVAssetExportSession(asset:AVURLAsset(url:wave),presetName:AVAssetExportPresetAppleM4A))
        try await export.export(to:exported,as:.m4a)
        try FileManager.default.moveItem(at:exported,to:audio)
        let transport = BookSessionTransport(splitChapters:true)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let books = AudiobookStore(api:api,music:music,audioSession:BookSessionAudio(),localMedia:{ _,_ in audio })
        let previousAutomatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = previousAutomatic; books.clear(); music.stop() }
        await books.restore(); let book = try await api.audiobook("book-one")
        books.play(book,startingAt:20)
        for _ in 0..<500 where books.position < 20.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,20.25,"AAC in a local M4B must advance beyond its initial decoded fragment")
        XCTAssertTrue(books.playing,books.message ?? "Local AAC did not start")
        XCTAssertEqual(books.systemSession.info?[MPMediaItemPropertyTitle] as? String,book.title)
        XCTAssertTrue(books.systemSession.commands.playCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.skipForwardCommand.isEnabled)
        XCTAssertFalse(books.systemSession.commands.nextTrackCommand.isEnabled)
        XCTAssertFalse(books.systemSession.commands === music.systemSession.commands)
        await music.reconcile(report:false)
        XCTAssertEqual(books.systemSession.info?[MPMediaItemPropertyTitle] as? String,book.title)
        books.pause(); let paused = books.position
        books.resume()
        for _ in 0..<500 where books.position < paused+0.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,paused+0.25,"Resume must keep advancing from the current place")
        books.selectChapter(try XCTUnwrap(book.chapters?.last),in:book)
        for _ in 0..<500 where books.position < 60.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,60.25,"A chapter seek must recover sustained native AAC playback")
        XCTAssertTrue(books.playing)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1,"Resume and same-edition chapter changes retain the playback lease")
        books.pause()
        let previousPlayer=try XCTUnwrap(books.systemSession.session.players.first)
        let commands=books.systemSession.commands
        NotificationCenter.default.post(name:AVAudioSession.mediaServicesWereResetNotification,object:nil)
        XCTAssertFalse(books.systemSession.session.players.contains { $0 === previousPlayer },"Reset must move system controls to the replacement player")
        XCTAssertFalse(books.systemSession.commands === commands,"Replacement must use a fresh player-bound command center")
        XCTAssertFalse(commands.playCommand.isEnabled,"Old commands must be retired")
        XCTAssertTrue(books.systemSession.commands.playCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.pauseCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.changePlaybackPositionCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.changePlaybackRateCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.skipBackwardCommand.isEnabled)
        XCTAssertTrue(books.systemSession.commands.skipForwardCommand.isEnabled)
        XCTAssertEqual(books.systemSession.commands.skipBackwardCommand.preferredIntervals,[NSNumber(value:books.preferences.backSeconds)])
        XCTAssertEqual(books.systemSession.commands.skipForwardCommand.preferredIntervals,[NSNumber(value:books.preferences.forwardSeconds)])
        XCTAssertFalse(books.systemSession.commands.nextTrackCommand.isEnabled)
        XCTAssertFalse(books.playing,"A reset must not silently resume audio")
        let resetPosition=books.position
        books.resume()
        for _ in 0..<500 where books.position < resetPosition+0.25 { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThan(books.position,resetPosition+0.25)
        XCTAssertEqual(books.systemSession.info?[MPMediaItemPropertyTitle] as? String,book.title)
        books.pause()
    }
    @MainActor private func pagingShelf(_ transport: BookPageTransport) async throws -> AudiobookShelfStore {
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        return AudiobookShelfStore(api:api,wait:{ _ in })
    }
    @MainActor func testBookPagingCoalescesRapidBoundaryRequestsAndStopsAtTheLastPage() async throws {
        let transport = BookPageTransport(), shelf = try await pagingShelf(transport)
        await shelf.load(); await transport.holdSecondPage()
        let next = Task { await shelf.loadNextPage(1) }
        for _ in 0..<100 { if await transport.waiting { break }; try await Task.sleep(for:.milliseconds(10)) }
        let waiting = await transport.waiting; XCTAssertTrue(waiting)
        await shelf.loadNextPage(1); await shelf.load(more:true)
        await transport.release(); await next.value
        XCTAssertEqual(shelf.items.map(\.id),["one","two","three"],"Overlapping page rows retain stable identities and order")
        await shelf.loadNextPage(1) // Old footer callback after the cursor moved.
        await shelf.loadNextPage(2); await shelf.loadNextPage(2)
        XCTAssertEqual(shelf.items.map(\.id),["one","two","three","four"])
        XCTAssertNil(shelf.next)
        let pages = await transport.pages; XCTAssertEqual(pages,[0,1,2])
    }
    @MainActor func testForegroundBookshelfRefreshAndItsRetryKeepAllLoadedPages() async throws {
        let transport = BookPageTransport(), shelf = try await pagingShelf(transport)
        await shelf.load(); await shelf.loadNextPage(1); await shelf.loadNextPage(2)
        let before = shelf.items.map(\.id)
        XCTAssertEqual(before, ["one", "two", "three", "four"])
        await shelf.load(preservingPages: true)
        XCTAssertEqual(shelf.items.map(\.id), before)
        XCTAssertNil(shelf.next, "Returning to the app must not restore the first-page cursor")
        await transport.failFirstPage()
        await shelf.load(preservingPages: true)
        XCTAssertTrue(shelf.needsRecovery)
        await shelf.retry()
        XCTAssertEqual(shelf.items.map(\.id), before)
        XCTAssertNil(shelf.next)
        // Explicit refresh still adopts a fresh first page when requested.
        await shelf.load()
        XCTAssertEqual(shelf.items.map(\.id), ["one", "two"])
        XCTAssertEqual(shelf.next, 1)
    }
    @MainActor func testBookPageFailureKeepsLoadedRowsAndRetryUsesTheFailedPage() async throws {
        let transport = BookPageTransport(), shelf = try await pagingShelf(transport)
        await shelf.load(); await transport.failSecondPage()
        await shelf.loadNextPage(1)
        XCTAssertEqual(shelf.items.map(\.id),["one","two"])
        XCTAssertEqual(shelf.next,1); XCTAssertTrue(shelf.failedNextPage)
        let failedPages = await transport.pages
        await shelf.loadNextPage(1)
        let repeatedPages = await transport.pages
        XCTAssertEqual(repeatedPages,failedPages,"A stale footer callback must not bypass the failed-page Retry action")
        XCTAssertTrue(shelf.failedNextPage)
        await transport.holdSecondPage()
        let retry = Task { await shelf.retry() }
        for _ in 0..<100 { if await transport.waiting { break }; try await Task.sleep(for:.milliseconds(10)) }
        let retryWaiting = await transport.waiting; XCTAssertTrue(retryWaiting)
        XCTAssertTrue(shelf.loading)
        XCTAssertNotNil(shelf.message,"Reconnecting status must remain until a fresh read actually succeeds")
        await transport.release(); await retry.value
        XCTAssertEqual(shelf.items.map(\.id),["one","two","three"])
        XCTAssertFalse(shelf.failedNextPage); XCTAssertNil(shelf.message)
        let pages = await transport.pages; XCTAssertEqual(pages,[0,1,1,1,1,1])
    }
    @MainActor func testOldBookPageCannotAppendAfterChangingSearchOrSigningOut() async throws {
        for clear in [false,true] {
            let transport = BookPageTransport(), shelf = try await pagingShelf(transport)
            await shelf.load(); await transport.holdSecondPage()
            let old = Task { await shelf.loadNextPage(1) }
            for _ in 0..<100 { if await transport.waiting { break }; try await Task.sleep(for:.milliseconds(10)) }
            if clear { shelf.clear() } else { shelf.query = "New"; await shelf.load() }
            await transport.release(); await old.value
            XCTAssertEqual(shelf.items.map(\.id),clear ? [] : ["new-one","new-two"])
            XCTAssertFalse(shelf.loading); XCTAssertNil(shelf.message)
        }
    }
    @MainActor func testMultipartBookPlaysShortFinalChapterFromItsExactStart() async throws {
        let transport = BookSessionTransport(multipart:true)
        let api = APIClient(transport:transport, store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let files = [try UITestAudiobookAudio.make(seconds:1), try UITestAudiobookAudio.make(seconds:0.5)]
        let requests = BookPartRequests()
        let books = AudiobookStore(api:api, music:music, audioSession:BookSessionAudio(), localMedia:{ _,part in
            requests.indices.append(part.index); requests.positions.append(requests.store?.position ?? -1)
            return files[part.index]
        })
        requests.store = books
        defer { books.clear(); music.stop(); for file in files { try? FileManager.default.removeItem(at:file) } }
        await books.restore(); books.play(try await api.audiobook("book-one"))
        for _ in 0..<1000 {
            if books.message?.hasPrefix("You’ve finished") == true { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertEqual(requests.indices,[0,1], "A short final file must play before the book is marked finished")
        XCTAssertEqual(try XCTUnwrap(requests.positions.last),1,accuracy:0.001,"Do not skip the chapter’s opening audio")
        XCTAssertTrue(books.message?.hasPrefix("You’ve finished") == true)
    }
    @MainActor func testEndOfChapterSleepDoesNotOpenTheNextAudioFile() async throws {
        let transport = BookSessionTransport(multipart:true)
        let api = APIClient(transport:transport, store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let audio = try UITestAudiobookAudio.make(seconds:1)
        let requests = BookPartRequests()
        let books = AudiobookStore(api:api, music:music, audioSession:BookSessionAudio(), localMedia:{ _,part in
            requests.indices.append(part.index)
            if part.index == 0 { requests.store?.setSleep("chapter") }
            return audio
        })
        requests.store = books
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at:audio) }
        await books.restore(); books.play(try await api.audiobook("book-one"))
        for _ in 0..<1000 {
            if !requests.indices.isEmpty, books.sleepChoice == "off", !books.preparing { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertEqual(books.sleepChoice,"off"); XCTAssertFalse(books.playing)
        XCTAssertEqual(requests.indices,[0]); XCTAssertEqual(books.position,1,accuracy:0.02)
    }
    @MainActor func testLateBookReadCannotRestartAfterSignOutOrMusicSelection() async throws {
        for signOut in [true, false] {
            let transport = BookSessionTransport()
            let api = APIClient(transport:transport, store:UITestStore())
            try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
            let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
            let books = AudiobookStore(api:api, music:music, audioSession:BookSessionAudio())
            await transport.holdBookRead()
            let pending = Task { await books.playQueued("book-one") }
            for _ in 0..<100 {
                if await transport.readWaiting() { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            let waiting = await transport.readWaiting(); XCTAssertTrue(waiting)
            if signOut { books.clear() } else { books.stopForMusic() }
            await transport.releaseBookRead(); await pending.value
            XCTAssertFalse(books.active); XCTAssertFalse(books.preparing)
            XCTAssertNil(books.book, "A response from the earlier selection must be discarded")
            books.clear(); music.stop(); await api.logout()
        }
    }
    @MainActor func testSigningOutThenSigningInReactivatesBookAudio() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport, store:UITestStore())
        let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let audio = try UITestAudiobookAudio.make()
        defer { try? FileManager.default.removeItem(at:audio); music.stop() }
        let session = BookSessionAudio()
        let books = AudiobookStore(api:api, music:music, audioSession:session, localMedia:{ _,_ in audio })
        for expected in 1...2 {
            try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
            let book = try await api.audiobook("book-one")
            await books.restore()
            books.play(book)
            for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
            XCTAssertTrue(books.playing, books.message ?? "Book did not start")
            XCTAssertEqual(session.activations, expected)
            books.clear()
            XCTAssertFalse(books.active); XCTAssertFalse(books.playing)
            await api.logout()
        }
    }
    @MainActor func testExplicitServerPositionResolvesAnEarlierProgressConflict() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport, store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid", username:"fixture", password:"fixture", deviceName:"Test")
        let music = PlaybackCoordinator(api:api, audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api, music:music, audioSession:BookSessionAudio(), localMedia:{ _,_ in file })
        defer { books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); let book = try await api.audiobook("book-one")
        books.play(book)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing)
        books.pause(); await books.synchronize(force:true, bookID:book.id)
        await transport.conflictProgress()
        books.seek(30)
        for _ in 0..<500 where !books.conflict { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.conflict)
        books.play(book, useRemote:true)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing, books.message ?? "Explicit server position must open a new session")
        XCTAssertFalse(books.conflict); XCTAssertLessThan(books.position,10)
    }
    @MainActor func testUnchangedPausedPositionDoesNotWriteOrConflictWithAnotherDevice() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:BookSessionAudio(),localMedia:{ _,_ in file })
        let previousAutomatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = previousAutomatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); let book = try await api.audiobook("book-one")
        books.play(book,startingAt:20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing)
        books.receivePlaybackTime(0) // An old notice must not undo the completed seek.
        XCTAssertGreaterThanOrEqual(books.position,19.99)
        books.pause(); await books.synchronize(force:true,bookID:book.id)
        let frozen = books.position
        let before = await transport.progressRequests
        await transport.conflictProgress()
        for _ in 0..<10 { books.receivePlaybackTime(90); await Task.yield() }
        XCTAssertEqual(books.position,frozen,accuracy:0.0001)
        books.seek(books.position)
        for _ in 0..<500 where books.preparing { try await Task.sleep(for:.milliseconds(20)) }
        await books.synchronize(force:true,bookID:book.id)
        let after = await transport.progressRequests
        XCTAssertEqual(after,before)
        XCTAssertFalse(books.conflict)
        XCTAssertFalse(books.playing)
    }
    @MainActor func testFailedActivationShowsPlayAndOneTapRetries() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let audio = FailingBookSessionAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file })
        let previousAutomatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = previousAutomatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); books.play(try await api.audiobook("book-one"))
        for _ in 0..<1000 where books.message == nil || books.preparing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(audio.activations,1)
        XCTAssertFalse(books.showsPauseControl)
        XCTAssertEqual(books.playbackControlLabel,"Play audiobook")
        books.toggle()
        for _ in 0..<1000 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "One Play tap must retry the failed open")
        XCTAssertEqual(audio.activations,2)
        XCTAssertTrue(books.showsPauseControl)
        books.pause(); XCTAssertFalse(books.showsPauseControl)
    }
    @MainActor func testBookDetailsToggleUsesLivePositionWithoutStartingAnotherSession() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:BookSessionAudio(),localMedia:{ _,_ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); let staleDetails = try await api.audiobook("book-one")
        books.play(staleDetails,startingAt:20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Book did not start")
        XCTAssertTrue(books.isCurrentBook(staleDetails.id)); XCTAssertTrue(books.showsPauseControl)
        XCTAssertFalse(books.isCurrentBook("another-book"))
        books.togglePlayback(for:staleDetails)
        XCTAssertFalse(books.playing); XCTAssertFalse(books.showsPauseControl)
        let saved = books.position
        XCTAssertGreaterThanOrEqual(saved,19.99,"Pause must use the live position rather than the stale details cursor")
        books.togglePlayback(for:staleDetails)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing,books.message ?? "Book did not resume")
        XCTAssertGreaterThanOrEqual(books.position,saved-0.01)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1,"Pause/resume in details must retain the current session")
    }
    @MainActor func testCurrentChapterToggleKeepsPositionAndAnotherChapterStillJumps() async throws {
        let transport = BookSessionTransport(splitChapters:true)
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.owner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let books = AudiobookStore(api:api,music:music,audioSession:BookSessionAudio(),localMedia:{ _,_ in file })
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        await books.restore(); let book = try await api.audiobook("book-one")
        let first = try XCTUnwrap(book.chapters?.first), next = try XCTUnwrap(book.chapters?.last)
        books.play(book,startingAt:20)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing); XCTAssertTrue(books.isCurrentChapter(first,in:book))
        books.selectChapter(first,in:book)
        XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
        let saved = books.position
        XCTAssertGreaterThanOrEqual(saved,19.99,"Tapping the current chapter must not seek to its beginning")
        books.selectChapter(first,in:book)
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing); XCTAssertGreaterThanOrEqual(books.position,saved-0.01)
        books.selectChapter(next,in:book)
        for _ in 0..<500 where books.preparing || !books.playing { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.playing); XCTAssertEqual(books.chapter?.id,next.id)
        XCTAssertGreaterThanOrEqual(books.position,59.99); XCTAssertLessThan(books.position,65)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,1,"A chapter change in the active book uses its current session")
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with:encoder.encode(book)) as? [String:Any])
        changed["audio_revision"] = "replacement-audio"
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let replacement = try decoder.decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:changed))
        XCTAssertFalse(books.isCurrentChapter(next,in:replacement),"Equal chapter starts do not prove matching editions")
        books.selectChapter(next,in:replacement)
        for _ in 0..<500 where !books.conflict { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(books.conflict,"A replacement edition must use the guarded opening path instead of seeking through old audio")
        XCTAssertFalse(books.playing)
    }
    @MainActor func testDetailsToggleCancelsOpeningInsteadOfBeginningTwice() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books = AudiobookStore(api:api,music:music,audioSession:BookSessionAudio())
        defer { books.clear(); music.stop() }
        await books.restore(); let book = try await api.audiobook("book-one")
        books.play(book)
        XCTAssertTrue(books.isCurrentBook(book.id)); XCTAssertTrue(books.preparing)
        books.togglePlayback(for:book)
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
        let begins = await transport.beginRequests
        XCTAssertEqual(begins,0)
    }
    @MainActor func testMarkUnreadResetsProgressWithoutStartingPlayback() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let audio = BookSessionAudio()
        let books = AudiobookStore(api:api,music:music,audioSession:audio)
        defer { books.clear(); music.stop() }
        await books.restore()
        let original = try await api.audiobook("book-one")
        let result = try await books.markUnread(original)
        XCTAssertEqual(result.progress?.currentTime,0)
        XCTAssertEqual(result.progress?.isFinished,false)
        XCTAssertEqual(audio.activations,0)
        XCTAssertFalse(books.active)
        let resets = await transport.offlinePositions
        XCTAssertEqual(resets,[0])
    }
    @MainActor func testDelayedShelfReadCannotUndoAcknowledgedUnreadProgress() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let shelf = AudiobookShelfStore(api:api)
        await shelf.load()
        XCTAssertEqual(shelf.items.first?.progress?.currentTime,40)
        await transport.holdLibraryRead()
        let refresh = Task { await shelf.load() }
        await transport.waitForLibraryRead()
        var reset = try await api.audiobook("book-one")
        reset.progress = AudiobookProgress(currentTime:0,lastUpdate:1,isFinished:false)
        shelf.applyProgress(reset)
        await transport.releaseLibraryRead(); await refresh.value
        XCTAssertEqual(shelf.items.first?.progress?.currentTime,0)
        XCTAssertFalse(shelf.loading)
    }

    @MainActor func testUnreadStaysOutOfProgressAfterStaleReloadsAndFilterChanges() async throws {
        let transport = BookSessionTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let shelf = AudiobookShelfStore(api:api)
        shelf.filter = "started"; await shelf.load()
        XCTAssertEqual(shelf.items.count,1)
        var reset = try await api.audiobook("book-one")
        reset.progress = AudiobookProgress(currentTime:0,lastUpdate:10,isFinished:false)
        shelf.applyProgress(reset)
        for filter in ["started","all","unstarted","finished","started"] {
            shelf.filter = filter; await shelf.load()
            if ["started","finished"].contains(filter) { XCTAssertTrue(shelf.items.isEmpty,filter) }
            else { XCTAssertEqual(shelf.items.first?.progress?.currentTime,0,filter) }
        }
        shelf.clear(); await shelf.load()
        XCTAssertEqual(shelf.items.first?.progress?.currentTime,40,"A new account must not inherit the last account’s overrides")
    }

    @MainActor func testMarkFinishedAndUnreadUpdateEveryShelfWithoutActivatingAudio() async throws {
        let transport = BookSessionTransport(), audio = BookSessionAudio()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books = AudiobookStore(api:api,music:music,audioSession:audio)
        defer { books.clear(); music.stop() }
        await books.restore(); books.shelf.filter = "started"; await books.shelf.load()
        let original = try await api.audiobook("book-one")
        let finished = try await books.markFinished(original)
        XCTAssertEqual(finished.readingState,.finished)
        await books.shelf.load(); XCTAssertTrue(books.shelf.items.isEmpty)
        books.shelf.filter = "finished"; await books.shelf.load()
        XCTAssertEqual(books.shelf.items.first?.readingState,.finished)
        _ = try await books.markUnread(finished)
        await books.shelf.load(); XCTAssertTrue(books.shelf.items.isEmpty)
        XCTAssertTrue(books.resumeBooks.isEmpty)
        XCTAssertEqual(audio.activations,0); XCTAssertFalse(books.active)
        let positions = await transport.offlinePositions
        XCTAssertEqual(positions,[120,0])
    }

    @MainActor func testEditionRecoveryHydratesChaptersAndLateReadCannotRestoreOldSelection() async throws {
        for signOut in [false,true] {
            let transport = BookSessionTransport()
            let api = APIClient(transport:transport,store:UITestStore())
            try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
            let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession()), audio = BookSessionAudio()
            let books = AudiobookStore(api:api,music:music,audioSession:audio)
            let previous = books.automaticDownloads; books.automaticDownloads = false
            await books.restore()
            let original = try await api.audiobook("book-one")
            await transport.rejectEditionOnBegin(); books.play(original)
            for _ in 0..<500 where books.recoveryBook == nil { try await Task.sleep(for:.milliseconds(10)) }
            XCTAssertEqual(books.recovery,.edition)
            XCTAssertFalse(try XCTUnwrap(books.book).chapters?.isEmpty ?? true)
            XCTAssertEqual(audio.activations,0)
            await transport.holdBookRead()
            let late = Task { await books.refreshRecovery() }
            for _ in 0..<200 { if await transport.readWaiting() { break }; try await Task.sleep(for:.milliseconds(10)) }
            if signOut { books.clear() } else { books.stopForMusic() }
            await transport.releaseBookRead(); await late.value
            XCTAssertNil(books.book); XCTAssertFalse(books.active)
            books.automaticDownloads = previous; books.clear(); music.stop()
        }
    }

}

/// Hold only the output start, after the real item has loaded and sought.
/// Releasing delegates to AVPlayer so success still requires real clock progress.
private final class HeldStartBookPlayer: AVPlayer, @unchecked Sendable {
    private let startLock = NSLock()
    private var holdingStart = true
    private var pendingRate: Float?
    var startHeld: Bool { startLock.withLock { pendingRate != nil } }
    override var rate: Float {
        get { super.rate }
        set {
            let held = startLock.withLock {
                if holdingStart, newValue > 0 { pendingRate = newValue; return true }
                if newValue == 0 { pendingRate = nil }
                return false
            }
            if !held { super.rate = newValue }
        }
    }
    override func pause() {
        startLock.withLock { pendingRate = nil }
        super.pause()
    }
    func releaseStart() {
        let requested = startLock.withLock {
            holdingStart = false
            let value = pendingRate; pendingRate = nil
            return value
        }
        if let requested { rate = requested }
    }
}

private actor BookPageTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var hold = false, failures = 0, failurePage = 1
    private var continuation: CheckedContinuation<Void,Never>?
    private(set) var waiting = false
    private(set) var pages: [Int] = []
    func holdSecondPage() { hold = true }
    func failSecondPage() { failures = 4; failurePage = 1 }
    func failFirstPage() { failures = 4; failurePage = 0 }
    func release() { hold = false; continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        guard request.url?.path == "/api/v1/audiobooks/library" else { return try await fallback.send(request) }
        let values = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems ?? []
        let page = Int(values.first { $0.name == "page" }?.value ?? "0") ?? 0
        let query = values.first { $0.name == "q" }?.value ?? ""
        pages.append(page)
        if page == 1 && hold { waiting = true; await withCheckedContinuation { continuation = $0 } }
        if page == failurePage && failures > 0 { failures -= 1; throw URLError(.timedOut) }
        let ids = !query.isEmpty ? ["new-one","new-two"] : page == 0 ? ["one","two"] : page == 1 ? ["two","three"] : ["four"]
        let books = ids.map { ["id":$0,"library_id":"books","title":$0,"author":"Writer","narrator":"Reader","series":"","description":"","cover":"","duration":120] as [String:Any] }
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["items":books,"libraries":[["id":"books","name":"Books"]],"library_id":"books","total":4,"next_page":page < 2 ? page+1 as Any : NSNull()]))
    }
}
@MainActor private final class BookPartRequests {
    weak var store: AudiobookStore?
    var indices: [Int] = []
    var positions: [Double] = []
}
@MainActor private final class BookSessionAudio: PlaybackAudioSession {
    private var active = false
    var activations = 0
    var activationAttempts = 0
    var rejectActivation = false
    func activate() async throws {
        guard !active else { return }
        activationAttempts += 1
        if rejectActivation { throw NSError(domain:"AudioSessionTest",code:1) }
        active = true; activations += 1
    }
    func deactivate() async throws { active = false }
    func invalidate() { active = false }
}
private final class HeldBookActivation: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value:0)
    private var count = 0
    var attempts: Int { lock.lock(); defer { lock.unlock() }; return count }
    func activate() {
        lock.lock(); count += 1; let held = count == 1; lock.unlock()
        if held { _ = gate.wait(timeout:.now()+15) }
    }
    func release() { gate.signal() }
}
@MainActor private final class FailingBookSessionAudio: PlaybackAudioSession {
    var activations = 0
    func activate() async throws { activations += 1; if activations == 1 { throw URLError(.cannotConnectToHost) } }
    func deactivate() async throws {}
    func invalidate() {}
}
private actor BookSessionTransport: HTTPTransport {
    private(set) var progressRequests = 0
    private(set) var beginRequests = 0
    private var holdBegin = false
    private var beginWaiter: CheckedContinuation<Void,Never>?
    var beginWaiting: Bool { beginWaiter != nil }
    func holdBeginResponse() { holdBegin = true }
    func releaseBeginResponse() { holdBegin = false; beginWaiter?.resume(); beginWaiter = nil }
    private(set) var offlinePositions: [Double] = []
    private(set) var libraryRequests = 0
    private var holdLibrary = false
    private var libraryWaiting = false
    private var libraryWaiter: CheckedContinuation<Void,Never>?
    private var libraryObserver: CheckedContinuation<Void,Never>?
    func holdLibraryRead() { holdLibrary = true }
    func waitForLibraryRead() async { if !libraryWaiting { await withCheckedContinuation { libraryObserver = $0 } } }
    func releaseLibraryRead() { holdLibrary = false; libraryWaiter?.resume(); libraryWaiter = nil }
    let base = CallResumeTransitionTransport()
    let session = UUID().uuidString.lowercased()
    let multipart: Bool
    let splitChapters: Bool
    init(multipart: Bool = false, splitChapters: Bool = false) { self.multipart = multipart; self.splitChapters = splitChapters }
    private var resumePosition = 0.0
    func setResumePosition(_ value: Double) { resumePosition = value }
    private var exposesContinueBook = false
    func exposeContinueBook() { exposesContinueBook = true }
    private var rejectProgress = false
    private var rejectEdition = false
    private var source = "fixture"
    private var stateLease = String(repeating: "a", count: 43)
    func moveLease() { stateLease = String(repeating: "b", count: 43) }
    func rejectEditionOnBegin() { rejectEdition = true }
    func conflictProgress() { rejectProgress = true }
    private var holdRead = false
    private var waiter: CheckedContinuation<Void, Never>?
    func holdBookRead() { holdRead = true }
    func readWaiting() -> Bool { waiter != nil }
    func releaseBookRead() { holdRead = false; waiter?.resume(); waiter = nil }
    func owner(_ id: String) async { await base.setOwner(id) }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/play"), let body = request.httpBody,
           let object = try? JSONSerialization.jsonObject(with:body) as? [String:Any], object["use_remote"] as? Bool == true { rejectProgress = false }
        if path.hasSuffix("/offline-progress") || path.hasSuffix("/progress") { progressRequests += 1 }
        if rejectProgress && (path.hasSuffix("/offline-progress") || path.hasSuffix("/progress")) {
            return HTTPResult(status:409,data:Data(#"{"error":{"code":"audiobook_conflict","message":"Your place changed on another device."}}"#.utf8))
        }
        if path.hasSuffix("/sessions") || path.hasSuffix("/refresh") {
            return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["access_token":"fixture","refresh_token":"fixture","expires_in":3600,"refresh_expires_in":86400,"session_id":session]))
        }
        guard path.hasPrefix("/api/v1/audiobooks/") else { return try await base.send(request) }
        if path.hasSuffix("/play") {
            beginRequests += 1
            // Deliberately return even if the caller cancels: the production
            // generation fence must reject an already-sent ownership response.
            if holdBegin { await withCheckedContinuation { beginWaiter = $0 } }
        }
        if path.hasSuffix("/play"), rejectEdition {
            rejectEdition = false; source = "new-edition"
            return HTTPResult(status:409,data:Data(#"{"error":{"code":"audiobook_edition_changed","message":"This audiobook changed."}}"#.utf8))
        }
        let preferences: [String:Any] = ["visible":true,"continuous":false,"speed":1,"back_seconds":30,"forward_seconds":30]
        var book: [String:Any] = ["id":"book-one","library_id":"books","title":"A Story","author":"Author","narrator":"Reader","series":"","description":"","cover":"/api/v1/audiobooks/cover/book-one","source_revision":source,"audio_revision":source,"duration":120,
            "parts":[["index":0,"start":0,"duration":120,"mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+String(repeating:"a",count:43)+"/0"]],"chapters":[["title":"Chapter","start":0,"end":120]],"progress":["currentTime":0,"lastUpdate":0,"isFinished":false]]
        if splitChapters { book["chapters"] = [["title":"First chapter","start":0,"end":60],["title":"Next chapter","start":60,"end":120]] }
        if multipart {
            book["duration"] = 1.5
            book["parts"] = [
                ["index":0,"start":0,"duration":1,"mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+String(repeating:"a",count:43)+"/0"],
                ["index":1,"start":1,"duration":0.5,"mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+String(repeating:"a",count:43)+"/1"]]
            book["chapters"] = [["title":"Prologue","start":0,"end":1],["title":"Chapter One","start":1,"end":1.5]]
        }
        let object: [String:Any]
        if path.hasSuffix("/offline-progress"), let data = request.httpBody,
           let payload = try JSONSerialization.jsonObject(with:data) as? [String:Any], let position = payload["position"] as? Double { offlinePositions.append(position) }
        if path.hasSuffix("/library") {
            libraryRequests += 1
            var stale = book; stale["progress"] = ["currentTime":40,"lastUpdate":0,"isFinished":false]
            if holdLibrary {
                libraryWaiting = true; libraryObserver?.resume(); libraryObserver = nil
                await withCheckedContinuation { libraryWaiter = $0 }
            }
            object = ["libraries":[["id":"books","name":"Books"]],"library_id":"books","items":[stale],"total":1]
        }
        else if path.contains("/book/") {
            if holdRead { await withCheckedContinuation { waiter = $0 } }
            object = book
        }
        else if path.hasSuffix("/status") { object = ["enabled":true,"preferences":preferences] }
        else if path.hasSuffix("/continue") {
            var continued = book; continued["progress"] = ["currentTime":40,"lastUpdate":0,"isFinished":false]
            object = ["items":exposesContinueBook ? [continued] : []]
        }
        else if path.hasSuffix("/play") { object = ["book":book,"position":resumePosition,"lease":String(repeating:"a",count:43),"revision":1,"preferences":preferences,"music_epoch":1,"music_intent":1] }
        else if path.hasSuffix("/state") { object = ["active":true,"book_id":"book-one","lease":stateLease,"position":0,"preferences":preferences,"queue":[]] }
        else { object = ["saved":true,"pending":false,"active":true,"remote_stamp":0] }
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:object))
    }
}
