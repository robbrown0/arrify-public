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
