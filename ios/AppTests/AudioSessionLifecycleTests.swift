import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

final class AudioSessionLifecycleTests: XCTestCase {
    func testInactiveDiagnosticsDistinguishMissingContextFromAbsentInterruption() {
        XCTAssertEqual(AudioSessionLifecycleObservation.inactiveDiagnostic(source: .unknown, contextAvailable: false, interruptionReason: nil),
                       "audio-session-context source=unknown context=false interruption=unknown reason=none")
        XCTAssertEqual(AudioSessionLifecycleObservation.inactiveDiagnostic(source: .system, contextAvailable: true, interruptionReason: nil),
                       "audio-session-context source=system context=true interruption=false reason=none")
        XCTAssertEqual(AudioSessionLifecycleObservation.inactiveDiagnostic(source: .system, contextAvailable: true, interruptionReason: 0),
                       "audio-session-context source=system context=true interruption=true reason=0")
    }

    @MainActor func testAppDeactivationDiagnosticsPreserveFailureAndExcludeErrorContents() async throws {
        let log = AudioLifecycleDiagnosticLog()
        let successful = SystemPlaybackAudioSession(activate: {}, deactivate: {}, diagnostic: { log.append($0) })
        try await successful.deactivate()
        let failing = SystemPlaybackAudioSession(activate: {}, deactivate: {
            throw NSError(domain: "private-account-url", code: 41, userInfo: [NSLocalizedDescriptionKey: "private-token"])
        }, diagnostic: { log.append($0) })
        do { try await failing.deactivate(); XCTFail("Deactivation errors must still propagate") }
        catch { XCTAssertEqual((error as NSError).code, 41) }
        XCTAssertEqual(log.values, ["audio-session-deactivation-start source=app", "audio-session-deactivation-finish outcome=success",
                                    "audio-session-deactivation-start source=app", "audio-session-deactivation-finish outcome=failed"])
    }

    @MainActor func testModernObserverUsesOneNotificationFamilyAndRejectsMalformedConsent() async {
        guard #available(iOS 27.0, *) else { return }
        let center = NotificationCenter(), received = LifecycleEvents()
        let diagnostics = AudioLifecycleDiagnosticLog()
        var observation: AudioSessionLifecycleObservation? = AudioSessionLifecycleObservation(center: center, diagnostic: { diagnostics.append($0) }) { received.values.append($0) }
        XCTAssertEqual(observation?.usesModernNotifications, true)
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertTrue(received.values.isEmpty, "Modern systems must not process the legacy interruption too")
        center.post(name: AVAudioSession.didBecomeActiveNotification, object: nil)
        center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
        center.post(name: AVAudioSession.resumptionRecommendationNotification, object: nil)
        center.post(name: AVAudioSession.resumptionRecommendationNotification, object: nil,
                    userInfo: [AVAudioSession.resumptionContextKey: "shouldResume"])
        XCTAssertEqual(received.values, [.active, .inactive(.unknown)])
        XCTAssertEqual(diagnostics.values, ["audio-session-context source=unknown context=false interruption=unknown reason=none"])
        // Apple's contexts cannot be constructed by clients. A string or absent
        // context must never fabricate consent; hardware covers actual contexts.
        observation = nil
        center.post(name: AVAudioSession.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(received.values.count, 2, "Released observations must remove all callbacks")
    }

    @MainActor func testLegacyObserverKeepsOlderSystemSemanticsWithoutModernDuplicates() async {
        let center = NotificationCenter(), received = LifecycleEvents()
        let observation = AudioSessionLifecycleObservation(center: center, mode: .legacy) { received.values.append($0) }
        XCTAssertFalse(observation.usesModernNotifications)
        if #available(iOS 27.0, *) {
            center.post(name: AVAudioSession.didBecomeActiveNotification, object: nil)
            center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
        }
        center.post(name: AVAudioSession.interruptionNotification, object: nil)
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: UInt(999)])
        XCTAssertTrue(received.values.isEmpty)
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                               AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        XCTAssertEqual(received.values, [.inactive(.system), .resumption(shouldResume: true), .resumption(shouldResume: false)])
        withExtendedLifetime(observation) {}
    }
}

@MainActor private final class LifecycleEvents { var values: [AudioSessionLifecycleEvent] = [] }

extension PlaybackTransitionTests {
    @MainActor func testModernRecommendationResumesCachedMusicWithoutLegacyEndOrServerRead() async throws {
        let audio = LifecycleAudioSession()
        let (player, transport) = try await fixture(cachedNext: true, audioSession: audio)
        defer { audio.release(); player.stop(); Task { await transport.releasePoll() } }
        let item = try XCTUnwrap(player.player.currentItem)
        for _ in 0..<500 where player.reconciling { try await Task.sleep(for: .milliseconds(10)) }
        await transport.delayPoll()
        player.handleAudioSessionLifecycle(.inactive(.system))
        player.handleAudioSessionLifecycle(.inactive(.system))
        XCTAssertEqual(player.player.rate, 0)
        let activations = audio.activations
        player.handleAudioSessionLifecycle(.active)
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(audio.activations, activations, "Active notification cannot claim audio focus")
        for _ in 0..<200 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let waiting = await transport.pollWaiting
        XCTAssertTrue(waiting)
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        for _ in 0..<200 where !player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.isPlaying, "A resumption recommendation replaces the missing legacy end")
        XCTAssertTrue(player.player.currentItem === item)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        let stillWaiting = await transport.pollWaiting
        XCTAssertTrue(stillWaiting, "Cached audio must resume before the backend read completes")
        await transport.releasePoll()
    }

    @MainActor func testModernMusicConsentCannotOverridePauseOrRestartAfterStop() async throws {
        let audio = LifecycleAudioSession()
        let (player, _) = try await fixture(cachedNext: true, audioSession: audio)
        defer { audio.release(); player.stop() }
        let item = player.player.currentItem
        player.handleAudioSessionLifecycle(.inactive(.app))
        XCTAssertTrue(player.showsPauseControl, "App deactivation is not a system interruption")
        player.handleAudioSessionLifecycle(.inactive(.system))
        player.handleAudioSessionLifecycle(.resumption(shouldResume: false))
        let activations = audio.activations
        player.handleAudioSessionLifecycle(.active)
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertEqual(audio.activations, activations)
        await player.send("resume")
        player.handleAudioSessionLifecycle(.inactive(.system))
        await player.send("pause")
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertTrue(player.player.currentItem === item)
        player.stop()
        let stopped = audio.activations
        player.handleAudioSessionLifecycle(.active)
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(audio.activations, stopped)
        XCTAssertNil(player.player.currentItem)
    }

    @MainActor func testModernMusicResumeActivationCannotOutlivePauseOrBookHandoff() async throws {
        for handoff in [false, true] {
            let audio = LifecycleAudioSession()
            let (player, _) = try await fixture(cachedNext: true, audioSession: audio)
            defer { audio.release(); player.stop() }
            player.handleAudioSessionLifecycle(.inactive(.system))
            audio.hold = true
            player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
            for _ in 0..<200 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(audio.waiting)
            if handoff { player.suspendForAudiobook() } else { await player.send("pause") }
            audio.release()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertFalse(player.showsPauseControl)
            let activations = audio.activations
            player.handleAudioSessionLifecycle(.active)
            player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertEqual(audio.activations, activations)
        }
    }

    @MainActor func testRepeatedInactiveFencesExplicitMusicActivationAndRemoteOwnership() async throws {
        let audio = LifecycleAudioSession()
        let (player, transport) = try await fixture(cachedNext: true, audioSession: audio)
        defer { audio.release(); player.stop(); Task { await transport.releasePoll() } }
        for _ in 0..<500 where player.reconciling { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.reconciling)
        await transport.delayPoll()
        player.handleAudioSessionLifecycle(.inactive(.system))
        for _ in 0..<200 { if await transport.pollWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let pollWaiting = await transport.pollWaiting
        XCTAssertTrue(pollWaiting, "Hold the older lifecycle read before changing playback ownership")
        audio.hold = true
        let request = Task { await player.send("resume") }
        for _ in 0..<200 where !audio.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(audio.waiting)
        player.handleAudioSessionLifecycle(.inactive(.system))
        audio.release(); await request.value
        XCTAssertEqual(player.player.rate, 0, "A later inactive event invalidates pending explicit activation")
        await transport.setOwner("other-fixture-device")
        await player.reconcile(report: false)
        // The older read captured this device's ownership. Its revision was
        // invalidated above; the overlapping read-only demand must run afterward.
        await transport.releasePoll()
        for _ in 0..<200 where player.ownsOutput { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.ownsOutput)
        let activations = audio.activations
        player.handleAudioSessionLifecycle(.active)
        player.handleAudioSessionLifecycle(.resumption(shouldResume: true))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(audio.activations, activations)
        XCTAssertEqual(player.player.rate, 0)
    }
}

/// Intentionally completes activation even after invalidation, to prove playback
/// checks its own operation/intent fences in addition to the system session lease.
@MainActor final class LifecycleAudioSession: PlaybackAudioSession {
    var activations = 0
    var hold = false
    var waiting = false
    private var continuation: CheckedContinuation<Void, Never>?
    func activate() async throws {
        activations += 1
        if hold { waiting = true; await withCheckedContinuation { continuation = $0 } }
    }
    func deactivate() async throws {}
    func invalidate() {}
    func release() { hold = false; waiting = false; continuation?.resume(); continuation = nil }
}

private final class AudioLifecycleDiagnosticLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ value: String) { lock.lock(); defer { lock.unlock() }; entries.append(value) }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}
