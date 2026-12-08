import XCTest
@preconcurrency import ActivityKit
import ArrifyCore
import NowPlaying
@preconcurrency import Network
@testable import Arrify

private actor StageEvidenceTransport: HTTPTransport {
    private var responses: [Result<HTTPResult, Error>]
    private(set) var actions: [String] = []
    init(_ responses: [Result<HTTPResult, Error>]) { self.responses = responses }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]
        actions.append(body?["action"] ?? "missing")
        guard !responses.isEmpty else { throw URLError(.badServerResponse) }
        return try responses.removeFirst().get()
    }
}

/// These exercise selection/cleanup in the real coordinator, not OS rendering.
/// Physical music/book cards on iPadOS 27.0.2 remain an acceptance requirement.
final class RemotePresentationCompatibilityTests: XCTestCase {
    @MainActor func testOwnerPublicationDiagnosticsCoalesceWithoutThrottlingNetworkRecovery() async throws {
        let transport = RefusedPresencePublicationTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        var now = 100.0
        var records: [RemoteDiagnosticRing.Entry] = []
        let verifier = LocalPeerVerification(monitoring: false, diagnosticNow: { now }, diagnosticRecord: { records.append($0) })
        for _ in 0..<20 { await verifier.publishCurrentPresence(api: api, owner: "PRIVATE_OWNER", epoch: 1) }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.detail?.rejection, .ownerSessionRequired)
        await transport.rejectWith("local_network_required")
        await verifier.publishCurrentPresence(api: api, owner: "PRIVATE_OWNER", epoch: 1)
        XCTAssertEqual(records.count, 2, "A changed refusal must remain visible inside the diagnostic cooldown")
        now += 10
        await verifier.publishCurrentPresence(api: api, owner: "PRIVATE_OWNER", epoch: 1)
        XCTAssertEqual(records.count, 3)
        verifier.stop()
        await verifier.publishCurrentPresence(api: api, owner: "PRIVATE_OWNER", epoch: 2)
        XCTAssertEqual(records.count, 4, "A replacement listener generation has independent diagnostic state")
        let calls = await transport.calls
        XCTAssertEqual(calls, 23, "Diagnostic coalescing must not change existing publication retry admission")
        XCTAssertTrue(records.allSatisfy { $0.stage == .ownerPublication && $0.failure == .authorization })
        let exported = String(decoding: RemoteDiagnosticRing.encode(records, now: Date().timeIntervalSince1970), as: UTF8.self)
        XCTAssertFalse(exported.contains("PRIVATE_OWNER")); XCTAssertFalse(exported.contains("fixture.invalid"))
    }
    func testListenerNetworkErrorBridgingNeverExportsArbitraryDomainOrDescription() {
        for error in [NWError.posix(.EPERM), NWError.tls(-9807)] {
            let bridged = error as NSError
            let detail = RemoteDiagnosticRing.ErrorDetail(error)
            switch bridged.domain {
            case NSPOSIXErrorDomain: XCTAssertEqual(detail.domain, .posix); XCTAssertEqual(detail.code, bridged.code)
            case "NSOSStatusErrorDomain": XCTAssertEqual(detail.domain, .osStatus); XCTAssertEqual(detail.code, bridged.code)
            default: XCTAssertNil(detail.domain); XCTAssertNil(detail.code)
            }
        }
    }
    @MainActor func testExtensionChallengeFailureCapturesExactCodeAndNeverAttemptsProofOrRetry() async throws {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_POLICY"])
        let error = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSUnderlyingErrorKey: underlying])
        let transport = StageEvidenceTransport([.failure(error)])
        let access = RemoteMediaAccess(id: "PRIVATE_ID", endpoint: "https://192.168.1.6", grant: "PRIVATE_GRANT",
                                      expires: Date().addingTimeInterval(3600).timeIntervalSince1970, scope: "PRIVATE_SCOPE")
        var records: [RemoteDiagnosticRing.Entry] = [], proofs = 0
        let client = RemoteMediaClient(id: access.id, transport: transport, loadAccess: { _ in access },
            process: .remoteExtension, exchangeProof: { _, _ in proofs += 1; return "PRIVATE_PROOF" }, record: { records.append($0) })
        do { _ = try await client.read(); XCTFail("Challenge must fail before proof") }
        catch { XCTAssertTrue((error as NSError).domain == NSURLErrorDomain) }
        XCTAssertEqual(proofs, 0)
        let actions = await transport.actions; XCTAssertEqual(actions, ["challenge"])
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.stage, .challenge)
        XCTAssertEqual(records.first?.detail?.domain, .url); XCTAssertEqual(records.first?.detail?.code, -1009)
        XCTAssertEqual(records.first?.detail?.underlyingDomain, .posix); XCTAssertEqual(records.first?.detail?.underlyingCode, 1)
        XCTAssertEqual(records.first?.detail?.endpointKind, .privateAddress)
        let exported = String(decoding: RemoteDiagnosticRing.encode(records, now: Date().timeIntervalSince1970), as: UTF8.self)
        for secret in ["PRIVATE", "192.168", access.id, access.grant, access.scope] { XCTAssertFalse(exported.contains(secret)) }
    }
    @MainActor func testExtensionHttpRejectionRetainsOnlyAllowlistedCodeAndStatus() async throws {
        let access = stageEvidenceAccess()
        let transport = StageEvidenceTransport([.success(.init(status: 403,
            data: Data(#"{"error":{"code":"local_network_required","message":"PRIVATE_MESSAGE","request_id":"PRIVATE_ID"}}"#.utf8)))])
        var records: [RemoteDiagnosticRing.Entry] = []
        let client = RemoteMediaClient(id: access.id, transport: transport, loadAccess: { _ in access },
            exchangeProof: { _, _ in XCTFail("HTTP rejection cannot grant proof"); return "PRIVATE_PROOF" }, record: { records.append($0) })
        do { _ = try await client.read(); XCTFail("HTTP rejection must propagate") }
        catch { XCTAssertEqual((error as? RemoteMediaHTTPError)?.status, 403) }
        XCTAssertEqual(records.first?.detail?.httpStatus, 403)
        XCTAssertEqual(records.first?.detail?.rejection, .localNetworkRequired)
        let exported = String(decoding: RemoteDiagnosticRing.encode(records, now: Date().timeIntervalSince1970), as: UTF8.self)
        XCTAssertFalse(exported.contains("PRIVATE")); XCTAssertFalse(exported.contains("private.example"))
    }
    @MainActor func testTypedAppleFailuresDoNotInferTheirMeaningFromNumericCode() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires the native NowPlaying SDK") }
        XCTAssertEqual(NativeRemoteControls.diagnosticFailure(RemoteMediaSessionError.internalFailure), .systemInternal)
        XCTAssertEqual(NativeRemoteControls.diagnosticFailure(RemoteMediaSessionError.invalidAttributes), .invalidData)
        XCTAssertEqual(NativeRemoteControls.diagnosticFailure(NSError(domain: "PRIVATE", code: 0)), .other)
        XCTAssertEqual(NativeRemoteControls.diagnosticFailure(CancellationError()), .cancelled)
    }
    @MainActor func testSetupFailureAndCleanupFailureKeepSeparateStagesAndOriginalError() async throws {
        let root = NSError(domain: "PRIVATE_ROOT", code: 87654321, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_TITLE"])
        let cleanup = URLError(.timedOut)
        let transport = StageEvidenceTransport([
            .success(.init(status: 200, data: Data(#"{"nonce":"PRIVATE_NONCE","service":"PRIVATE_SERVICE"}"#.utf8))),
            .failure(root), .failure(cleanup)
        ])
        let access = stageEvidenceAccess()
        var records: [RemoteDiagnosticRing.Entry] = []
        var removed = false
        let client = RemoteMediaClient(id: access.id, transport: transport,
            loadAccess: { _ in access }, removeAccess: { _ in removed = true }, process: .remoteExtension,
            exchangeProof: { _, _ in "PRIVATE_PROOF" }, record: { records.append($0) })
        do { _ = try await client.read(); XCTFail("The original read must fail") }
        catch { XCTAssertTrue((error as NSError) === root) }
        await client.end()
        XCTAssertTrue(removed)
        XCTAssertEqual(records.map(\.stage), [.read, .end, .end])
        XCTAssertEqual(records.map(\.failure), [.other, .timeout, nil])
        XCTAssertTrue(records.allSatisfy { $0.process == .remoteExtension })
        XCTAssertEqual(records.map(\.action), [.read, .end, nil])
        let actions = await transport.actions
        XCTAssertEqual(actions, ["challenge", "read", "end"])
        let encoded = String(decoding: RemoteDiagnosticRing.encode(records, now: Date().timeIntervalSince1970), as: UTF8.self)
        for secret in ["PRIVATE_", access.grant, access.endpoint, access.id, "87654321"] {
            XCTAssertFalse(encoded.contains(secret), "Only closed diagnostic metadata may persist")
        }
    }
    @MainActor func testMalformedRegistrationAndRejectedChallengeHaveDistinctEvidence() async throws {
        for (status, token, expectedStage, expectedAction, expectedFailure) in [
            (401, false, RemoteDiagnosticRing.Stage.challenge, RemoteDiagnosticRing.Action.challenge, RemoteDiagnosticRing.Failure.authorization),
            (200, true, .responseDecode, .register, .decoding)
        ] {
            var responses: [Result<HTTPResult, Error>] = []
            if token { responses.append(.success(.init(status: 200, data: Data(#"{"nonce":"PRIVATE_NONCE","service":"PRIVATE_SERVICE"}"#.utf8)))) }
            responses.append(.success(.init(status: status, data: Data("malformed PRIVATE_RESPONSE".utf8))))
            let transport = StageEvidenceTransport(responses)
            let access = stageEvidenceAccess()
            var records: [RemoteDiagnosticRing.Entry] = []
            let client = RemoteMediaClient(id: access.id, transport: transport,
                loadAccess: { _ in access }, removeAccess: { _ in },
                exchangeProof: { _, _ in "PRIVATE_PROOF" }, record: { records.append($0) })
            do { _ = try await client.read(token: token ? "PRIVATE_TOKEN" : nil); XCTFail("Must fail") }
            catch { }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.stage, expectedStage)
            XCTAssertEqual(records.first?.action, expectedAction)
            XCTAssertEqual(records.first?.failure, expectedFailure)
        }
    }
    @MainActor func testGrantReplacementAfterResponseRemainsCancellationWithoutProofOrRetry() async throws {
        let access = stageEvidenceAccess()
        let replacement = RemoteMediaAccess(id: access.id, endpoint: access.endpoint, grant: "REPLACEMENT",
            expires: access.expires, scope: access.scope)
        let transport = StageEvidenceTransport([.success(.init(status: 200,
            data: Data(#"{"nonce":"PRIVATE_NONCE","service":"PRIVATE_SERVICE"}"#.utf8)))])
        var loads = 0, proofs = 0
        var records: [RemoteDiagnosticRing.Entry] = []
        let client = RemoteMediaClient(id: access.id, transport: transport,
            loadAccess: { _ in loads += 1; return loads == 1 ? access : replacement }, removeAccess: { _ in },
            exchangeProof: { _, _ in proofs += 1; return "PRIVATE_PROOF" }, record: { records.append($0) })
        do { _ = try await client.read(); XCTFail("Replacement must invalidate response") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(proofs, 0)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.stage, .grantLoad)
        XCTAssertEqual(records.first?.action, .challenge)
        XCTAssertEqual(records.first?.failure, .cancelled)
        let actions = await transport.actions
        XCTAssertEqual(actions, ["challenge"])
    }
    @MainActor private func stageEvidenceAccess() -> RemoteMediaAccess {
        .init(id: "PRIVATE_SESSION", endpoint: "https://private.example.invalid", grant: "PRIVATE_GRANT",
              expires: Date().addingTimeInterval(3600).timeIntervalSince1970, scope: "PRIVATE_SCOPE")
    }
    @MainActor func testVaultNetworkProofAndStateFailuresAreNotCollapsedIntoCleanup() async throws {
        let access = stageEvidenceAccess()
        let challenge = HTTPResult(status: 200, data: Data(#"{"nonce":"PRIVATE_NONCE","service":"PRIVATE_SERVICE"}"#.utf8))
        let invalidState = HTTPResult(status: 200, data: Data(#"{"id":"WRONG_PRIVATE_ID","owner":"owner","epoch":1,"trackID":"1","title":"PRIVATE_TITLE","artist":"PRIVATE_ARTIST","album":"","destination":"PRIVATE_DEVICE","playing":true,"position":0,"duration":200,"timestamp":2000000}"#.utf8))
        for (scenario, stage, failure) in [
            (0, RemoteDiagnosticRing.Stage.grantLoad, RemoteDiagnosticRing.Failure.authorization),
            (1, .challenge, .timeout), (2, .localProof, .other), (3, .stateValidation, .invalidData)
        ] {
            let responses: [Result<HTTPResult, Error>] = scenario == 1 ? [.failure(URLError(.timedOut))]
                : scenario == 3 ? [.success(challenge), .success(invalidState)] : [.success(challenge)]
            let transport = StageEvidenceTransport(responses)
            var records: [RemoteDiagnosticRing.Entry] = []
            let client = RemoteMediaClient(id: access.id, transport: transport,
                loadAccess: { _ in
                    if scenario == 0 { throw URLError(.userAuthenticationRequired) }
                    return access
                }, removeAccess: { _ in }, exchangeProof: { _, _ in
                    if scenario == 2 { throw NSError(domain: "PRIVATE_PROOF", code: 0) }
                    return "PRIVATE_PROOF"
                }, record: { records.append($0) })
            do { _ = try await client.read(); XCTFail("Injected boundary must fail") }
            catch { }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.stage, stage)
            XCTAssertEqual(records.first?.failure, failure)
            let actions = await transport.actions
            XCTAssertEqual(actions.count, scenario == 0 ? 0 : scenario == 3 ? 2 : 1)
        }
    }
    @MainActor func testLocalRestoreOverlapsRemoteCleanupButSignOutDrainsBeforeNewLogin() async throws {
        try await withFixture { remote, native, api, transport in
            native.failure = nil; native.holdRestoration = true
            let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), audioLifecycle: .legacy,
                                             remoteActivity: remote, monitorNetwork: false)
            defer { native.releaseRestoration(); player.stop() }
            let previousRuntime = RemoteControlRuntime.api
            defer { RemoteControlRuntime.api = previousRuntime }
            let model = AppModel(api: api, playback: player)
            let restored = expectation(description: "Local restore returns while remote cleanup is held")
            var finished = false
            let restoration = Task { await model.restore(); finished = true; restored.fulfill() }
            await fulfillment(of: [restored], timeout: 3)
            if !finished { native.releaseRestoration() }
            await restoration.value
            for _ in 0..<200 where !native.restorationWaiting { await Task.yield() }
            XCTAssertTrue(native.restorationWaiting)
            XCTAssertTrue(model.signedIn)
            for _ in 0..<200 where player.state == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(player.state, "The actual local state request must complete before remote cleanup")
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 0, "A new remote session still waits for restoration cleanup")
            remote.beginRestoringForSession()
            XCTAssertEqual(native.restorations, 1, "Repeated restoration joins the owned cleanup")

            var signedOut = false
            let signOut = Task { await model.logout(); signedOut = true }
            for _ in 0..<200 where model.signedIn { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.signedIn)
            for _ in 0..<200 { if await transport.revocations > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
            let revocations = await transport.revocations
            XCTAssertEqual(revocations, 1, "Server revocation must proceed while old remote cleanup is held")
            XCTAssertFalse(signedOut, "Sign-out must retain the remote restoration drain barrier")
            await model.login(username: "fixture", password: "fixture")
            XCTAssertFalse(model.signedIn, "A new account cannot enter while old remote cleanup is pending")
            XCTAssertTrue(native.restorationWaiting)
            native.releaseRestoration()
            await signOut.value
            XCTAssertTrue(signedOut)
            // Keep the new account's cleanup owned while testing its join.
            // Login deliberately does not await remote restoration, and its
            // other asynchronous work may let a fast cleanup finish first.
            native.holdRestoration = true
            await model.login(username: "fixture", password: "fixture")
            XCTAssertTrue(model.signedIn)
            player.stop()
            for _ in 0..<200 where !native.restorationWaiting { await Task.yield() }
            XCTAssertTrue(native.restorationWaiting)
            let joinedRestoration = Task { await remote.restoreForSession() }
            await Task.yield()
            XCTAssertEqual(native.restorations, 2, "Joining the admitted account's held cleanup must not start another restoration")
            await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 0, "The new account cannot create controls before its own cleanup drains")
            native.releaseRestoration()
            await joinedRestoration.value
            await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.restorations, 2, "Each admitted account lifecycle restores its own remote sessions")
            XCTAssertEqual(native.updates, 1, "Remote creation becomes eligible only after the old barrier drains")
        }
    }

    @MainActor func testNetworkPolicyAndLocalReconciliationDoNotWaitForRemoteStop() async throws {
        try await withFixture { remote, native, api, _ in
            native.failure = nil
            await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
            XCTAssertTrue(native.active)
            native.holdStop = true
            let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), audioLifecycle: .legacy,
                                             remoteActivity: remote, monitorNetwork: false)
            defer { native.releaseStop(); player.stop() }
            player.start()
            player.receiveNetworkPath(.init(satisfied: true, wifi: false, path: .init(.cellular, expensive: true)))
            XCTAssertFalse(remote.wifiAvailable)
            XCTAssertEqual(player.resilience.path.interface, .cellular)
            for _ in 0..<200 where !native.stopWaiting { await Task.yield() }
            XCTAssertTrue(native.stopWaiting)
            let latest = expectation(description: "Latest Wi-Fi callback reconciles despite held remote cleanup")
            player.onNetworkAvailable = { if player.resilience.path.interface == .wifi { latest.fulfill() } }
            player.receiveNetworkPath(.init(satisfied: true, wifi: true, path: .init(.wifi, constrained: true)))
            XCTAssertTrue(remote.wifiAvailable)
            XCTAssertTrue(player.resilience.path.constrained)
            XCTAssertFalse(player.cache.plan.allowDownloads, "Low Data Mode takes effect without waiting for teardown")
            await fulfillment(of: [latest], timeout: 3)
            XCTAssertTrue(native.stopWaiting)
            native.releaseStop()
            await remote.stop()
            XCTAssertEqual(player.resilience.path.interface, .wifi, "The older cellular callback cannot overwrite the newer path")
            XCTAssertTrue(player.resilience.path.constrained)
        }
    }

    @MainActor func testPathInvalidationDrainsAcrossStopAndNewLifecycleWithoutPublishingStaleWork() async throws {
        let transport = PresentationTransport(kind: "music")
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let entered = expectation(description: "Old route invalidation is suspended")
        let invalidations = HeldPathInvalidation(entered: { entered.fulfill() })
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), audioLifecycle: .legacy,
            monitorNetwork: false, invalidateNetwork: { await invalidations.run() })
        defer { player.stop(); Task { await invalidations.release() } }
        player.start()
        let initial = expectation(description: "Initial path processed")
        player.onNetworkAvailable = { initial.fulfill() }
        let wifi = PlaybackNetworkSnapshot(satisfied: true, wifi: true, path: .init(.wifi))
        player.receiveNetworkPath(wifi)
        await fulfillment(of: [initial], timeout: 3)
        player.onNetworkAvailable = { XCTFail("An obsolete callback must not publish readiness") }
        // Identical advisory flags still represent a real callback (for example
        // VPN/gateway change), so they must trigger route invalidation.
        player.receiveNetworkPath(wifi)
        await fulfillment(of: [entered], timeout: 3)
        player.receiveNetworkPath(.init(satisfied: true, wifi: false, path: .init(.cellular)))
        player.stop(); player.start()
        let replacement = expectation(description: "Replacement lifecycle runs after old actor work drains")
        player.onNetworkAvailable = { replacement.fulfill() }
        player.receiveNetworkPath(.init(satisfied: true, wifi: false, path: .init(.wired)))
        player.receiveNetworkPath(.init(satisfied: true, wifi: false, path: .init(.wired)))
        let held = await invalidations.calls
        XCTAssertEqual(held, 1)
        XCTAssertEqual(player.resilience.path.interface, ResiliencePath.Interface.wired)
        await invalidations.release()
        await fulfillment(of: [replacement], timeout: 3)
        let maximum = await invalidations.maximumActive
        let calls = await invalidations.calls
        XCTAssertEqual(calls, 2, "Replacement invalidation runs only after the old operation drains")
        XCTAssertEqual(maximum, 1)
        XCTAssertEqual(player.resilience.path.interface, ResiliencePath.Interface.wired)
    }

    @MainActor func testNewPathInvalidationDoesNotQueueBehindHeldPlaybackReconciliation() async throws {
        let transport = PresentationTransport(kind: "music")
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let invalidations = HeldPathInvalidation(entered: {})
        await invalidations.release()
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), audioLifecycle: .legacy,
            monitorNetwork: false, invalidateNetwork: { await invalidations.run(); await api.networkChanged() })
        defer { player.stop(); Task { await transport.releasePlayback() } }
        player.start()
        // First finish the ordinary poll. The held request below must belong
        // to path-triggered reconciliation, so this fails if its worker awaits it.
        for _ in 0..<200 where !player.serverConnection.connected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.serverConnection.connected)
        await transport.setHoldPlayback(true)
        let initial = expectation(description: "Initial network callback starts path reconciliation")
        player.onNetworkAvailable = { initial.fulfill() }
        player.receiveNetworkPath(.init(satisfied: true, wifi: true, path: .init(.wifi)))
        await fulfillment(of: [initial], timeout: 3)
        for _ in 0..<200 { if await transport.playbackWaiting { break }; try await Task.sleep(for: .milliseconds(10)) }
        let held = await transport.playbackWaiting
        XCTAssertTrue(held)
        let changed = expectation(description: "Changed route invalidates before old playback read completes")
        player.onNetworkAvailable = { changed.fulfill() }
        player.receiveNetworkPath(.init(satisfied: true, wifi: false, path: .init(.cellular, constrained: true)))
        await fulfillment(of: [changed], timeout: 3)
        let stillHeld = await transport.playbackWaiting, invalidationCount = await invalidations.calls
        XCTAssertTrue(stillHeld, "The test must keep the real playback GET suspended through route invalidation")
        XCTAssertEqual(invalidationCount, 1)
        XCTAssertFalse(player.cache.plan.allowDownloads)
        XCTAssertEqual(player.resilience.path.interface, ResiliencePath.Interface.cellular)
        await transport.releasePlayback()
    }

    @MainActor func testOldRemoteEndCannotSendOrDeleteAReplacementGrant() async throws {
        let old = RemoteMediaAccess(id: "same-id", endpoint: "https://fixture.invalid", grant: "old-grant",
                                    expires: Date().addingTimeInterval(3600).timeIntervalSince1970, scope: "old-scope")
        let replacement = RemoteMediaAccess(id: old.id, endpoint: old.endpoint, grant: "new-grant", expires: old.expires, scope: "new-scope")
        let access = ReplacementAccess(old)
        let transport = HeldRemoteEndTransport()
        let client = RemoteMediaClient(id: old.id, transport: transport,
                                      loadAccess: { try access.load($0) }, removeAccess: { access.remove($0) })
        let end = Task { await client.end(matching: old) }
        for _ in 0..<200 { if await transport.waiting { break }; await Task.yield() }
        let waiting = await transport.waiting
        XCTAssertTrue(waiting)
        access.current = replacement
        await transport.release(); await end.value
        XCTAssertEqual(access.current, replacement)
        XCTAssertEqual(access.removals, [old], "Cleanup is bound to the old grant, not only its reusable identifier")
        await client.end(matching: old)
        let sent = await transport.grants
        XCTAssertEqual(sent, [old.grant], "An obsolete snapshot cannot send End using the replacement grant")
        XCTAssertEqual(access.current, replacement)
    }

    @MainActor func testNativeRemoteHTTPFailureKeepsStatusInActualExport() async throws {
        let since = Date().timeIntervalSince1970
        try await withFixture { remote, native, api, transport in
            native.failure = .remoteHTTP
            await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
            XCTAssertNotNil(remote.error)
            XCTAssertEqual(native.fallbackStops, 0, "Authorization rejection must not trigger presentation fallback")
            let grants = await transport.grants
            XCTAssertEqual(grants, 0)
            let file = try await PlaybackDiagnostics.writer.export()
            let report = try String(contentsOf: file, encoding: .utf8)
            let recent = report.split(separator: "\n").filter {
                ($0.split(separator: " ").first.flatMap { Double($0) } ?? 0) >= since
            }
            XCTAssertTrue(recent.contains { $0.contains("remote-controls-connect-failed reason=http-403 domain=unknown code=") })
        }
    }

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

    @MainActor func testSystemFailureKeepsFallbackStableUntilOneExplicitNativeRetry() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, transport in
                let state = try await api.state()
                await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.fallbackStops, 1)
                XCTAssertFalse(native.active)
                XCTAssertTrue(remote.needsPresentationRetry, "Settings must expose Retry even after fallback clears the error")
                remote.foregroundEntered()
                for _ in 0..<3 {
                    await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                }
                XCTAssertEqual(native.updates, 1, "Foreground and polling must not repeatedly replace fallback")
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2, "One explicit Retry must retry the same native owner/session")
                XCTAssertEqual(native.fallbackStops, 2)
                XCTAssertTrue(remote.needsPresentationRetry)
                await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2, "A failed explicit Retry must latch fallback again")
                // Music lacks metadata; book fallback can attempt only the
                // existing fresh LAN challenge, which this transport rejects.
                let grants = await transport.grants
                XCTAssertEqual(grants, 0, "Fallback must not reuse a failed native authorization")
                await transport.replaceSession()
                await remote.retry(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 3, "A new content session can try native presentation again")
                XCTAssertEqual(native.fallbackStops, 3)
            }
        }
    }

    @MainActor func testExplicitRetryRecoversNativeControlsWithoutToggleOrOwnerChange() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, transport in
                let state = try await api.state()
                await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 1)
                XCTAssertTrue(remote.needsPresentationRetry)
                native.failure = nil
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2)
                XCTAssertTrue(remote.active)
                XCTAssertNil(remote.error)
                XCTAssertFalse(remote.needsPresentationRetry)
                XCTAssertTrue(remote.automatic)
                XCTAssertEqual(native.fallbackStops, 1)
                let grants = await transport.grants
                XCTAssertEqual(grants, 0, "Retry must not manufacture or reuse fallback authorization")
            }
        }
    }

    @MainActor func testNewOwnerNativeSuccessDoesNotKeepOldFallbackStatusOrRetry() async throws {
        for kind in ["music", "audiobook"] {
            try await withFixture(kind: kind) { remote, native, api, transport in
                await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
                XCTAssertTrue(remote.needsPresentationRetry)
                await transport.replaceOwner()
                native.failure = nil
                await remote.update(state: try await api.state(), track: nil, destination: "", ownsOutput: false)
                XCTAssertEqual(native.updates, 2)
                XCTAssertTrue(remote.active)
                XCTAssertFalse(remote.needsPresentationRetry)
                XCTAssertEqual(remote.status, native.presentationStatus)
            }
        }
    }

    @MainActor func testAlreadyCancelledRetryLeavesFallbackLatched() async throws {
        try await withFixture { remote, native, api, _ in
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            let retry = Task { @MainActor in
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            }
            retry.cancel()
            await retry.value
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 1)
            XCTAssertTrue(remote.needsPresentationRetry)
        }
    }

    @MainActor func testRetryCancelledDuringDiscoveryDoesNotArmLaterNativeAttempt() async throws {
        try await withFixture { remote, native, api, transport in
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            await transport.setHoldDiscovery(true)
            let retry = Task { @MainActor in
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            }
            for _ in 0..<200 {
                if await transport.discoveryWaiting { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let waiting = await transport.discoveryWaiting
            XCTAssertTrue(waiting)
            retry.cancel()
            await retry.value
            await transport.setHoldDiscovery(false)
            XCTAssertNil(remote.error, "Cancellation must not become a connection error")
            XCTAssertTrue(remote.needsPresentationRetry)
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 1)
            XCTAssertEqual(native.fallbackStops, 1)
        }
    }

    @MainActor func testFailedRetryDiscoveryDoesNotArmLaterNativeAttempt() async throws {
        try await withFixture { remote, native, api, transport in
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            await transport.failNextDiscovery()
            await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertTrue(remote.needsPresentationRetry)
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertEqual(native.updates, 1)
            XCTAssertEqual(native.fallbackStops, 1)
        }
    }

    @MainActor func testCancelledDiscoveryPreservesAnExistingNativeSession() async throws {
        try await withFixture { remote, native, api, transport in
            native.failure = nil
            let state = try await api.state()
            await remote.update(state: state, track: nil, destination: "", ownsOutput: false)
            XCTAssertTrue(remote.active)
            XCTAssertTrue(native.active)
            await transport.setHoldDiscovery(true)
            let retry = Task { @MainActor in
                await remote.retry(state: state, track: nil, destination: "", ownsOutput: false)
            }
            for _ in 0..<200 {
                if await transport.discoveryWaiting { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let waiting = await transport.discoveryWaiting
            XCTAssertTrue(waiting)
            retry.cancel()
            await retry.value
            await transport.setHoldDiscovery(false)
            XCTAssertTrue(remote.active, "Cancelling a read must not remove existing controls")
            XCTAssertTrue(native.active, "Existing native authorization must not be torn down by read cancellation")
            XCTAssertNil(remote.error)
            XCTAssertEqual(native.updates, 1)
            XCTAssertEqual(native.fallbackStops, 0)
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

private actor HeldPathInvalidation {
    let entered: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var calls = 0
    private var active = 0
    private(set) var maximumActive = 0
    init(entered: @escaping @Sendable () -> Void) { self.entered = entered }
    func run() async {
        calls += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if calls == 1, !released {
            // Deliberately ignores Task cancellation, like an actor/system
            // operation that has already begun executing its side effect.
            await withCheckedContinuation { continuation = $0; entered() }
        }
    }
    func release() { released = true; let old = continuation; continuation = nil; old?.resume() }
}

@MainActor private final class ReplacementAccess {
    var current: RemoteMediaAccess?
    private(set) var removals: [RemoteMediaAccess] = []
    init(_ value: RemoteMediaAccess) { current = value }
    func load(_ id: String) throws -> RemoteMediaAccess {
        guard let current, current.id == id else { throw CancellationError() }
        return current
    }
    func remove(_ access: RemoteMediaAccess) {
        removals.append(access)
        if current == access { current = nil }
    }
}

private actor HeldRemoteEndTransport: HTTPTransport {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var grants: [String] = []
    var waiting: Bool { continuation != nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        grants.append(request.value(forHTTPHeaderField: "X-Arrify-Control-Grant") ?? "")
        if !released { await withCheckedContinuation { continuation = $0 } }
        return HTTPResult(status: 200, data: Data(#"{"ok":true}"#.utf8))
    }
    func release() { released = true; let old = continuation; continuation = nil; old?.resume() }
}

private enum PresentationFailure: Equatable {
    case system, network, signIn, owner, proofExpired, cancelled, invalidData, remoteHTTP
    func raise() throws {
        switch self {
        case .system: throw RemotePlaybackPresentationError.unavailable
        case .network: throw URLError(.timedOut)
        case .signIn: throw APIError.signInRequired
        case .owner: throw APIError.rejected(status: 409, code: "owner_changed", message: "Owner changed")
        case .proofExpired: throw APIError.rejected(status: 403, code: "proof_expired", message: "Proof expired")
        case .cancelled: throw CancellationError()
        case .invalidData: throw APIError.invalidResponse
        case .remoteHTTP: throw RemoteMediaHTTPError(status: 403)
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
    var holdStop = false
    var holdRestoration = false
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var restorationContinuation: CheckedContinuation<Void, Never>?
    var stopWaiting: Bool { stopContinuation != nil }
    var restorationWaiting: Bool { restorationContinuation != nil }
    private(set) var restorations = 0
    func requestPresentationRetry() { presentationRetries += 1 }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        updates += 1; kinds.append(discovery.kind)
        active = failure == nil
        try failure?.raise()
    }
    func invalidate() { active = false }
    func stop() async {
        invalidate()
        if holdStop { await withCheckedContinuation { stopContinuation = $0 } }
    }
    func discardRestoredSessions(accesses: [RemoteMediaAccess]) async {
        restorations += 1
        if holdRestoration { await withCheckedContinuation { restorationContinuation = $0 } }
    }
    func releaseStop() {
        holdStop = false
        let previous = stopContinuation; stopContinuation = nil; previous?.resume()
    }
    func releaseRestoration() {
        holdRestoration = false
        let previous = restorationContinuation; restorationContinuation = nil; previous?.resume()
    }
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
    private var ownerEpoch = 1
    private var holdDiscovery = false
    private var discoveryFailures = 0
    private(set) var discoveryWaiting = false
    private var holdPlayback = false
    private var playbackContinuation: CheckedContinuation<Void, Never>?
    var playbackWaiting: Bool { playbackContinuation != nil }
    func setHoldPlayback(_ hold: Bool) { holdPlayback = hold }
    func releasePlayback() {
        holdPlayback = false
        let old = playbackContinuation; playbackContinuation = nil; old?.resume()
    }
    func setHoldDiscovery(_ hold: Bool) { holdDiscovery = hold }
    func failNextDiscovery() { discoveryFailures += 1 }
    private(set) var grants = 0
    private(set) var legacyAuthorizationAttempts = 0
    private(set) var revocations = 0
    init(kind: String) { self.kind = kind }
    func replaceSession() { session += 1 }
    func replaceOwner() { ownerEpoch += 1; session += 1 }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/native/sessions/revoke") {
            revocations += 1
            return HTTPResult(status: 200, data: Data(#"{"ok":true}"#.utf8))
        }
        if path.hasSuffix("/native/playback") {
            if holdPlayback, request.httpMethod != "POST" {
                await withCheckedContinuation { playbackContinuation = $0 }
            }
            return HTTPResult(status: 200, data: Data(#"{"partial":false,"position_seconds":0,"server_time":1,"queue_revision":1,"owner_epoch":\#(ownerEpoch),"owner_device_id":"other-owner","intent":1,"playing":false,"observed":"paused","seek_target_seconds":0,"seek_intent":0,"play_id":1,"current_track_id":1,"upcoming_track_ids":[]}"#.utf8))
        }
        if path.hasSuffix("/remote-media/discovery") {
            if discoveryFailures > 0 {
                discoveryFailures -= 1
                throw URLError(.timedOut)
            }
            if holdDiscovery {
                discoveryWaiting = true
                defer { discoveryWaiting = false }
                try await Task.sleep(for: .seconds(60))
            }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: [
                "owner": "other-owner", "epoch": ownerEpoch, "kind": kind, "session_id": "session-\(session)", "track_id": "1"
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

private actor RefusedPresencePublicationTransport: HTTPTransport {
    let fallback = UITestTransport()
    private var code = "owner_session_required"
    private(set) var calls = 0
    func rejectWith(_ value: String) { code = value }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/local-presence") == true {
            calls += 1
            return HTTPResult(status: 403, data: try JSONSerialization.data(withJSONObject:
                ["error": ["code": code, "message": "PRIVATE_MESSAGE"]]))
        }
        return try await fallback.send(request)
    }
}
