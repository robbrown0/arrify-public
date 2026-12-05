import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

final class AudiobookRouteTests: XCTestCase {
    @MainActor func testSurvivingAirPlayGroupPreservesBookItemAndPlaybackIntent() async throws {
        try await withFixture { fixture in
            fixture.books.play(fixture.book, startingAt:20)
            try await waitForPlayback(fixture.books)
            let item = try XCTUnwrap(fixture.player.currentItem)
            let position = fixture.books.position
            let activations = fixture.audio.activations, invalidations = fixture.audio.invalidations
            for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .newDeviceAvailable] {
                fixture.books.handleRouteChange(reason:reason.rawValue, previousWasAirPlay:true)
            }
            XCTAssertTrue(fixture.books.playing)
            XCTAssertTrue(fixture.books.showsPauseControl)
            XCTAssertTrue(fixture.player.currentItem === item)
            XCTAssertEqual(fixture.audio.activations,activations)
            XCTAssertEqual(fixture.audio.invalidations,invalidations)
            for _ in 0..<200 where fixture.books.position < position+0.1 {
                try await Task.sleep(for:.milliseconds(10))
            }
            XCTAssertGreaterThan(fixture.books.position,position+0.05,"The existing local media must continue advancing")
            let begins = await fixture.transport.beginRequests
            XCTAssertEqual(begins,1,"A group update must not acquire a new book lease")
        }
    }

    @MainActor func testSurvivingAirPlayGroupDoesNotCancelPendingInitialBookStart() async throws {
        try await withFixture { fixture in
            await fixture.transport.holdBeginResponse()
            fixture.books.play(fixture.book, startingAt:25)
            try await waitForBegin(fixture.transport)
            XCTAssertTrue(fixture.books.preparing); XCTAssertFalse(fixture.books.active)
            let invalidations = fixture.audio.invalidations
            for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .newDeviceAvailable] {
                fixture.books.handleRouteChange(reason:reason.rawValue, previousWasAirPlay:true)
            }
            XCTAssertTrue(fixture.books.preparing)
            XCTAssertEqual(fixture.audio.invalidations,invalidations)
            await fixture.transport.releaseBeginResponse()
            try await waitForPlayback(fixture.books)
            XCTAssertGreaterThanOrEqual(fixture.books.position,24.95)
            XCTAssertEqual(fixture.audio.activations,1)
            let begins = await fixture.transport.beginRequests
            XCTAssertEqual(begins,1)
        }
    }

    @MainActor func testLastReceiverAndNonAirPlayLossPauseUntilExplicitResume() async throws {
        // false covers a headphone/wired CarPlay departure without inventing a
        // system route object; true covers loss of the last AirPlay receiver.
        for previousWasAirPlay in [false,true] {
            try await withFixture { fixture in
                fixture.books.play(fixture.book, startingAt:20)
                try await waitForPlayback(fixture.books)
                let item = try XCTUnwrap(fixture.player.currentItem)
                let activations = fixture.audio.activations, invalidations = fixture.audio.invalidations
                fixture.audio.usesAirPlay = false
                fixture.books.handleRouteChange(reason:AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                previousWasAirPlay:previousWasAirPlay)
                XCTAssertFalse(fixture.books.playing); XCTAssertFalse(fixture.books.showsPauseControl)
                XCTAssertEqual(fixture.player.rate,0)
                XCTAssertEqual(fixture.audio.invalidations,invalidations+1)
                let paused = fixture.books.position
                fixture.audio.usesAirPlay = true
                fixture.books.handleRouteChange(reason:AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
                                                previousWasAirPlay:false)
                try await Task.sleep(for:.milliseconds(200))
                XCTAssertFalse(fixture.books.playing)
                XCTAssertEqual(fixture.audio.activations,activations,"Reconnection alone cannot resume")
                XCTAssertEqual(fixture.books.position,paused,accuracy:0.01)
                fixture.books.resume()
                try await waitForPlayback(fixture.books)
                XCTAssertEqual(fixture.audio.activations,activations+1)
                XCTAssertGreaterThanOrEqual(fixture.books.position,paused-0.05)
                XCTAssertTrue(fixture.player.currentItem === item,"A healthy item and saved place survive reconnection")
                let begins = await fixture.transport.beginRequests
                XCTAssertEqual(begins,1,"Explicit Resume retains the existing lease")
            }
        }
    }

    @MainActor func testRouteLossCancelsPendingBookStartAndRejectsLateBeginReply() async throws {
        try await withFixture { fixture in
            await fixture.transport.holdBeginResponse()
            fixture.books.play(fixture.book, startingAt:25)
            try await waitForBegin(fixture.transport)
            XCTAssertTrue(fixture.books.preparing); XCTAssertFalse(fixture.books.active)
            fixture.audio.usesAirPlay = false
            let invalidations = fixture.audio.invalidations
            fixture.books.handleRouteChange(reason:AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                            previousWasAirPlay:true)
            XCTAssertFalse(fixture.books.preparing); XCTAssertFalse(fixture.books.showsPauseControl)
            XCTAssertEqual(fixture.audio.invalidations,invalidations+1)
            await fixture.transport.releaseBeginResponse()
            try await Task.sleep(for:.milliseconds(200))
            XCTAssertFalse(fixture.books.active); XCTAssertFalse(fixture.books.playing)
            XCTAssertNil(fixture.player.currentItem)
            XCTAssertEqual(fixture.audio.activations,0,"The already-sent begin response cannot start stale audio")
            fixture.books.play(fixture.book, startingAt:25)
            try await waitForPlayback(fixture.books)
            XCTAssertEqual(fixture.audio.activations,1)
            let begins = await fixture.transport.beginRequests
            XCTAssertEqual(begins,2,"A later explicit start is still permitted")
        }
    }

    @MainActor func testRouteChangesDoNotMutateDormantBookBeforeOrAfterMusicHandoff() async throws {
        try await withFixture { fixture in
            @MainActor func assertDormantRouteIsIgnored() {
                let invalidations = fixture.audio.invalidations, activations = fixture.audio.activations
                fixture.audio.usesAirPlay = false
                for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .newDeviceAvailable] {
                    fixture.books.handleRouteChange(reason:reason.rawValue, previousWasAirPlay:true)
                }
                XCTAssertEqual(fixture.audio.invalidations,invalidations)
                XCTAssertEqual(fixture.audio.activations,activations)
                XCTAssertFalse(fixture.books.active); XCTAssertFalse(fixture.books.preparing)
                XCTAssertFalse(fixture.books.showsPauseControl)
            }
            assertDormantRouteIsIgnored()
            fixture.books.play(fixture.book, startingAt:20)
            try await waitForPlayback(fixture.books)
            fixture.books.stopForMusic()
            assertDormantRouteIsIgnored()
            XCTAssertNil(fixture.player.currentItem)
        }
    }

    @MainActor func testSurvivingAirPlayGroupDoesNotResumeExplicitlyPausedBook() async throws {
        try await withFixture { fixture in
            fixture.books.play(fixture.book, startingAt:20)
            try await waitForPlayback(fixture.books)
            fixture.books.pause()
            let item = fixture.player.currentItem, paused = fixture.books.position
            let activations = fixture.audio.activations, invalidations = fixture.audio.invalidations
            for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .newDeviceAvailable] {
                fixture.books.handleRouteChange(reason:reason.rawValue, previousWasAirPlay:true)
            }
            try await Task.sleep(for:.milliseconds(200))
            XCTAssertFalse(fixture.books.playing); XCTAssertFalse(fixture.books.showsPauseControl)
            XCTAssertEqual(fixture.player.rate,0)
            XCTAssertTrue(fixture.player.currentItem === item)
            XCTAssertEqual(fixture.books.position,paused,accuracy:0.01)
            XCTAssertEqual(fixture.audio.activations,activations)
            XCTAssertEqual(fixture.audio.invalidations,invalidations)
        }
    }

    @MainActor private func waitForPlayback(_ books: AudiobookStore) async throws {
        for _ in 0..<500 where !books.playing { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(books.playing,books.message ?? "Fixture book did not start")
    }
    @MainActor private func waitForBegin(_ transport: BookRouteTransport) async throws {
        for _ in 0..<500 {
            if await transport.beginWaiting { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTFail("Fixture begin request did not reach the held response")
    }
    @MainActor private func withFixture(_ operation: @MainActor (BookRouteFixture) async throws -> Void) async throws {
        let transport = BookRouteTransport()
        let api = APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music = PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        await transport.setOwner(music.deviceId)
        let file = try UITestAudiobookAudio.make()
        let audio = BookRouteAudio(), player = AVPlayer()
        let books = AudiobookStore(api:api,music:music,audioSession:audio,localMedia:{ _,_ in file },player:player)
        let automatic = books.automaticDownloads; books.automaticDownloads = false
        defer { books.automaticDownloads = automatic; books.clear(); music.stop(); try? FileManager.default.removeItem(at:file) }
        do {
            await books.restore()
            let book = try await api.audiobook("book-route")
            try await operation(BookRouteFixture(books:books,player:player,audio:audio,transport:transport,book:book))
        } catch {
            await transport.releaseBeginResponse()
            throw error
        }
        await transport.releaseBeginResponse()
    }
}

@MainActor private struct BookRouteFixture {
    let books: AudiobookStore
    let player: AVPlayer
    let audio: BookRouteAudio
    let transport: BookRouteTransport
    let book: Audiobook
}

@MainActor private final class BookRouteAudio: PlaybackAudioSession {
    var usesAirPlay = true
    private(set) var activations = 0
    private(set) var invalidations = 0
    func activate() async throws { activations += 1 }
    func deactivate() async throws {}
    func invalidate() { invalidations += 1 }
}

private actor BookRouteTransport: HTTPTransport {
    private let base = CallResumeTransitionTransport()
    private let session = UUID().uuidString.lowercased()
    private var holdBegin = false
    private var beginWaiter: CheckedContinuation<Void,Never>?
    private(set) var beginRequests = 0
    var beginWaiting: Bool { beginWaiter != nil }
    func setOwner(_ owner: String) async { await base.setOwner(owner) }
    func holdBeginResponse() { holdBegin = true }
    func releaseBeginResponse() { holdBegin = false; beginWaiter?.resume(); beginWaiter = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/sessions") || path.hasSuffix("/refresh") {
            return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["access_token":"fixture","refresh_token":"fixture","expires_in":3600,"refresh_expires_in":86400,"session_id":session]))
        }
        guard path.hasPrefix("/api/v1/audiobooks/") else { return try await base.send(request) }
        if path.hasSuffix("/play") {
            beginRequests += 1
            // Return the already-sent response even after cancellation. The book
            // operation must reject it using its existing generation fence.
            if holdBegin { await withCheckedContinuation { beginWaiter = $0 } }
        }
        let preferences: [String:Any] = ["visible":true,"continuous":false,"speed":1,"back_seconds":30,"forward_seconds":30]
        let lease = String(repeating:"a",count:43)
        let book: [String:Any] = ["id":"book-route","library_id":"books","title":"Route fixture","author":"Fixture","narrator":"Fixture","series":"","description":"","cover":"/api/v1/audiobooks/cover/book-route","source_revision":"fixture","audio_revision":"fixture","duration":120,
            "parts":[["index":0,"start":0,"duration":120,"mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+lease+"/0"]],
            "chapters":[["title":"Chapter","start":0,"end":120]],"progress":["currentTime":0,"lastUpdate":0,"isFinished":false]]
        let object: [String:Any]
        if path.contains("/book/") { object = book }
        else if path.hasSuffix("/status") { object = ["enabled":true,"preferences":preferences] }
        else if path.hasSuffix("/continue") { object = ["items":[]] }
        else if path.hasSuffix("/play") { object = ["book":book,"position":0,"lease":lease,"revision":1,"preferences":preferences,"music_epoch":1,"music_intent":1] }
        else if path.hasSuffix("/state") { object = ["active":true,"book_id":"book-route","lease":lease,"position":0,"preferences":preferences,"queue":[]] }
        else if path.hasSuffix("/remote-owner") { object = ["command":NSNull()] }
        else { object = ["saved":true,"pending":false,"active":true,"remote_stamp":0] }
        return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:object))
    }
}
