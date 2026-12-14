import Foundation
import Observation
@preconcurrency import Speech
@preconcurrency import AVFoundation

enum VoiceSearchFailure: Error { case microphoneDenied, speechDenied, unavailable, carPlay }
@MainActor protocol VoiceSearchCapturing: AnyObject {
    func start(keepPlaybackActive: Bool, onText: @escaping @MainActor (String, Bool) -> Void) async throws
    func stop()
}
struct VoiceSearchPlaybackLease {
    let active: Bool
    let restore: @MainActor () -> Void
}

/// One user-requested utterance. This never selects media, sends playback
/// commands or persists audio. Siri owns voice input when CarPlay is connected.
@MainActor @Observable final class VoiceSearchStore {
    enum Phase: Equatable { case idle, preparing, listening, denied, unavailable, carPlay, noSpeech }
    private(set) var phase: Phase = .idle
    private(set) var transcript = ""
    var presented = false
    var onCapture: (@MainActor () -> VoiceSearchPlaybackLease)?
    private let capture: any VoiceSearchCapturing
    private let waitForSilence: @MainActor () async throws -> Void
    private let waitForDeadline: @MainActor () async throws -> Void
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var silence: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var restorePlayback: (@MainActor () -> Void)?
    private var deliver: (@MainActor (String) -> Void)?
    private(set) var carPlayConnected = false

    init(capture: any VoiceSearchCapturing = SystemVoiceSearchCapture(),
         waitForSilence: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(1400)) },
         waitForDeadline: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(12)) }) {
        self.capture = capture; self.waitForSilence = waitForSilence; self.waitForDeadline = waitForDeadline
    }
    func setCarPlayConnected(_ connected: Bool) {
        carPlayConnected = connected
        if connected { cancel(); phase = .carPlay }
    }
    func start(deliver: @escaping @MainActor (String) -> Void) {
        cancel(); transcript = ""; presented = true
        guard !carPlayConnected else { phase = .carPlay; return }
        self.deliver = deliver
        phase = .preparing
        let ticket = generation
        task = Task { [weak self] in
            guard let self else { return }
            do {
                // Duck only this app's existing players, and restore their own
                // gain after input. Hardware volume and remote outputs are untouched.
                let playback = onCapture?()
                restorePlayback = playback?.restore
                try await capture.start(keepPlaybackActive: playback?.active == true) { [weak self] text, final in
                    guard let self, self.generation == ticket else { return }
                    self.receive(text, final: final, ticket: ticket)
                }
                guard generation == ticket, !Task.isCancelled else { return }
                phase = .listening
                deadline = Task { [weak self, waitForDeadline] in
                    do { try await waitForDeadline() } catch { return }
                    guard let self, self.generation == ticket else { return }
                    self.finish()
                }
            } catch {
                guard generation == ticket, !Task.isCancelled else { return }
                let denied = (error as? VoiceSearchFailure).map { if case .microphoneDenied = $0 { true } else if case .speechDenied = $0 { true } else { false } } ?? false
                endCapture(); phase = denied ? .denied : .unavailable
            }
        }
    }
    private func receive(_ value: String, final: Bool, ticket: UUID) {
        let text = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        if !text.isEmpty || !final { transcript = text }
        silence?.cancel()
        if final { finish(); return }
        guard !transcript.isEmpty else { return }
        silence = Task { [weak self, waitForSilence] in
            do { try await waitForSilence() } catch { return }
            guard let self, self.generation == ticket else { return }
            self.finish()
        }
    }
    func finish() {
        let text = transcript, callback = deliver
        endCapture()
        guard !text.isEmpty else { phase = .noSpeech; return }
        deliver = nil
        phase = .idle; presented = false
        callback?(text)
    }
    func retry() { if let deliver { start(deliver: deliver) } }
    private func endCapture() {
        generation = UUID()
        capture.stop(); task?.cancel(); task = nil
        silence?.cancel(); silence = nil; deadline?.cancel(); deadline = nil
        restorePlayback?(); restorePlayback = nil
    }
    func cancel() { endCapture(); deliver = nil; phase = .idle; presented = false }
}

/// Owns the microphone only between Start and Stop. The session snapshot is
/// restored only if no subsequent player/call has replaced this capture policy.
@MainActor final class SystemVoiceSearchCapture: VoiceSearchCapturing {
    private var engine: AVAudioEngine?
    private var recognition: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var generation = UUID()
    private var keepPlaybackActive = false
    private var sessionSnapshot: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.RouteSharingPolicy, AVAudioSession.CategoryOptions)?
    func start(keepPlaybackActive: Bool, onText: @escaping @MainActor (String, Bool) -> Void) async throws {
        stop(); let ticket = generation
        self.keepPlaybackActive = keepPlaybackActive
        guard await AVAudioApplication.requestRecordPermission() else { throw VoiceSearchFailure.microphoneDenied }
        guard generation == ticket, !Task.isCancelled else { throw CancellationError() }
        let authorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard authorization == .authorized else { throw VoiceSearchFailure.speechDenied }
        guard generation == ticket, !Task.isCancelled else { throw CancellationError() }
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable else { throw VoiceSearchFailure.unavailable }
        let session = AVAudioSession.sharedInstance()
        sessionSnapshot = (session.category, session.mode, session.routeSharingPolicy, session.categoryOptions)
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .allowAirPlay, .mixWithOthers, .duckOthers])
            try session.setActive(true)
            let engine = AVAudioEngine(), request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.taskHint = .search
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceSearchFailure.unavailable }
            let sink = VoiceSearchBufferSink(request)
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in sink.append(buffer) }
            self.engine = engine; self.request = request
            recognition = recognizer.recognitionTask(with: request) { result, error in
                let text = result?.bestTranscription.formattedString ?? "", final = result?.isFinal == true || error != nil
                Task { @MainActor [weak self] in
                    guard let self, self.generation == ticket else { return }
                    onText(text, final)
                }
            }
            engine.prepare(); try engine.start()
        } catch { stop(); throw error }
    }
    func stop() {
        generation = UUID()
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        engine = nil; request?.endAudio(); recognition?.cancel(); recognition = nil; request = nil
        if let previous = sessionSnapshot {
            sessionSnapshot = nil
            let session = AVAudioSession.sharedInstance()
            if session.category == .playAndRecord, session.mode == .default {
                if !keepPlaybackActive { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
                try? session.setCategory(previous.0, mode: previous.1, policy: previous.2, options: previous.3)
                if keepPlaybackActive { try? session.setActive(true) }
            }
        }
        keepPlaybackActive = false
    }
}

private final class VoiceSearchBufferSink: @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest
    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
    func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
}

#if DEBUG
/// Deterministic UI fixture; excluded from Release/TestFlight and never opens
/// the microphone or invokes Apple's recognition service.
@MainActor final class UITestVoiceSearchCapture: VoiceSearchCapturing {
    private let mode: String
    private var task: Task<Void, Never>?
    init(mode: String) { self.mode = mode }
    func start(keepPlaybackActive: Bool, onText: @escaping @MainActor (String, Bool) -> Void) async throws {
        if mode == "denied" { throw VoiceSearchFailure.speechDenied }
        task = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            onText("Just Like a Pill", true)
        }
    }
    func stop() { task?.cancel(); task = nil }
}
#endif
