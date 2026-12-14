import XCTest
@testable import Arrify

@MainActor final class VoiceSearchTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Voice search did not reach its expected state")
    }
    func testExplicitTapStartsOneUtteranceAndStopsBeforeDeliveringTheQuery() async throws {
        let capture = SearchCaptureFixture(), store = VoiceSearchStore(capture: capture)
        var restored = 0, query: String?
        store.onCapture = { VoiceSearchPlaybackLease(active: true, restore: { restored += 1 }) }
        XCTAssertEqual(capture.starts, 0)
        store.start { value in
            XCTAssertEqual(restored, 1)
            XCTAssertFalse(capture.recording)
            query = value
        }
        try await wait { store.phase == .listening }
        XCTAssertEqual(capture.starts, 1); XCTAssertTrue(capture.keptPlaybackActive)
        capture.emit("  Stevie Nicks  ", final: true)
        XCTAssertEqual(query, "Stevie Nicks"); XCTAssertFalse(store.presented)
        store.cancel(); XCTAssertEqual(restored, 1)
    }
    func testCancelRejectsLateTranscriptionAndDoesNotRestartOnItsOwn() async throws {
        let capture = SearchCaptureFixture(), store = VoiceSearchStore(capture: capture)
        var queries: [String] = []
        store.start { queries.append($0) }; try await wait { store.phase == .listening }
        let late = capture.receive
        store.cancel(); late?("Wrong account", true)
        await Task.yield()
        XCTAssertTrue(queries.isEmpty); XCTAssertFalse(capture.recording)
        XCTAssertEqual(capture.starts, 1)
    }
    func testCarPlayNeverStartsAppOwnedMicrophoneRecording() async throws {
        let capture = SearchCaptureFixture(), store = VoiceSearchStore(capture: capture)
        store.setCarPlayConnected(true)
        store.start { _ in XCTFail("CarPlay must use Siri") }
        await Task.yield()
        XCTAssertEqual(store.phase, .carPlay); XCTAssertEqual(capture.starts, 0)
        store.setCarPlayConnected(false)
        store.start { _ in }; try await wait { store.phase == .listening }
        store.setCarPlayConnected(true)
        XCTAssertFalse(capture.recording)
    }
    func testDeadlineWithoutSpeechStopsRecordingAndLeavesTypedSearchUntouched() async throws {
        let capture = SearchCaptureFixture(), store = VoiceSearchStore(capture: capture, waitForDeadline: {})
        store.start { _ in XCTFail("No utterance must not replace typed input") }
        try await wait { store.phase == .noSpeech }
        XCTAssertFalse(capture.recording)
    }
    func testPermissionFailureDoesNotChangeTheExistingPlayerGain() async throws {
        let capture = SearchCaptureFixture(); capture.failure = VoiceSearchFailure.speechDenied
        let store = VoiceSearchStore(capture: capture)
        var restored = 0
        store.onCapture = { VoiceSearchPlaybackLease(active: true, restore: { restored += 1 }) }
        store.start { _ in XCTFail("Denied input must not search") }
        try await wait { store.phase == .denied }
        XCTAssertEqual(restored, 0); XCTAssertFalse(capture.recording)
    }
    func testFinalServiceErrorRetainsTheAlreadyTranscribedUtterance() async throws {
        let capture = SearchCaptureFixture(), store = VoiceSearchStore(capture: capture)
        var query: String?
        store.start { query = $0 }; try await wait { store.phase == .listening }
        capture.emit("Eric Clapton", final: false); capture.emit("", final: true)
        XCTAssertEqual(query, "Eric Clapton")
    }
}

@MainActor private final class SearchCaptureFixture: VoiceSearchCapturing {
    var starts = 0, recording = false, keptPlaybackActive = false
    var failure: Error?
    var receive: (@MainActor (String, Bool) -> Void)?
    func start(willCapture: @escaping @MainActor () -> Bool, onText: @escaping @MainActor (String, Bool) -> Void) async throws {
        starts += 1
        if let failure { throw failure }
        keptPlaybackActive = willCapture()
        recording = true; receive = onText
    }
    func stop() { recording = false; receive = nil }
    func emit(_ text: String, final: Bool) { receive?(text, final) }
}
