import XCTest
@preconcurrency import ActivityKit
import ArrifyCore
@testable import Arrify

/// These exercise selection/cleanup in the real coordinator, not OS rendering.
/// Physical music/book cards on iPadOS 27.0.2 remain an acceptance requirement.
final class RemotePresentationCompatibilityTests: XCTestCase {
    @MainActor func testNativePresentationHandlesBothMusicAndAudiobookDiscovery() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, _ in
                native.failure = nil
                await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.kinds, [kind])
                XCTAssertTrue(remote.active)
                XCTAssertNil(remote.error)
                XCTAssertEqual(native.fallbackStops, 0)
            }
        }
    }

    @MainActor func testSystemFailureFallsBackOncePerOwnerContentSessionAfterConfirmedCleanup() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, transport in
                let state = try await api.state()
                await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.fallbackStops, 1)
                XCTAssertFalse(native.active)
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 1, "A legacy retry must not recreate the failed native card")
                // Music lacks metadata; book fallback can attempt only the
                // existing fresh LAN challenge, which this transport rejects.
                let grants = await transport.grants
                XCTAssertEqual(grants, 0, "Fallback must not reuse a failed native authorization")
                await transport.replaceSession()
                await remote.retry(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2, "A new content session can try native presentation again")
                XCTAssertEqual(native.fallbackStops, 2)
            }
        }
    }

    @MainActor func testFallbackCannotPublishWithoutFreshLocalAuthorization() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, transport in
                let activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
                let state = try await api.state()
                let track = try await api.track(1)
                await remote.update(state: state, track: track, destination: "", ownsOutput: false)
                XCTAssertEqual(native.fallbackStops, 1)
                XCTAssertFalse(remote.active)
                let attempts = await transport.legacyAuthorizationAttempts
                XCTAssertEqual(attempts, activitiesEnabled ? 1 : 0,
                               "Enabled fallback must obtain new proof; disabled Live Activities cannot register")
                let grants = await transport.grants
                XCTAssertEqual(grants, 0, "A rejected LAN challenge cannot register a card")
            }
        }
    }

    @MainActor func testUnconfirmedNativeCleanupCannotSelectLegacyPresentation() async throws {
        try await withFixture { remote, native, api, transport in
            native.cleanupConfirmed = false
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertNotNil(remote.error)
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 2, "A failed cleanup must not latch legacy selection")
            XCTAssertEqual(native.fallbackStops, 2)
            let attempts = await transport.legacyAuthorizationAttempts
            XCTAssertEqual(attempts, 0)
        }
    }

    @MainActor func testAuthorizationNetworkProofAndCancellationFailuresDoNotFallBack() async throws {
        for failure in [PresentationFailure.network, .signIn, .owner, .proofExpired, .cancelled, .invalidData] {
            try await withFixture { remote, native, api, transport in
                native.failure = failure
                let state = try await api.state()
                await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2)
                XCTAssertEqual(native.fallbackStops, 0)
                let attempts = await transport.legacyAuthorizationAttempts
                XCTAssertEqual(attempts, 0)
            }
        }
    }

    @MainActor func testLocalOwnershipDuringNativeCleanupCannotStartFallback() async throws {
        try await withFixture { remote, native, api, transport in
            native.holdCleanup = true
            let state = try await api.state()
            let update = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
            try await waitForCleanup(native)
            await remote.update(state: state, track: nil, destination: "", ownsOutput: true)
            XCTAssertTrue(remote.status.contains("This device owns playback"))
            native.releaseCleanup(); await update.value
            XCTAssertFalse(remote.active)
            XCTAssertNil(remote.error)
            XCTAssertTrue(remote.status.contains("This device owns playback"))
            let attempts = await transport.legacyAuthorizationAttempts
            XCTAssertEqual(attempts, 0)
            native.failure = nil
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 2, "Obsolete cleanup must not latch fallback for a later session")
        }
    }

    @MainActor func testCancellationDuringNativeCleanupCannotStartFallback() async throws {
        try await withFixture { remote, native, api, transport in
            native.holdCleanup = true
            let state = try await api.state()
            let update = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
            try await waitForCleanup(native)
            update.cancel(); native.releaseCleanup(); await update.value
            let attempts = await transport.legacyAuthorizationAttempts
            XCTAssertEqual(attempts, 0)
            native.failure = nil
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 2)
            XCTAssertTrue(remote.active)
        }
    }

    @MainActor func testWiFiDepartureAndAutomaticDisableFenceNativeCleanup() async throws {
        for disable in [false, true] {
            try await withFixture { remote, native, api, transport in
                native.holdCleanup = true
                let state = try await api.state()
                let update = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
                try await waitForCleanup(native)
                if disable { remote.automatic = false }
                else { await remote.networkChanged(wifi: false) }
                native.releaseCleanup(); await update.value
                XCTAssertFalse(remote.active)
                XCTAssertNil(remote.error)
                let attempts = await transport.legacyAuthorizationAttempts
                XCTAssertEqual(attempts, 0)
            }
        }
    }

    @MainActor func testDisablingControlsCancelsDiscoveryAndUnblocksLaterRetry() async throws {
        try await withFixture { remote, native, api, transport in
            native.failure = nil
            let state = try await api.state()
            await transport.setHoldDiscovery(true)
            let update = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
            for _ in 0..<100 {
                if await transport.discoveryWaiting { break }
                await Task.yield()
            }
            let waiting = await transport.discoveryWaiting
            XCTAssertTrue(waiting)
            remote.automatic = false
            await update.value
            XCTAssertFalse(remote.connecting)
            XCTAssertFalse(remote.active)
            await transport.setHoldDiscovery(false)
            remote.automatic = true
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertTrue(remote.active)
        }
    }

    @MainActor func testExplicitRetryReusesNativeSessionAndRequestsPresentationAgain() async throws {
        try await withFixture { remote, native, api, _ in
            native.failure = nil
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertFalse(remote.status.contains("controls are active"))
            XCTAssertEqual(native.presentationRetries, 0)
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.presentationRetries, 1)
            XCTAssertEqual(native.updates, 2)
            XCTAssertEqual(native.fallbackStops, 0)
            remote.foregroundEntered()
            XCTAssertEqual(native.presentationRetries, 2)
        }
    }

    @MainActor func testPrimaryFailureRetriesExistingSessionOnlyWhenRequested() async {
        let presentation = RemotePrimaryPresentation()
        var attempts = 0
        let failure: @MainActor () async throws -> Void = {
            attempts += 1; throw URLError(.cannotConnectToHost)
        }
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { false }, isCurrent: { true }, request: failure)
        XCTAssertEqual(presentation.state, .failed)
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { false }, isCurrent: { true }, request: failure)
        XCTAssertEqual(attempts, 1, "Polling must not repeatedly fight for primary presentation")
        presentation.retry()
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { false }, isCurrent: { true }, request: { attempts += 1 })
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(presentation.state, .requested, "A successful request is not proof of a visible card")
    }

    @MainActor func testDeferredPrimaryDoesNotCompeteWithOtherAudioAndCanRecover() async {
        let presentation = RemotePrimaryPresentation()
        var attempts = 0
        var primary = false
        let request: @MainActor () async throws -> Void = { attempts += 1; primary = true }
        await presentation.requestIfEligible(foreground: true, otherAudio: true,
            isPrimary: { primary }, isCurrent: { true }, request: request)
        await presentation.requestIfEligible(foreground: false, otherAudio: false,
            isPrimary: { primary }, isCurrent: { true }, request: request)
        XCTAssertEqual(attempts, 0)
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { primary }, isCurrent: { true }, request: request)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(presentation.state, .primary)
        presentation.retry()
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { primary }, isCurrent: { true }, request: request)
        XCTAssertEqual(attempts, 1, "An already-primary session must not request promotion again")
    }

    @MainActor func testObsoletePrimaryResultCannotPublishSuccess() async {
        let presentation = RemotePrimaryPresentation()
        var current = true
        await presentation.requestIfEligible(foreground: true, otherAudio: false,
            isPrimary: { false }, isCurrent: { current }, request: { current = false })
        XCTAssertEqual(presentation.state, .registered)
    }

    @MainActor func testReplacementListenerWaitsForOlderPublicationToDrain() async throws {
        let transport = HeldPresencePublicationTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let verifier = LocalPeerVerification(monitoring: false)
        let old = Task { await verifier.publishCurrentPresence(api: api, owner: "owner", epoch: 1) }
        for _ in 0..<100 {
            if await transport.waiting { break }
            await Task.yield()
        }
        let waiting = await transport.waiting
        XCTAssertTrue(waiting)
        verifier.stop()
        await verifier.publishCurrentPresence(api: api, owner: "owner", epoch: 2)
        var calls = await transport.calls
        XCTAssertEqual(calls, 1, "Replacement publication must not overtake the old POST")
        await transport.release(); await old.value
        await verifier.publishCurrentPresence(api: api, owner: "owner", epoch: 2)
        calls = await transport.calls
        XCTAssertEqual(calls, 2, "Old completion must not mark a replacement generation as recently published")
        verifier.stop()
    }

    @MainActor func testEquivalentPathPreservesProofGenerationAndOldFailureCannotStopNewListener() {
        let verifier = LocalPeerVerification(monitoring: false)
        let first = LocalVerificationPath(usable: true, interfaces: ["wifi"], gateways: ["gateway-a"])
        verifier.applyPath(first)
        let original = verifier.listenerGeneration
        verifier.applyPath(first)
        XCTAssertEqual(verifier.listenerGeneration, original)
        verifier.applyPath(LocalVerificationPath(usable: true, interfaces: ["wifi"], gateways: ["gateway-b"]))
        let replacement = verifier.listenerGeneration
        XCTAssertNotEqual(original, replacement)
        verifier.listenerFailed(generation: original)
        XCTAssertEqual(verifier.listenerGeneration, replacement)
        verifier.applyPath(LocalVerificationPath(usable: false, interfaces: [], gateways: []))
        XCTAssertNotEqual(verifier.listenerGeneration, replacement)
        verifier.stop()
    }

    @MainActor func testCancelledProofDoesNotWaitForBrowseTimeout() async {
        let task = Task { @MainActor in
            try await LocalProofExchange().run(service: "nonexistent-fixture", nonce: String(repeating: "0", count: 64))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor func testInFlightProofCancellationReleasesContinuationWithoutTimeout() async throws {
        let exchange = LocalProofExchange(startBrowser: { _ in })
        let task = Task { @MainActor in
            try await exchange.run(service: "nonexistent-fixture", nonce: String(repeating: "0", count: 64))
        }
        for _ in 0..<100 where !exchange.isWaitingForProof { await Task.yield() }
        XCTAssertTrue(exchange.isWaitingForProof)
        task.cancel()
        for _ in 0..<100 where exchange.isWaitingForProof { await Task.yield() }
        XCTAssertFalse(exchange.isWaitingForProof, "Cancellation must release the browse immediately, not after six seconds")
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testExtensionLeaseTransientFailureNeverExtendsExpiryAndRevocationClearsIt() {
        var lease = RemoteVerificationLease()
        let remaining = lease.confirm(timestamp: 1_000, verifiedUntil: 1_090, started: 10, wall: 2_000, uptime: 15)
        XCTAssertEqual(remaining, 85, "Request latency must reduce the server lease")
        lease.failed(URLError(.timedOut))
        XCTAssertTrue(lease.valid(wall: 2_084, uptime: 99))
        XCTAssertFalse(lease.valid(wall: 2_085, uptime: 99))
        XCTAssertFalse(lease.valid(wall: 2_001, uptime: 100), "Clock rollback cannot extend authorization")
        lease.failed(RemoteMediaHTTPError(status: 403))
        XCTAssertFalse(lease.valid(wall: 2_001, uptime: 16))
        _ = lease.confirm(timestamp: 1_100, verifiedUntil: 1_190, started: 110, wall: 2_100, uptime: 110)
        XCTAssertTrue(lease.valid(wall: 2_101, uptime: 111), "Only a new verified response can restore authorization")
        _ = lease.confirm(timestamp: 1_100, verifiedUntil: .infinity, started: 110, wall: 2_100, uptime: 110)
        XCTAssertFalse(lease.valid(wall: 2_101, uptime: 111))
    }

    func testTransientClassificationDoesNotPreserveRejectedAuthorization() {
        XCTAssertTrue(RemoteMediaFailure.isTransient(URLError(.timedOut)))
        XCTAssertTrue(RemoteMediaFailure.isTransient(RemoteMediaHTTPError(status: 503)))
        XCTAssertTrue(RemoteMediaFailure.isTransient(RemoteMediaHTTPError(status: 429)))
        for status in [400, 401, 403, 404, 409] {
            XCTAssertFalse(RemoteMediaFailure.isTransient(RemoteMediaHTTPError(status: status)))
        }
        XCTAssertFalse(RemoteMediaFailure.isTransient(APIError.signInRequired))
        XCTAssertFalse(RemoteMediaFailure.isTransient(URLError(.badServerResponse)))
        XCTAssertFalse(RemoteMediaFailure.isTransient(CancellationError()))
    }

    @MainActor private func waitForCleanup(_ native: PresentationNativeSession) async throws {
        for _ in 0..<300 where !native.cleanupWaiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(native.cleanupWaiting)
    }

    @MainActor private func withFixture(
        kind: String = "music",
        _ body: @MainActor (RemotePlaybackActivity, PresentationNativeSession, APIClient, PresentationTransport) async throws -> Void
    ) async throws {
        let transport = PresentationTransport(kind: kind)
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let native = PresentationNativeSession()
        let remote = RemotePlaybackActivity(api: api, nativeFactory: { native })
        let automatic = remote.automatic
        remote.automatic = true
        await remote.networkChanged(wifi: true)
        do {
            try await body(remote, native, api, transport)
            native.releaseCleanup(); await remote.stop(); remote.automatic = automatic
        } catch {
            native.releaseCleanup(); await remote.stop(); remote.automatic = automatic
            throw error
        }
    }
}

private enum PresentationFailure: Equatable {
    case system, network, signIn, owner, proofExpired, cancelled, invalidData
    func raise() throws {
        switch self {
        case .system: throw RemotePlaybackPresentationError.unavailable
        case .network: throw URLError(.timedOut)
        case .signIn: throw APIError.signInRequired
        case .owner: throw APIError.rejected(status: 409, code: "owner_changed", message: "Owner changed")
        case .proofExpired: throw APIError.rejected(status: 403, code: "proof_expired", message: "Proof expired")
        case .cancelled: throw CancellationError()
        case .invalidData: throw APIError.invalidResponse
        }
    }
}

@MainActor private final class PresentationNativeSession: RemotePlaybackNativeSession {
    var failure: PresentationFailure? = .system
    var cleanupConfirmed = true
    var holdCleanup = false
    private var cleanupContinuation: CheckedContinuation<Void, Never>?
    var cleanupWaiting: Bool { cleanupContinuation != nil }
    private(set) var active = false
    private(set) var updates = 0
    private(set) var kinds: [String] = []
    private(set) var fallbackStops = 0
    private(set) var presentationRetries = 0
    func requestPresentationRetry() { presentationRetries += 1 }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        updates += 1; kinds.append(discovery.kind)
        active = failure == nil
        try failure?.raise()
    }
    func invalidate() { active = false }
    func stop() async { invalidate() }
    func stopForFallback() async -> Bool {
        fallbackStops += 1
        if holdCleanup { await withCheckedContinuation { cleanupContinuation = $0 } }
        active = false
        return cleanupConfirmed
    }
    func releaseCleanup() {
        holdCleanup = false
        let old = cleanupContinuation; cleanupContinuation = nil; old?.resume()
    }
}

private actor PresentationTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private let kind: String
    private var session = 1
    private var holdDiscovery = false
    private(set) var discoveryWaiting = false
    func setHoldDiscovery(_ hold: Bool) { holdDiscovery = hold }
    private(set) var grants = 0
    private(set) var legacyAuthorizationAttempts = 0
    init(kind: String) { self.kind = kind }
    func replaceSession() { session += 1 }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/native/playback") {
            return HTTPResult(status: 200, data: Data(#"{"partial":false,"position_seconds":0,"server_time":1,"queue_revision":1,"owner_epoch":1,"owner_device_id":"other-owner","intent":1,"playing":false,"observed":"paused","seek_target_seconds":0,"seek_intent":0,"play_id":1,"current_track_id":1,"upcoming_track_ids":[]}"#.utf8))
        }
        if path.hasSuffix("/remote-media/discovery") {
            if holdDiscovery {
                discoveryWaiting = true
                defer { discoveryWaiting = false }
                try await Task.sleep(for: .seconds(60))
            }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: [
                "owner": "other-owner", "epoch": 1, "kind": kind, "session_id": "session-\(session)", "track_id": "1"
            ]))
        }
        if path.hasSuffix("/local-presence") {
            legacyAuthorizationAttempts += 1
            return HTTPResult(status: 403, data: Data(#"{"error":{"code":"proof_unavailable","message":"No fixture LAN proof"}}"#.utf8))
        }
        if path.hasSuffix("/remote-media") || path.hasSuffix("/live-activity") {
            grants += 1
            return HTTPResult(status: 403, data: Data())
        }
        return try await fallback.send(request)
    }
}

private actor HeldPresencePublicationTransport: HTTPTransport {
    let fallback = UITestTransport()
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    var waiting: Bool { continuation != nil }
    func release() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/local-presence") == true {
            calls += 1
            if calls == 1 { await withCheckedContinuation { continuation = $0 } }
            return HTTPResult(status: 200, data: Data(#"{"ok":true}"#.utf8))
        }
        return try await fallback.send(request)
    }
}
