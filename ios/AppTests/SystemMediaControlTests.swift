import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
@testable import Arrify

final class SystemMediaControlTests: XCTestCase {
    @MainActor func testQueuedPlaybackStartsCannotSurviveRouteLossBehindCommittedTakeover() async throws {
        for action in ["queue_jump", "next", "previous"] {
            let audio = HeldFirstRouteActivation(); audio.release()
            let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "remote")
            defer { player.stop(); Task { await transport.releaseCommand() } }
            let oldRevision = try XCTUnwrap(player.state?.queueRevision)
            await transport.holdNextCommand("takeover")
            let takeover = Task { await player.send("takeover") }
            try await waitForCommandReceipt(transport)
            XCTAssertFalse(player.ownsOutput, "Takeover committed remotely, but the local snapshot still has the old owner")
            let queued = expectation(description: "Pre-loss \(action) is queued behind Takeover")
            player.onExplicitMusic = { queued.fulfill() }
            let start = Task { await player.send(action, index: 1, revision: oldRevision) }
            await fulfillment(of: [queued], timeout: 3); player.onExplicitMusic = nil
            XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                  previousWasAirPlay: true), "No automatic Pause may target the cached remote owner")
            await transport.releaseCommand(); await takeover.value; await start.value
            await player.reconcile(report: false)
            let blocked = await transport.commands, pauses = await transport.pauses
            XCTAssertEqual(blocked, ["takeover"], "Every pre-loss activation command must stop before activation or POST")
            XCTAssertTrue(pauses.isEmpty)
            XCTAssertEqual(audio.activations, 1)
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertFalse(player.showsPauseControl)
            // The fixture really rejects the obsolete revision with 409. The
            // cancelled queue jump must never get this far and clear permission.
            if action == "queue_jump" {
                var stale = PlaybackCommand(action: action, deviceId: player.deviceId)
                stale.expectedRevision = oldRevision; stale.index = 1
                do { _ = try await player.api.command(stale); XCTFail("An obsolete queue revision must be rejected") }
                catch {
                    guard case APIError.rejected(let status, _, _) = error else { XCTFail("Expected a playback conflict"); throw error }
                    XCTAssertEqual(status, 409)
                }
                await player.reconcile(report: false)
                XCTAssertFalse(player.showsPauseControl)
                XCTAssertEqual(player.player.rate, 0)
            }
            await player.send(action, index: 1)
            XCTAssertTrue(player.showsPauseControl, "A genuinely post-loss explicit request remains usable")
            XCTAssertEqual(audio.activations, 2)
        }
    }

    @MainActor func testQueuedSeekDoesNotGrantPlaybackAfterTakeoverRouteLoss() async throws {
        let audio = HeldFirstRouteActivation(); audio.release()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "remote")
        defer { player.stop(); Task { await transport.releaseCommand() } }
        await transport.holdNextCommand("takeover")
        let takeover = Task { await player.send("takeover") }
        try await waitForCommandReceipt(transport)
        let queued = expectation(description: "Pre-loss seek waits behind Takeover")
        player.onExplicitMusic = { queued.fulfill() }
        let seek = Task { await player.send("seek", seek: 30) }
        await fulfillment(of: [queued], timeout: 3); player.onExplicitMusic = nil
        XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                              previousWasAirPlay: true))
        await transport.releaseCommand(); await takeover.value; await seek.value
        await player.reconcile(report: false)
        let commands = await transport.commands
        XCTAssertEqual(commands, ["takeover", "seek"], "Seeking retains its distinct semantics and is not a new Play")
        XCTAssertEqual(audio.activations, 1)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
    }

    @MainActor func testRouteLossBeforeRetryTaskStartsCancelsItsFallbackResume() async throws {
        let audio = HeldFirstRouteActivation()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local", playing: false)
        defer { audio.release(); player.stop() }
        let stale = expectation(description: "Cancelled Retry must not enter Resume"); stale.isInverted = true
        player.onExplicitMusic = { stale.fulfill() }
        player.retry()
        XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                              previousWasAirPlay: true))
        await fulfillment(of: [stale], timeout: 0.1); player.onExplicitMusic = nil
        let commands = await transport.commands
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(audio.activations, 0)
        XCTAssertFalse(player.showsPauseControl)
        player.retry()
        try await waitForActivation(audio)
        audio.release()
        for _ in 0..<300 {
            if await transport.commands.count == 1, player.showsPauseControl { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let retried = await transport.commands
        XCTAssertEqual(retried, ["resume"])
        XCTAssertTrue(player.showsPauseControl)
    }

    @MainActor func testRemoteActiveSnapshotCannotPromoteToLocalAfterRouteLossDuringStateRead() async throws {
        try await assertRemotePromotionCancelled(lossDuringActivation: false)
    }

    @MainActor func testRemoteActiveSnapshotCannotPromoteToLocalAfterRouteLossDuringActivation() async throws {
        try await assertRemotePromotionCancelled(lossDuringActivation: true)
    }

    @MainActor private func assertRemotePromotionCancelled(lossDuringActivation: Bool) async throws {
        for action in ["play", "resume"] {
            for freshOwner in ["paused", "stale", "unassigned"] {
                let audio = HeldFirstRouteActivation()
                let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "remote")
                defer { audio.release(); player.stop(); Task { await transport.releaseState() } }
                XCTAssertTrue(player.needsTakeover, "The request begins with cached active remote ownership")
                await transport.holdNextState()
                let start = Task { await player.send(action) }
                try await waitForRouteState(transport)
                await transport.setPlayback(owner: freshOwner == "unassigned" ? nil : "other-owner",
                                            current: 1, playing: freshOwner == "stale", active: false)
                if lossDuringActivation {
                    await transport.releaseState()
                    try await waitForActivation(audio)
                    XCTAssertFalse(player.ownsOutput)
                }
                XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                       previousWasAirPlay: true))
                await transport.releaseState(); audio.release(); await start.value
                let blocked = await transport.commands, pauses = await transport.pauses
                XCTAssertTrue(blocked.isEmpty, "The pre-loss request cannot acquire local playback")
                XCTAssertTrue(pauses.isEmpty, "Cancelling potential local playback must not pause the remote owner")
                XCTAssertEqual(audio.activations, lossDuringActivation ? 1 : 0)
                XCTAssertEqual(audio.invalidations, 1)
                XCTAssertEqual(player.player.rate, 0)
                await player.send(action)
                let retried = await transport.commands
                XCTAssertEqual(retried, [action], "Only the later explicit retry reaches the server")
                XCTAssertTrue(player.ownsOutput)
                XCTAssertTrue(player.showsPauseControl)
            }
        }
    }

    @MainActor func testCommittedResumeCancelledByRouteLossCannotResumeThroughReconciliation() async throws {
        try await assertCommittedResumeStaysPaused(lostReceipt: false)
    }

    @MainActor func testCommittedResumeWithLostReceiptCannotResumeThroughReconciliation() async throws {
        try await assertCommittedResumeStaysPaused(lostReceipt: true)
    }

    @MainActor private func assertCommittedResumeStaysPaused(lostReceipt: Bool) async throws {
        let audio = HeldFirstRouteActivation(); audio.release()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local", playing: false)
        defer { player.stop(); Task { await transport.releaseCommand() } }
        let originalIntent = try XCTUnwrap(player.state?.intent)
        await transport.holdNextCommand("resume", fails: lostReceipt)
        let resume = Task { await player.send("resume") }
        try await waitForCommandReceipt(transport)
        XCTAssertEqual(player.state?.playing, false, "The server has committed; its response is still held")
        let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                         previousWasAirPlay: true))
        await transport.releaseCommand(); await resume.value; await route.value
        XCTAssertEqual(player.state?.intent, originalIntent + (lostReceipt ? 0 : 1), "Only a received receipt can be consumed before polling")
        XCTAssertFalse(player.showsPauseControl)
        for _ in 0..<2 {
            await player.reconcile(report: false)
            XCTAssertFalse(player.showsPauseControl, "Polling the same committed Resume cannot clear the route-loss pause")
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertEqual(audio.activations, 1)
        }
        XCTAssertEqual(player.state?.intent, originalIntent + 1, "Consume the confirmed intent without applying its audio")
        XCTAssertEqual(player.state?.playing, true)
        let commands = await transport.commands, pauses = await transport.pauses
        XCTAssertEqual(commands, ["resume"], "No mutation replay or stale-revision automatic Pause")
        XCTAssertTrue(pauses.isEmpty)
        await player.send("resume")
        let retried = await transport.commands
        XCTAssertEqual(retried, ["resume", "resume"])
        XCTAssertTrue(player.showsPauseControl)
        XCTAssertEqual(audio.activations, 2)
    }

    @MainActor func testLaterExplicitResumeQueuedBeforeCancelledReceiptStillWins() async throws {
        let audio = HeldFirstRouteActivation(); audio.release()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local", playing: false)
        defer { player.stop(); Task { await transport.releaseCommand() } }
        await transport.holdNextCommand("resume")
        let old = Task { await player.send("resume") }
        try await waitForCommandReceipt(transport)
        let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                         previousWasAirPlay: true))
        let accepted = expectation(description: "A new post-loss Resume is queued")
        player.onExplicitMusic = { accepted.fulfill() }
        let retry = Task { await player.send("resume") }
        await fulfillment(of: [accepted], timeout: 3); player.onExplicitMusic = nil
        await transport.releaseCommand(); await old.value; await route.value; await retry.value
        await player.reconcile(report: false)
        let commands = await transport.commands, pauses = await transport.pauses
        XCTAssertEqual(commands, ["resume", "resume"])
        XCTAssertTrue(pauses.isEmpty)
        XCTAssertTrue(player.showsPauseControl)
        XCTAssertEqual(audio.activations, 2)
    }

    @MainActor func testRouteLossCancelsQueuedPreLossResumeWithoutReinterpretingInflightReceipt() async throws {
        let audio = HeldFirstRouteActivation(); audio.release()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local", playing: false)
        defer { player.stop(); Task { await transport.releaseCommand() } }
        await transport.holdNextCommand("resume")
        let first = Task { await player.send("resume") }
        try await waitForCommandReceipt(transport)
        let accepted = expectation(description: "A second pre-loss Resume is queued")
        player.onExplicitMusic = { accepted.fulfill() }
        let second = Task { await player.send("resume") }
        await fulfillment(of: [accepted], timeout: 3); player.onExplicitMusic = nil
        let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                         previousWasAirPlay: true))
        await transport.releaseCommand(); await first.value; await second.value; await route.value
        await player.reconcile(report: false)
        let commands = await transport.commands, pauses = await transport.pauses
        XCTAssertEqual(commands, ["resume"], "Both pre-loss requests are cancelled; only the already committed one exists")
        XCTAssertTrue(pauses.isEmpty)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        await player.send("resume")
        let retried = await transport.commands
        XCTAssertEqual(retried, ["resume", "resume"])
        XCTAssertTrue(player.showsPauseControl)
    }

    @MainActor func testNewServerPauseThenResumeRemainsEffectiveAfterCancelledCommittedResume() async throws {
        let audio = HeldFirstRouteActivation(); audio.release()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local", playing: false)
        defer { player.stop(); Task { await transport.releaseCommand() } }
        await transport.holdNextCommand("resume")
        let old = Task { await player.send("resume") }
        try await waitForCommandReceipt(transport)
        let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                                                         previousWasAirPlay: true))
        await transport.releaseCommand(); await old.value; await route.value
        await player.reconcile(report: false)
        XCTAssertFalse(player.showsPauseControl)
        await transport.setPlayback(owner: player.deviceId, current: 1, playing: false, active: false)
        await player.reconcile(report: false)
        await transport.setPlayback(owner: player.deviceId, current: 1, playing: true, active: true)
        await player.reconcile(report: false)
        XCTAssertTrue(player.showsPauseControl, "A genuinely newer explicit server Resume retains existing behavior")
        let commands = await transport.commands
        XCTAssertEqual(commands, ["resume"])
    }

    @MainActor func testFirstLocalActivationRouteLossCancelsRestoreOrTakeoverUntilExplicitRetry() async throws {
        for ownerKind in ["local", "remote", "unassigned"] {
            let audio = HeldFirstRouteActivation()
            let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: ownerKind)
            defer { audio.release(); player.stop() }
            let action = ownerKind == "remote" ? "takeover" : "resume"
            let start = Task { await player.send(action) }
            try await waitForActivation(audio)
            if ownerKind != "remote" {
                XCTAssertFalse(player.showsPauseControl, "Restored permission is not enabled before first activation completes")
            }
            let route = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
            XCTAssertNil(route, "Cancelling an unstarted output must not send a Pause to another owner")
            audio.release(); await start.value
            let blocked = await transport.commands
            XCTAssertTrue(blocked.isEmpty)
            XCTAssertEqual(audio.invalidations, 1)
            XCTAssertEqual(player.player.rate, 0)
            if ownerKind == "remote" {
                XCTAssertTrue(player.hasOtherOutput)
                XCTAssertEqual(player.state?.playing, true, "Cancelling takeover must not pause the remote owner")
            } else { XCTAssertFalse(player.showsPauseControl) }
            await player.send(action)
            let retried = await transport.commands
            XCTAssertEqual(retried, [action])
            XCTAssertEqual(audio.activations, 2)
            XCTAssertTrue(player.showsPauseControl, "A later explicit retry may activate playback")
        }
    }

    @MainActor func testRouteLossDuringFirstLocalStateReadCannotClaimOrResumeOutput() async throws {
        for ownerKind in ["local", "remote", "unassigned"] {
            let audio = HeldFirstRouteActivation(); audio.release()
            let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: ownerKind, readInitialState: false)
            defer { player.stop(); Task { await transport.releaseState() } }
            XCTAssertNil(player.state, "Exercise the first read; known-state Takeover deliberately skips a redundant GET")
            let action = ownerKind == "remote" ? "takeover" : "resume"
            await transport.holdNextState()
            let start = Task { await player.send(action) }
            try await waitForRouteState(transport)
            let route = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
            XCTAssertNil(route)
            await transport.releaseState(); await start.value
            let blocked = await transport.commands
            XCTAssertTrue(blocked.isEmpty)
            XCTAssertEqual(audio.activations, 0)
            XCTAssertEqual(player.player.rate, 0)
            await player.send(action)
            let retried = await transport.commands
            XCTAssertEqual(retried, [action])
            XCTAssertTrue(player.showsPauseControl)
        }
    }

    @MainActor func testSurvivingAirPlayGroupPreservesFirstExplicitActivation() async throws {
        let audio = HeldFirstRouteActivation(); audio.usesAirPlay = true
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local")
        defer { audio.release(); player.stop() }
        let start = Task { await player.send("resume") }
        try await waitForActivation(audio)
        XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true))
        XCTAssertEqual(audio.invalidations, 0)
        audio.release(); await start.value
        let commands = await transport.commands
        XCTAssertEqual(commands, ["resume"])
        XCTAssertTrue(player.showsPauseControl)
    }

    @MainActor func testRouteLossAlsoCancelsExplicitStartQueuedBehindFirstActivation() async throws {
        let audio = HeldFirstRouteActivation()
        let (player, transport) = try await firstStartFixture(audio: audio, ownerKind: "local")
        defer { audio.release(); player.stop() }
        let first = Task { await player.send("resume") }
        try await waitForActivation(audio)
        let accepted = expectation(description: "Second local start is queued")
        player.onExplicitMusic = { accepted.fulfill() }
        let second = Task { await player.send("resume") }
        await fulfillment(of: [accepted], timeout: 3)
        player.onExplicitMusic = nil
        XCTAssertNil(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true))
        audio.release(); await first.value; await second.value
        let blocked = await transport.commands
        XCTAssertTrue(blocked.isEmpty)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(audio.activations, 1)
        await player.send("resume")
        let retried = await transport.commands
        XCTAssertEqual(retried, ["resume"])
    }

    @MainActor private func firstStartFixture(audio: HeldFirstRouteActivation, ownerKind: String, playing: Bool = true, readInitialState: Bool = true) async throws -> (PlaybackCoordinator, RemoteLifecycleTransport) {
        let transport = RemoteLifecycleTransport(), api = try await remoteAPI(transport)
        let player = PlaybackCoordinator(api: api, audioSession: audio, updateLocalPresence: { _, _, _ in })
        await transport.setPlayback(owner: ownerKind == "local" ? player.deviceId : ownerKind == "remote" ? "other-owner" : nil,
                                    current: 1, playing: playing, active: true)
        if readInitialState { await player.reconcile(report: false) }
        return (player, transport)
    }
    @MainActor private func waitForActivation(_ audio: HeldFirstRouteActivation) async throws {
        for _ in 0..<300 {
            if audio.waiting { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("First explicit activation did not reach the held boundary")
        throw URLError(.timedOut)
    }
    @MainActor private func waitForCommandReceipt(_ transport: RemoteLifecycleTransport) async throws {
        for _ in 0..<300 {
            if await transport.commandWaiting { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The mutation did not reach its committed, held-response boundary")
        throw URLError(.timedOut)
    }

    @MainActor func testRouteLossIgnoresRemoteControllerAndPreservesExplicitRemotePause() async throws {
        let (player, transport) = try await routeFixture()
        defer { player.stop() }
        await transport.setPlayback(owner: "other-owner", current: 1, playing: true, active: true)
        await player.reconcile(report: false)
        XCTAssertTrue(player.hasOtherOutput)
        let route = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
        XCTAssertNil(route)
        let before = await transport.pauses
        XCTAssertTrue(before.isEmpty)
        await player.send("pause")
        let after = await transport.pauses
        XCTAssertEqual(after, [false], "An intentional remote Pause remains permitted and nonautomatic")
    }

    @MainActor func testRouteLossIgnoresDisabledMusicAndAudiobookMode() async throws {
        for enabled in [false, true] {
            let (player, transport) = try await routeFixture(enabled: enabled)
            defer { player.stop() }
            if enabled { player.suspendForAudiobook() }
            let before = player.state?.intent
            let route = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
            XCTAssertNil(route)
            let pauses = await transport.pauses
            XCTAssertTrue(pauses.isEmpty)
            XCTAssertEqual(player.state?.intent, before)
        }
    }

    @MainActor func testLocalRouteLossPausesOnceWithServerOwnershipFence() async throws {
        let (player, transport) = try await routeFixture()
        defer { player.stop() }
        // Duplicate system notifications delivered before either task runs must
        // not lose the final route pause or issue two server mutations.
        let first = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
        let second = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.player.rate, 0)
        await first?.value; await second?.value
        let pauses = await transport.pauses
        XCTAssertEqual(pauses, [true], "System route loss must carry the existing automatic owner/epoch fence")
        let fences = await transport.automaticPauseFences
        XCTAssertEqual(fences, [true], "The automatic Pause must name the current device, epoch, and revision")
        XCTAssertEqual(player.state?.playing, false)
    }

    @MainActor func testDelayedRoutePauseCannotTargetChangedOwnerOrNewServerIntent() async throws {
        for changesOwner in [false, true] {
            let (player, transport) = try await routeFixture()
            defer { player.stop(); Task { await transport.releaseState() } }
            await transport.holdNextState()
            let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true))
            try await waitForRouteState(transport)
            await transport.setPlayback(owner: changesOwner ? "new-owner" : player.deviceId, current: 1, playing: true, active: true)
            await transport.releaseState(); await route.value
            let pauses = await transport.pauses
            XCTAssertTrue(pauses.isEmpty, "A stale route event must not pause changed server authority/intent")
        }
    }

    @MainActor func testExplicitResumeSupersedesRoutePauseWhileStateReadIsHeld() async throws {
        let (player, transport) = try await routeFixture()
        defer { player.stop(); Task { await transport.releaseState() } }
        await transport.holdNextState()
        let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true))
        try await waitForRouteState(transport)
        let requested = expectation(description: "Explicit Resume accepted")
        player.onExplicitMusic = { requested.fulfill() }
        let resume = Task { await player.send("resume") }
        await fulfillment(of: [requested], timeout: 3)
        await transport.releaseState()
        await route.value; await resume.value
        let pauses = await transport.pauses
        XCTAssertTrue(pauses.isEmpty)
        XCTAssertTrue(player.showsPauseControl)
        XCTAssertEqual(player.state?.playing, true)
    }

    @MainActor func testDelayedRoutePauseCannotSurviveStopOrAudiobookHandoff() async throws {
        for book in [false, true] {
            let (player, transport) = try await routeFixture()
            defer { player.stop(); Task { await transport.releaseState() } }
            await transport.holdNextState()
            let route = try XCTUnwrap(player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true))
            try await waitForRouteState(transport)
            if book { player.suspendForAudiobook() } else { player.stop() }
            await transport.releaseState(); await route.value
            let pauses = await transport.pauses
            XCTAssertTrue(pauses.isEmpty)
        }
    }

    @MainActor private func routeFixture(enabled: Bool = true) async throws -> (PlaybackCoordinator, RemoteLifecycleTransport) {
        let transport = RemoteLifecycleTransport()
        let api = try await remoteAPI(transport)
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), updateLocalPresence: { _, _, _ in })
        await transport.setPlayback(owner: player.deviceId, current: 1, playing: true, active: true)
        await player.reconcile(report: false)
        if enabled { await player.send("resume") }
        return (player, transport)
    }

    @MainActor private func waitForRouteState(_ transport: RemoteLifecycleTransport) async throws {
        for _ in 0..<300 {
            if await transport.stateWaiting { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Route-loss state read did not enter its controlled suspension")
        throw URLError(.timedOut)
    }

    @MainActor func testLocalTakeoverInvalidatesSuspendedNativeConnectionBeforeSuccessOrFailure() async throws {
        for fails in [false, true] {
            let transport = RemoteLifecycleTransport()
            let api = try await remoteAPI(transport)
            let entered = expectation(description: "Native connection entered")
            let native = HeldRemoteLifecycleSession(entered: { entered.fulfill() }, fails: fails)
            let remote = RemotePlaybackActivity(api: api, nativeFactory: { native })
            let automatic = remote.automatic
            defer { native.release(); remote.automatic = automatic }
            remote.automatic = true
            await remote.networkChanged(wifi: true)
            let state = try await api.state()
            let connection = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
            await fulfillment(of: [entered], timeout: 3)
            XCTAssertFalse(remote.active, "A connection can be unfinished while active is false")

            // This must return while native creation is still held. Local audio
            // must not wait for serialized network/system cleanup to finish.
            await remote.update(state: state, track: nil, destination: "", ownsOutput: true)
            XCTAssertTrue(native.invalidated)
            XCTAssertNil(remote.error)
            XCTAssertFalse(remote.active)
            XCTAssertTrue(remote.status.contains("This device owns playback"))
            let stop1 = Task { await remote.stop() }
            let stop2 = Task { await remote.stop() }
            native.release()
            await connection.value; _ = await stop1.value; _ = await stop2.value
            XCTAssertNil(remote.error, "The old failure cannot overwrite local ownership")
            XCTAssertFalse(remote.active)
            XCTAssertEqual(native.primaryRequests, 0)
            XCTAssertEqual(native.ends, 1, "Repeated stop drains one detached session")
        }
    }

    @MainActor func testLocalTakeoverFencesSuspendedDiscoveryBeforeLegacyOrNativePresentation() async throws {
        for fails in [false, true] {
            let transport = RemoteLifecycleTransport()
            await transport.holdDiscovery(fails: fails)
            let api = try await remoteAPI(transport)
            // No native factory: this exercises the shared discovery boundary
            // used by the real older-OS fallback as well as modern controls.
            let remote = RemotePlaybackActivity(api: api)
            let automatic = remote.automatic
            defer { remote.automatic = automatic; Task { await transport.releaseDiscovery() } }
            remote.automatic = true
            await remote.networkChanged(wifi: true)
            let state = try await api.state()
            let connection = Task { await remote.update(state: state, track: nil, destination: "", ownsOutput: false) }
            for _ in 0..<300 {
                if await transport.discoveryWaiting { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let waiting = await transport.discoveryWaiting
            XCTAssertTrue(waiting)
            await remote.update(state: state, track: nil, destination: "", ownsOutput: true)
            await transport.releaseDiscovery(); await connection.value
            XCTAssertNil(remote.error)
            XCTAssertFalse(remote.active)
            XCTAssertTrue(remote.status.contains("This device owns playback"))
            let registrations = await transport.registrations
            XCTAssertEqual(registrations, 0)
            await remote.stop()
        }
    }

    @MainActor func testDelayedLocalPresenceCannotReapplyObsoleteRemoteOwnership() async throws {
        let transport = RemoteLifecycleTransport()
        let api = try await remoteAPI(transport)
        let native = HeldRemoteLifecycleSession(entered: {}, fails: false)
        let remote = RemotePlaybackActivity(api: api, nativeFactory: { native })
        let automatic = remote.automatic
        remote.automatic = true
        await remote.networkChanged(wifi: true)
        let held = HeldLocalPresence()
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), remoteActivity: remote,
                                         updateLocalPresence: { _, _, ownsOutput in
            if !ownsOutput { await held.wait() }
        })
        defer { held.release(); native.release(); player.stop(); remote.automatic = automatic }
        await player.reconcile(report: false)
        for _ in 0..<300 where !held.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(held.waiting)
        await transport.setPlayback(owner: player.deviceId, current: 1, playing: false, active: true)
        await player.reconcile(report: false)
        XCTAssertTrue(player.ownsOutput)
        XCTAssertTrue(remote.status.contains("This device owns playback"))
        held.release()
        for _ in 0..<50 { await Task.yield() }
        let discovery = await transport.discoveries
        XCTAssertEqual(discovery, 0, "An old remote snapshot cannot reconnect after local takeover")
        XCTAssertEqual(native.updates, 0)
        XCTAssertNil(remote.error)
        await remote.stop()
    }

    @MainActor func testDelayedLocalPresenceCannotStopNewerRemoteOwnership() async throws {
        let transport = RemoteLifecycleTransport()
        let api = try await remoteAPI(transport)
        let entered = expectation(description: "New remote session starts")
        let native = HeldRemoteLifecycleSession(entered: { entered.fulfill() }, fails: false)
        native.release()
        let remote = RemotePlaybackActivity(api: api, nativeFactory: { native })
        let automatic = remote.automatic
        remote.automatic = true
        await remote.networkChanged(wifi: true)
        let held = HeldLocalPresence()
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), remoteActivity: remote,
                                         updateLocalPresence: { _, _, ownsOutput in
            if ownsOutput { await held.wait() }
        })
        defer { held.release(); player.stop(); remote.automatic = automatic }
        await transport.setPlayback(owner: player.deviceId, current: 1, playing: false, active: true)
        await player.reconcile(report: false)
        for _ in 0..<300 where !held.waiting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(held.waiting)
        await transport.setPlayback(owner: "new-owner", current: 1, playing: false, active: true)
        await player.reconcile(report: false)
        await fulfillment(of: [entered], timeout: 3)
        for _ in 0..<300 where !remote.active { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(remote.active)
        held.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(remote.active, "An old local snapshot cannot end the new remote session")
        XCTAssertEqual(native.ends, 0)
        await remote.stop()
        XCTAssertEqual(native.ends, 1)
    }

    @MainActor func testTakeoverOfferIncludesPausedAndStaleOwnersWithoutChangingCommandSemantics() async throws {
        let transport = RemoteLifecycleTransport()
        let api = try await remoteAPI(transport)
        let remote = RemotePlaybackActivity(api: api)
        let automatic = remote.automatic; remote.automatic = false
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), remoteActivity: remote,
                                         updateLocalPresence: { _, _, _ in })
        defer { player.stop(); remote.automatic = automatic }
        XCTAssertFalse(player.offersTakeover)
        let cases: [(String?, Int?, Bool, Bool?, Bool, Bool)] = [
            (nil, 1, false, nil, false, false),
            (player.deviceId, 1, false, true, false, false),
            ("other-owner", nil, false, false, false, false),
            ("other-owner", 1, false, nil, true, false),
            ("other-owner", 1, true, false, true, false),
            ("other-owner", 1, true, true, true, true)
        ]
        for (owner, current, playing, active, offer, needs) in cases {
            await transport.setPlayback(owner: owner, current: current, playing: playing, active: active)
            await player.reconcile(report: false)
            XCTAssertEqual(player.offersTakeover, offer)
            XCTAssertEqual(player.needsTakeover, needs)
        }
        await remote.stop()
    }

    @MainActor private func remoteAPI(_ transport: RemoteLifecycleTransport) async throws -> APIClient {
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        return api
    }
    @MainActor func testPlayingSessionRetriesWhenHandoffBecomesEligibleWithoutNewMetadata() async throws {
        var eligible=false
        var now=100.0
        var requests=0
        var completion: (@Sendable (Bool) -> Void)?
        let player=AVPlayer()
        let controls=PlayerSystemSession(player:player, now:{ now }, canActivate:{ _ in eligible }, activate:{ _, callback in
            requests += 1; completion=callback
        })
        controls.publish([MPMediaItemPropertyTitle:"Music", MPNowPlayingInfoPropertyPlaybackRate:1.0,
                          MPNowPlayingInfoPropertyElapsedPlaybackTime:10.0],playing:true)
        XCTAssertEqual(requests,0,"An ineligible handoff must wait for the system eligibility callback")
        eligible=true
        controls.nowPlayingSessionDidChangeCanBecomeActive(controls.session)
        for _ in 0..<100 where requests==0 { await Task.yield() }
        XCTAssertEqual(requests,1,"The steady metadata gate must not strand activation after an audiobook handoff")
        controls.nowPlayingSessionDidChangeCanBecomeActive(controls.session)
        await Task.yield()
        XCTAssertEqual(requests,1,"Only one activation request may be in flight")
        completion?(false)
        for _ in 0..<100 where requests<2 { await Task.yield() }
        XCTAssertEqual(requests,2,"An eligibility change during a deferred activation must not be lost")
        // The system can switch centers during activation. Completion must restore
        // the latest actual playing rate, without waiting for a new song or seek.
        controls.session.nowPlayingInfoCenter.nowPlayingInfo=nil
        now=103.5
        completion?(true)
        for _ in 0..<100 where controls.info==nil { await Task.yield() }
        XCTAssertEqual(controls.info?[MPMediaItemPropertyTitle] as? String,"Music")
        XCTAssertEqual(controls.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double,1)
        XCTAssertEqual(controls.info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double,13.5,
                       "Delayed activation must not rewind the displayed music clock")
        XCTAssertEqual(player.rate,0,"System activation must never start or change the audio player")
        controls.clear()
    }
    @MainActor func testClearedPausedAndReplacedSessionsCannotReclaimControlsFromLateActivation() async {
        for end in ["clear","pause","replace"] {
            var requests=0
            var completion: (@Sendable (Bool) -> Void)?
            let controls=PlayerSystemSession(player:AVPlayer(),canActivate:{ _ in true },activate:{ _,callback in
                requests += 1; completion=callback
            })
            controls.publish([MPMediaItemPropertyTitle:"Old music",MPNowPlayingInfoPropertyPlaybackRate:1.0],playing:true)
            XCTAssertEqual(requests,1)
            let retired=controls.session
            if end=="clear" { controls.clear() }
            else if end=="pause" {
                controls.publish([MPMediaItemPropertyTitle:"Paused music",MPNowPlayingInfoPropertyPlaybackRate:0.0],playing:false)
            } else { controls.replacePlayer(AVPlayer()) }
            let metadata=controls.info
            completion?(true)
            controls.nowPlayingSessionDidChangeCanBecomeActive(retired)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(requests,1,"A retired or paused session must not request another activation")
            XCTAssertEqual(controls.info?[MPMediaItemPropertyTitle] as? String,metadata?[MPMediaItemPropertyTitle] as? String)
            XCTAssertEqual(controls.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double,metadata?[MPNowPlayingInfoPropertyPlaybackRate] as? Double)
            if end=="clear" { XCTAssertNil(controls.info) }
            controls.clear()
        }
    }
    @MainActor func testReplacementPlayerKeepsCommandsAndMovesSessionBinding() {
        let old=AVPlayer(), replacement=AVPlayer(), other=AVPlayer()
        let controls=PlayerSystemSession(player:old), unrelated=PlayerSystemSession(player:other)
        let previous=controls.session, commands=controls.commands
        commands.playCommand.isEnabled=true
        controls.publish([MPMediaItemPropertyTitle:"Retained book"],playing:false)
        unrelated.publish([MPMediaItemPropertyTitle:"Unrelated"],playing:false)
        XCTAssertTrue(controls.replacePlayer(replacement))
        let rebuilt=controls.session
        XCTAssertFalse(controls.replacePlayer(replacement))
        XCTAssertTrue(controls.session === rebuilt,"Repeated binding must not replace the new session again")
        XCTAssertEqual(controls.session.players.count,1)
        XCTAssertTrue(controls.session.players.first === replacement)
        XCTAssertFalse(controls.commands === commands,"Replacement must retire the old player's command center")
        XCTAssertFalse(commands.playCommand.isEnabled)
        XCTAssertNil(previous.nowPlayingInfoCenter.nowPlayingInfo)
        XCTAssertEqual(controls.info?[MPMediaItemPropertyTitle] as? String,"Retained book")
        XCTAssertFalse(controls.session.isActive,"Rebinding alone must not request system activation")
        XCTAssertTrue(unrelated.session.players.first === other)
        XCTAssertEqual(unrelated.info?[MPMediaItemPropertyTitle] as? String,"Unrelated")
        XCTAssertEqual(old.rate,0); XCTAssertEqual(replacement.rate,0); XCTAssertEqual(other.rate,0)
    }
    @MainActor func testSessionMetadataDoesNotActivateOrAlterEitherPlayer() {
        let music=AVPlayer(), book=AVPlayer()
        let musicControls=PlayerSystemSession(player:music), bookControls=PlayerSystemSession(player:book)
        musicControls.publish([MPMediaItemPropertyTitle:"Music"],playing:false)
        bookControls.publish([MPMediaItemPropertyTitle:"Book"],playing:false)
        XCTAssertEqual(music.rate,0); XCTAssertEqual(book.rate,0)
        XCTAssertNil(music.currentItem); XCTAssertNil(book.currentItem)
        XCTAssertFalse(musicControls.commands === bookControls.commands)
        musicControls.clear()
        XCTAssertNil(musicControls.info)
        XCTAssertEqual(bookControls.info?[MPMediaItemPropertyTitle] as? String,"Book")
        bookControls.clear()
        XCTAssertNil(bookControls.info)
    }
    @MainActor func testClearingAnIdleSessionDoesNotPauseAnotherPlayersAudio() async throws {
        let url=try UITestAudiobookAudio.make(seconds:30)
        defer { try? FileManager.default.removeItem(at:url) }
        let player=AVPlayer(url:url)
        let idle=PlayerSystemSession(player:AVPlayer())
        player.play()
        for _ in 0..<200 where player.timeControlStatus != .playing { try await Task.sleep(for:.milliseconds(20)) }
        let before=player.currentTime().seconds
        idle.publish([MPMediaItemPropertyTitle:"Remote placeholder"],playing:false)
        idle.replacePlayer(AVPlayer())
        idle.clear()
        try await Task.sleep(for:.milliseconds(300))
        XCTAssertGreaterThan(player.currentTime().seconds,before)
        player.pause()
    }
}

@MainActor private final class HeldLocalPresence {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { let value = continuation; continuation = nil; value?.resume() }
}

@MainActor private final class HeldFirstRouteActivation: PlaybackAudioSession {
    private var hold = true
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var activations = 0
    private(set) var invalidations = 0
    var usesAirPlay = false
    var waiting: Bool { continuation != nil }
    func activate() async throws {
        activations += 1
        if hold { await withCheckedContinuation { continuation = $0 } }
    }
    func invalidate() { invalidations += 1 }
    func deactivate() async throws {}
    func release() { hold = false; let value = continuation; continuation = nil; value?.resume() }
}

@MainActor private final class HeldRemoteLifecycleSession: RemotePlaybackNativeSession {
    private let operations = RemoteSessionOperationGate()
    private let entered: () -> Void
    private let fails: Bool
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var generation = UUID()
    private(set) var active = false
    private(set) var invalidated = false
    private(set) var updates = 0
    private(set) var primaryRequests = 0
    private(set) var ends = 0
    init(entered: @escaping () -> Void, fails: Bool) { self.entered = entered; self.fails = fails }
    func update(state: PlaybackState, discovery: APIClient.RemoteMediaDiscovery) async throws {
        let token = generation
        try await operations.run { [self] in
            updates += 1; entered()
            if !released { await withCheckedContinuation { continuation = $0 } }
            if fails { throw URLError(.cannotConnectToHost) }
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            active = true; primaryRequests += 1
        }
    }
    func invalidate() { invalidated = true; generation = UUID() }
    func stop() async {
        invalidate()
        try? await operations.run { [self] in active = false; ends += 1 }
    }
    func release() { released = true; let value = continuation; continuation = nil; value?.resume() }
}

private actor RemoteLifecycleTransport: HTTPTransport {
    private let fallback = UITestTransport()
    private var owner: String? = "other-owner"
    private var current: Int? = 1
    private var playing = false
    private var ownerActive: Bool? = true
    private var epoch = 1
    private var intent = 1
    private var revision = 1
    private var holdState = false
    private var stateContinuation: CheckedContinuation<Void, Never>?
    private var heldCommand: String?
    private var heldCommandFails = false
    private var commandContinuation: CheckedContinuation<Void, Never>?
    private(set) var pauses: [Bool] = []
    private(set) var commands: [String] = []
    private(set) var automaticPauseFences: [Bool] = []
    var stateWaiting: Bool { stateContinuation != nil }
    var commandWaiting: Bool { commandContinuation != nil }
    private var hold = false
    private var fail = false
    private var discoveryContinuation: CheckedContinuation<Void, Never>?
    private(set) var discoveries = 0
    private(set) var registrations = 0
    var discoveryWaiting: Bool { discoveryContinuation != nil }
    func setPlayback(owner: String?, current: Int?, playing: Bool, active: Bool?) {
        if self.owner != owner { epoch += 1 }
        intent += 1; revision += 1
        self.owner = owner; self.current = current; self.playing = playing; self.ownerActive = active
    }
    func holdNextState() { holdState = true }
    func releaseState() { holdState = false; let value = stateContinuation; stateContinuation = nil; value?.resume() }
    func holdNextCommand(_ action: String, fails: Bool = false) { heldCommand = action; heldCommandFails = fails }
    func releaseCommand() { heldCommand = nil; let value = commandContinuation; commandContinuation = nil; value?.resume() }
    func holdDiscovery(fails: Bool) { hold = true; fail = fails }
    func releaseDiscovery() { hold = false; let value = discoveryContinuation; discoveryContinuation = nil; value?.resume() }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/native/playback") {
            var holdResponse = false
            var failResponse = false
            if request.httpMethod == "POST" {
                let input = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
                // Decode Sendable scalars before Boolean autoclosures capture them.
                let device = input["device_id"] as? String
                let expectedRevision = input["expected_revision"] as? Int
                let requestedEpoch = input["owner_epoch"] as? Int
                let takeoverIfInactive = input["takeover_if_inactive"] as? Bool == true
                let automatic = input["automatic"] as? Bool ?? false
                if let action = input["action"] as? String {
                    commands.append(action)
                    if action == "queue_jump", expectedRevision != revision {
                        return HTTPResult(status: 409, data: Data())
                    }
                    holdResponse = heldCommand == action
                    if holdResponse { heldCommand = nil; failResponse = heldCommandFails }
                    if action == "takeover" || (["play", "resume"].contains(action) &&
                       (owner == nil || (owner != device &&
                        takeoverIfInactive && (!playing || ownerActive == false)))) {
                        owner = device; epoch += 1
                    }
                    if action == "pause" {
                        pauses.append(automatic)
                        if automatic {
                            let valid = device == owner &&
                                requestedEpoch == epoch && expectedRevision == revision
                            automaticPauseFences.append(valid)
                            if !valid { return HTTPResult(status: 409, data: Data()) }
                        }
                    }
                    if ["pause", "play", "resume", "takeover", "queue_jump", "next", "previous"].contains(action) {
                        playing = action != "pause"; intent += 1; revision += 1
                        ownerActive = playing
                    }
                    if action == "seek" { intent += 1; revision += 1 }
                }
            } else if holdState {
                holdState = false
                await withCheckedContinuation { stateContinuation = $0 }
            }
            var value: [String: Any] = ["partial": false, "position_seconds": 0, "server_time": 1,
                "queue_revision": revision, "owner_epoch": epoch, "intent": intent, "playing": playing,
                "observed": playing ? "playing" : "paused", "seek_target_seconds": 0, "seek_intent": 0,
                "play_id": 1, "upcoming_track_ids": []]
            value["owner_device_id"] = owner.map { $0 as Any } ?? NSNull()
            value["current_track_id"] = current.map { $0 as Any } ?? NSNull()
            if let ownerActive { value["owner_active"] = ownerActive }
            let response = HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value))
            // Snapshot the exact committed receipt before yielding; a later
            // simulated server action must not rewrite this old response.
            if holdResponse { await withCheckedContinuation { commandContinuation = $0 } }
            if failResponse { throw URLError(.networkConnectionLost) }
            return response
        }
        if path.hasSuffix("/manifest") {
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: [
                "owner_epoch": epoch, "queue_revision": revision, "retry_after_seconds": 1,
                "items": [["track_id": 1, "profile": "original", "state": "queued"]]
            ]))
        }
        if path.hasSuffix("/remote-media/discovery") {
            discoveries += 1
            let value: [String: Any] = ["owner": owner ?? "other-owner", "epoch": epoch,
                                       "kind": "music", "session_id": "fixture-session", "track_id": "1"]
            if hold { await withCheckedContinuation { discoveryContinuation = $0 } }
            if fail { throw URLError(.badServerResponse) }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value))
        }
        if path.hasSuffix("/remote-media") || path.hasSuffix("/local-challenge") || path.hasSuffix("/live-activity") {
            registrations += 1
        }
        return try await fallback.send(request)
    }
}
