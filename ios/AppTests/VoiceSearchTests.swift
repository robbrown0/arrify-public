import XCTest
@preconcurrency import Speech
@preconcurrency import AVFoundation
@preconcurrency import Intents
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
    func testSpeechAuthorizationCallbackCanArriveOffMainAfterGrantAndOnReopen() async {
        // Both calls enter from the UI actor, just like an initial permission
        // response followed by a new launch with authorization already granted.
        for _ in 0..<2 {
            let status = await VoiceSearchCallbacks.authorization { callback in
                DispatchQueue.global(qos: .userInitiated).async { callback(.authorized) }
            }
            XCTAssertEqual(status, .authorized)
        }
    }
    func testSpeechAuthorizationDenialCanArriveOffMain() async {
        let status = await VoiceSearchCallbacks.authorization { callback in
            DispatchQueue.global(qos: .userInitiated).async { callback(.denied) }
        }
        XCTAssertEqual(status, .denied)
    }
    func testSiriAuthorizationUsesTheSameSafeFrameworkQueueBoundary() async {
        let status = await VoiceSearchCallbacks.siriAuthorization { callback in
            DispatchQueue.global(qos: .userInitiated).async { callback(.authorized) }
        }
        XCTAssertEqual(status, .authorized)
    }
    func testRealAudioTapCallbackStaysOnItsFrameworkQueue() async throws {
        let probe = VoiceCallbackProbe()
        let callback = VoiceSearchCallbacks.audioTap { @Sendable buffer in
            probe.record(text: "", final: false, frames: buffer.frameLength)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64)!
            buffer.frameLength = 64
            callback(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000))
        }
        try await wait { probe.snapshot != nil }
        XCTAssertEqual(probe.snapshot?.frames, 64)
        XCTAssertEqual(probe.snapshot?.main, false)
    }
    func testRecognitionCompletionCopiesValuesBeforeUIActorDelivery() async throws {
        let probe = VoiceCallbackProbe()
        let callback = VoiceSearchCallbacks.recognition { @Sendable update in
            probe.record(text: update.text, final: update.final, frames: 0)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            callback(nil, NSError(domain: "VoiceSearchTest", code: 1))
        }
        try await wait { probe.snapshot != nil }
        XCTAssertEqual(probe.snapshot?.text, "")
        XCTAssertEqual(probe.snapshot?.final, true)
        XCTAssertEqual(probe.snapshot?.main, false)
    }
}

private final class VoiceCallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (text: String, final: Bool, frames: UInt32, main: Bool)?
    var snapshot: (text: String, final: Bool, frames: UInt32, main: Bool)? {
        lock.lock(); defer { lock.unlock() }; return value
    }
    func record(text: String, final: Bool, frames: UInt32) {
        lock.lock(); defer { lock.unlock() }
        value = (text, final, frames, Thread.isMainThread)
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
