import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

@MainActor final class MusicSeekRecoveryTests: XCTestCase {
    func testHeldNextChangesLocalRateAndSendsOnlyOneFinalSeekWithoutSkipping() async throws {
        let (player, transport, file) = try await fixture()
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        let id = player.currentTrackID, play = player.state?.playId, item = player.player.currentItem
        let origin = UUID()
        XCTAssertTrue(player.beginFastForward(origin: origin)); XCTAssertEqual(player.player.rate, 2)
        try await Task.sleep(for: .milliseconds(700))
        let during = await transport.seekCommands
        XCTAssertTrue(during.isEmpty, "A hold must not flood the server with intermediate seeks")
        let end = player.endFastForward(origin: origin); await end?.value
        try await wait { await transport.seekCommands.count == 1 }
        XCTAssertFalse(player.fastForwarding)
        XCTAssertEqual(player.currentTrackID, id); XCTAssertEqual(player.state?.playId, play)
        XCTAssertTrue(player.player.currentItem === item)
        try await wait { player.player.rate == 1 }
    }
    func testPausedHoldMovesLocalPlayheadAndRemainsPausedAfterRelease() async throws {
        let (player, transport, file) = try await fixture()
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        await player.send("pause")
        let before = player.player.currentTime().seconds, origin = UUID()
        XCTAssertTrue(player.beginFastForward(origin: origin))
        try await wait { player.player.currentTime().seconds > before + 1 }
        await player.reconcile(report: false)
        XCTAssertTrue(player.fastForwarding, "An unchanged paused snapshot must not end the local hold")
        XCTAssertEqual(player.player.rate, 0)
        let end = player.endFastForward(origin: origin); await end?.value
        try await wait { await transport.seekCommands.count == 1 }
        XCTAssertEqual(player.player.rate, 0); XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(player.currentTrackID, 1)
    }
    func testCallAndOwnershipLossRetireHoldWithoutResumingOrSeekingReplacement() async throws {
        for interrupted in [true, false] {
            let (player, transport, file) = try await fixture()
            defer { player.stop(); try? FileManager.default.removeItem(at: file) }
            let origin = UUID()
            XCTAssertTrue(player.beginFastForward(origin: origin))
            if interrupted { player.handleAudioSessionLifecycle(.inactive(.system)) }
            else { await transport.setOwner("other-device"); await player.reconcile(report: false) }
            try await wait { !player.fastForwarding }
            XCTAssertNil(player.endFastForward(origin: origin))
            let seeks = await transport.seekCommands
            XCTAssertTrue(seeks.isEmpty); XCTAssertEqual(player.player.rate, 0)
        }
    }
    func testOldPressAndOutOfOrderSystemEndCannotStopNewHold() async throws {
        let (player, _, file) = try await fixture()
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        let first = UUID(), second = UUID()
        XCTAssertTrue(player.beginFastForward(origin: first))
        XCTAssertTrue(player.beginFastForward(origin: second))
        XCTAssertNil(player.endFastForward(origin: first)); XCTAssertTrue(player.fastForwarding)
        let timestamp = ProcessInfo.processInfo.systemUptime + 1
        player.systemFastForward(begin: true, timestamp: timestamp)
        player.systemFastForward(begin: false, timestamp: timestamp - 1)
        XCTAssertTrue(player.fastForwarding)
        player.handleAudioSessionLifecycle(.inactive(.system))
        player.systemFastForward(begin: false, timestamp: timestamp + 1)
        XCTAssertFalse(player.fastForwarding); XCTAssertEqual(player.player.rate, 0)
    }
    func testSystemLikedStateFollowsSameFavoritesAndRetiresOnBookHandoff() async throws {
        let (player, _, file) = try await fixture()
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        let favorites = FavoritesStore(api: player.api)
        player.favorites = favorites
        favorites.onChange = { [weak player] in player?.refreshSystemFavorite() }
        player.refreshSystemFavorite()
        XCTAssertTrue(player.systemSession.commands.likeCommand.isEnabled)
        await favorites.set(1, liked: true)
        XCTAssertTrue(player.systemSession.commands.likeCommand.isActive)
        await favorites.set(1, liked: true)
        XCTAssertTrue(player.systemSession.commands.likeCommand.isActive, "Repeated positive feedback must not unlike a song")
        await favorites.set(1, liked: false)
        XCTAssertFalse(player.systemSession.commands.likeCommand.isActive)
        player.suspendForAudiobook(); player.refreshSystemFavorite()
        XCTAssertFalse(player.systemSession.commands.likeCommand.isEnabled)
    }
    func testHeldCachedPlaybackRemainsLocalDuringNetworkLoss() async throws {
        let (player, transport, file) = try await fixture()
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        let item = try XCTUnwrap(player.player.currentItem), origin = UUID()
        let before = item.currentTime().seconds
        await transport.setNetworkUnavailable(true)
        XCTAssertTrue(player.beginFastForward(origin: origin))
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertGreaterThan(item.currentTime().seconds, before)
        XCTAssertTrue(player.player.currentItem === item); XCTAssertEqual(player.currentTrackID, 1)
        let end = player.endFastForward(origin: origin); await end?.value
        XCTAssertFalse(player.fastForwarding); XCTAssertEqual(player.player.rate, 1)
        XCTAssertTrue(player.player.currentItem === item)
    }
    private func fixture(audio: any PlaybackAudioSession = UITestAudioSession(),
                         seek: @escaping @MainActor (AVPlayer, Double) async -> Bool = { player, target in
                             await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                         }, requested: (@MainActor (URL) -> Void)? = nil,
                         preparedSeek: PlaybackCoordinator.PreparedSeek? = nil) async throws -> (PlaybackCoordinator, CallResumeTransitionTransport, URL) {
        let transport = CallResumeTransitionTransport()
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let file = try UITestAudiobookAudio.make(seconds: 180), bytes = try Data(contentsOf: file)
        await transport.setSize(bytes.count); await transport.setWindowSize(4)
        let cache = AudioCache(download: { url in
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try bytes.write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let coordinator = PlaybackCoordinator(api: api, audioSession: audio, cache: cache,
            makePlayerItem: { url in requested?(url); return AVPlayerItem(url: url.isFileURL ? url : file) }, monitorNetwork: false,
            seekPlayer: seek, preparedSeek: preparedSeek)
        await transport.setOwner(coordinator.deviceId)
        let manifest = try await api.manifest(deviceId: coordinator.deviceId, epoch: 1, profile: "original")
        await cache.fill(manifest, api: api)
        await coordinator.send("resume")
        try await wait { coordinator.playbackProgressConfirmed && coordinator.historyRevision > 0 && !coordinator.reconciling }
        return (coordinator, transport, file)
    }
    private func wait(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The real playback boundary did not complete")
    }

    func testQueuedSeekRejectsChangedTrackAndSameTrackNewPlayBeforePOST() async throws {
        for sameTrack in [false, true] {
            let localSeek = ControlledLoadedSeek()
            let (player, transport, file) = try await fixture(seek: { await localSeek.run($0, target: $1) })
            defer { localSeek.releaseAll(); player.stop(); try? FileManager.default.removeItem(at: file) }
            let original = player.state?.playId
            let retiredItem = try XCTUnwrap(player.player.currentItem)
            await transport.delayFreshPoll()
            let seeking = Task { await player.send("seek", seek: 47) }
            try await wait { await transport.pollWaiting }
            if sameTrack { await transport.replaceSameTrackPlay() } else { await transport.advanceExternally() }
            await transport.releasePoll(); await seeking.value
            let sent = await transport.seekCommands
            XCTAssertTrue(sent.isEmpty, "A slider position captured for a retired play cannot be rebound to fresh state")
            await player.reconcile(report: false)
            if sameTrack { XCTAssertNotEqual(player.state?.playId, original) }
            else { XCTAssertEqual(player.state?.currentTrackId, 2) }
            // Applying fresh state retires the old item and prepares its
            // replacement asynchronously. An absent item's invalid clock does
            // not say whether the stale slider target was applied.
            try await wait {
                player.player.currentItem !== retiredItem &&
                player.player.currentItem?.status == .readyToPlay && player.playbackProgressConfirmed
            }
            let sample = player.player.currentTime().seconds
            XCTAssertTrue(sample.isFinite, "The replacement must reach a usable media clock")
            XCTAssertLessThan(sample, 10, "The replacement must start at its own position, never the stale 47-second target")
            let finalSent = await transport.seekCommands
            XCTAssertTrue(finalSent.isEmpty, "Replacement readiness must not revive the retired server seek")
            XCTAssertTrue(localSeek.requests.isEmpty, "A retired play's seek must not reach the local player either")
            XCTAssertTrue(player.ownsOutput)
            player.stop()
            XCTAssertEqual(player.player.rate, 0); XCTAssertTrue(player.player.items().isEmpty)
            XCTAssertNil(player.state); XCTAssertFalse(player.cache.startupPending)
        }
    }

    func testLatestSeekCheckpointSurvivesLateInterruptedCompletion() async throws {
        let seek = ControlledLoadedSeek()
        let (player, _, file) = try await fixture(seek: { await seek.run($0, target: $1) })
        defer { seek.releaseAll(); player.stop(); try? FileManager.default.removeItem(at: file) }
        await player.send("seek", seek: 27)
        try await wait { seek.requests.count == 1 }
        await player.send("seek", seek: 63)
        try await wait { seek.requests.count == 2 }
        seek.complete(0, result: false)
        await Task.yield()
        XCTAssertEqual(player.position, 63, accuracy: 0.1)
        XCTAssertTrue(player.cache.startupPending)
        await seek.landAndComplete(1)
        try await wait { player.playbackProgressConfirmed && !player.cache.startupPending }
        XCTAssertGreaterThan(player.player.currentTime().seconds, 63.1)
        XCTAssertFalse(player.recovering)
    }

    func testSeekJumpAloneDoesNotReleasePriorityBeforePostTargetClockProgress() async throws {
        let seek = ControlledLoadedSeek(), audio = LifecycleAudioSession()
        var requested: [URL] = []
        let (player, _, file) = try await fixture(audio: audio, seek: { await seek.run($0, target: $1) }, requested: { requested.append($0) })
        defer { audio.release(); seek.releaseAll(); player.stop(); try? FileManager.default.removeItem(at: file) }
        await player.send("seek", seek: 39)
        try await wait { seek.requests.count == 1 }
        player.player.pause(); audio.hold = true
        await seek.landAndComplete(0)
        try await wait { audio.waiting }
        player.checkPlaybackProgress()
        XCTAssertFalse(player.playbackProgressConfirmed, "Seek discontinuity is not audio progress")
        XCTAssertTrue(player.cache.startupPending)
        audio.release()
        // Resume the activation continuation only after this synchronous watchdog
        // observation. A stalled post-seek clock must get one fresh local retry.
        player.checkPlaybackProgress(now: ProcessInfo.processInfo.systemUptime + 9)
        XCTAssertTrue(player.recovering)
        try await wait { player.playbackProgressConfirmed && !player.cache.startupPending }
        XCTAssertGreaterThan(player.player.currentTime().seconds, 39.1)
        XCTAssertEqual(requested.count, 2); XCTAssertEqual(requested.first, requested.last)
    }

    func testPausedSeekCompletesWithoutActivatingOrResumingAudio() async throws {
        let seek = ControlledLoadedSeek(), audio = SeekRecoveryAudio()
        let (player, _, file) = try await fixture(audio: audio, seek: { await seek.run($0, target: $1) })
        defer { seek.releaseAll(); player.stop(); try? FileManager.default.removeItem(at: file) }
        await player.send("pause")
        let activations = audio.activations
        await player.send("seek", seek: 51)
        try await wait { seek.requests.count == 1 }
        await player.reconcile(report: false) // An unchanged paused heartbeat must not cancel the seek.
        await seek.landAndComplete(0)
        try await wait { seek.returned.contains(0) && !player.cache.startupPending }
        XCTAssertEqual(player.player.rate, 0); XCTAssertFalse(player.showsPauseControl)
        XCTAssertEqual(audio.activations, activations)
        XCTAssertEqual(player.position, 51, accuracy: 0.1)
        await player.send("resume")
        try await wait { player.playbackProgressConfirmed }
        XCTAssertGreaterThan(player.player.currentTime().seconds, 51.1)
    }

    func testLateSeekCompletionAfterRouteLossOrOwnershipDepartureCannotResumeAudio() async throws {
        for routeLoss in [false, true] {
            let seek = ControlledLoadedSeek(), audio = SeekRecoveryAudio()
            let (player, transport, file) = try await fixture(audio: audio, seek: { await seek.run($0, target: $1) })
            defer { seek.releaseAll(); player.stop(); try? FileManager.default.removeItem(at: file) }
            let localItem = try XCTUnwrap(player.player.currentItem)
            await player.send("seek", seek: 44)
            try await wait { seek.requests.count == 1 }
            let activations = audio.activations
            if routeLoss {
                let pausing = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue, previousWasAirPlay: true)
                await pausing?.value
            } else {
                await transport.setOwner("different-owner")
                await player.reconcile(report: false)
            }
            seek.complete(0, result: true)
            try await wait { seek.returned.contains(0) }
            await Task.yield()
            player.checkPlaybackProgress()
            XCTAssertEqual(player.player.rate, 0)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.recovering); XCTAssertFalse(player.cache.startupPending)
            if routeLoss {
                XCTAssertTrue(player.ownsOutput)
                XCTAssertFalse(player.showsPauseControl, "Losing the local route requires an explicit new Play")
                XCTAssertEqual(player.state?.playing, false)
                XCTAssertTrue(player.player.currentItem === localItem, "Route loss pauses the owner's prepared item without discarding it")
            } else {
                XCTAssertTrue(player.hasOtherOutput)
                XCTAssertTrue(player.showsPauseControl, "The remote owner remains playing while this device is stopped")
                XCTAssertEqual(player.state?.playing, true)
                XCTAssertTrue(player.player.items().isEmpty, "A controller cannot retain an audible local item")
            }
            XCTAssertEqual(audio.activations, activations)
            XCTAssertEqual(seek.requests.count, 1, "A stale completion cannot initiate another seek")
        }
    }

    func testFalseSeekCompletionRecoversLocalTargetWithoutManifestOrCacheQuarantine() async throws {
        var requested: [URL] = []
        let (player, transport, file) = try await fixture(seek: { _, _ in false }, requested: { requested.append($0) })
        defer { Task { await transport.releaseCurrentManifest() }; player.stop(); try? FileManager.default.removeItem(at: file) }
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 })
        let cached = try XCTUnwrap(player.cache.file(for: media))
        let priorHints = await transport.currentOnlyHints
        let prior = priorHints.filter { $0 }.count
        await transport.holdCurrentManifest()
        await player.send("seek", seek: 72)
        try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > 72.1 && !player.recovering }
        let afterHints = await transport.currentOnlyHints
        let after = afterHints.filter { $0 }.count
        XCTAssertEqual(after, prior, "A healthy local seek retry cannot wait for online manifest work")
        XCTAssertEqual(player.cache.file(for: media), cached)
        XCTAssertEqual(requested.count, 2, "One fresh local item suffices to recover the seek")
        XCTAssertEqual(requested.last, cached)
    }

    func testCompletedButStalledSeekClockRetriesFreshLocalFileAtDesiredTarget() async throws {
        for (initial, target) in [(0.0, 96.0), (90.0, 33.0)] {
            var completed = false
            let (player, transport, file) = try await fixture(seek: { _, _ in completed = true; return true })
            defer { Task { await transport.releaseCurrentManifest() }; player.stop(); try? FileManager.default.removeItem(at: file) }
            if initial > 0 {
                let moved = await player.player.seek(to: CMTime(seconds: initial, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                XCTAssertTrue(moved)
            }
            let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
            let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 }), cached = try XCTUnwrap(player.cache.file(for: media))
            await transport.holdCurrentManifest()
            await player.send("seek", seek: target)
            try await wait { completed }
            XCTAssertFalse(player.playbackProgressConfirmed, "A completed callback at the old clock is not target progress")
            try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > target + 0.1 && !player.recovering }
            XCTAssertLessThan(player.player.currentTime().seconds, target + 5)
            XCTAssertEqual(player.cache.file(for: media), cached)
            let blocked = await transport.currentManifestWaiting; XCTAssertFalse(blocked)
        }
    }

    func testFailedSeekDuringContinuingAirPlayRouteSettlingRecoversAfterWindowWithoutTap() async throws {
        var requested: [URL] = []
        let audio = SeekRecoveryAudio()
        let (player, transport, file) = try await fixture(audio: audio, seek: { _, _ in false }, requested: { requested.append($0) })
        defer { Task { await transport.releaseCurrentManifest() }; player.stop(); try? FileManager.default.removeItem(at: file) }
        await transport.holdCurrentManifest()
        audio.usesAirPlay = true
        _ = player.handleRouteChange(reason: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue, previousWasAirPlay: true)
        await player.send("seek", seek: 74)
        try await wait { player.playbackFailed }
        XCTAssertFalse(player.recovering, "Continuing AirPlay gets its existing finite route-settling interval")
        XCTAssertTrue(player.cache.startupPending)
        try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > 74.1 && !player.cache.startupPending }
        XCTAssertEqual(requested.count, 2); XCTAssertEqual(requested.first, requested.last)
        let blocked = await transport.currentManifestWaiting; XCTAssertFalse(blocked)
        let commands = await transport.seekCommands; XCTAssertEqual(commands, [74], "Watchdog recovery never replays Seek")
    }

    func testFalseReplacementSeekFallsThroughToStreamWithoutQuarantiningHealthyFile() async throws {
        var requested: [URL] = []
        var replacementSeeks = 0
        let (player, transport, file) = try await fixture(seek: { _, _ in false }, requested: { requested.append($0) },
            preparedSeek: { player, target, complete in
                replacementSeeks += 1
                if replacementSeeks == 1 { complete(false) }
                else {
                    player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { result in
                        Task { @MainActor in complete(result) }
                    }
                }
            })
        defer { Task { await transport.releaseCurrentManifest() }; player.stop(); try? FileManager.default.removeItem(at: file) }
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 }), cached = try XCTUnwrap(player.cache.file(for: media))
        await transport.holdCurrentManifest()
        await player.send("seek", seek: 88)
        try await wait { await transport.currentManifestWaiting }
        XCTAssertEqual(replacementSeeks, 1, "Exercise readyAndSeek's interrupted-completion catch before any audio activation")
        XCTAssertEqual(requested.count, 2); XCTAssertEqual(requested.last, cached)
        XCTAssertEqual(player.cache.file(for: media), cached, "An interrupted healthy seek must not quarantine its complete file")
        await transport.releaseCurrentManifest()
        try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > 88.1 && !player.recovering }
        XCTAssertEqual(replacementSeeks, 2); XCTAssertEqual(requested.count, 3)
        XCTAssertEqual(requested.last?.isFileURL, false)
        XCTAssertEqual(player.cache.file(for: media), cached)
    }

    func testPausedFalseSeekRecoversOnlyAfterExplicitResume() async throws {
        let (player, _, file) = try await fixture(seek: { _, _ in false })
        defer { player.stop(); try? FileManager.default.removeItem(at: file) }
        await player.send("pause")
        await player.send("seek", seek: 57)
        try await wait { player.playbackFailed }
        XCTAssertEqual(player.player.rate, 0); XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.cache.startupPending, "A paused failed seek cannot retain supporting priority indefinitely")
        await player.send("resume")
        try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > 57.1 && !player.recovering }
    }

    func testActivationFailureAfterFreshLocalSeekRetriesCacheWithoutRequestingStream() async throws {
        var requested: [URL] = []
        let audio = SeekRecoveryAudio()
        let (player, transport, file) = try await fixture(audio: audio, seek: { _, _ in false }, requested: { requested.append($0) })
        defer { Task { await transport.releaseCurrentManifest() }; player.stop(); try? FileManager.default.removeItem(at: file) }
        let initialActivations = audio.activations
        audio.failActivation = initialActivations + 1
        let manifest = try await player.api.manifest(deviceId: player.deviceId, epoch: 1, profile: "original", currentOnly: true)
        let media = try XCTUnwrap(manifest.items.first { $0.trackId == 1 })
        let cached = try XCTUnwrap(player.cache.file(for: media))
        await transport.holdCurrentManifest()
        await player.send("seek", seek: 84)
        try await wait { player.playbackProgressConfirmed && player.player.currentTime().seconds > 84.1 && !player.recovering }
        let manifestWaiting = await transport.currentManifestWaiting
        XCTAssertFalse(manifestWaiting, "An audio-session activation failure must not require a server manifest for healthy cached audio")
        XCTAssertEqual(audio.activations, initialActivations + 2, "Retry the one failed activation once, without an unbounded recovery loop")
        XCTAssertEqual(requested.count, 3, "Initial playback plus two bounded local recovery attempts")
        XCTAssertTrue(requested.allSatisfy { $0 == cached }, "Both recovery attempts must use the same completed file")
        XCTAssertEqual(player.cache.file(for: media), cached)
        let commands = await transport.seekCommands
        XCTAssertEqual(commands, [84], "Audio-session recovery never replays the acknowledged Seek")
    }
}

@MainActor private final class ControlledLoadedSeek {
    private(set) var requests: [(AVPlayer, Double)] = []
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private(set) var returned: Set<Int> = []
    func run(_ player: AVPlayer, target: Double) async -> Bool {
        let index = requests.count; requests.append((player, target))
        let result = await withCheckedContinuation { waiters[index] = $0 }
        returned.insert(index)
        return result
    }
    func complete(_ index: Int, result: Bool) { waiters.removeValue(forKey: index)?.resume(returning: result) }
    func landAndComplete(_ index: Int) async {
        let (player, target) = requests[index]
        let result = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        complete(index, result: result)
    }
    func releaseAll() { let values = Array(waiters.values); waiters.removeAll(); values.forEach { $0.resume(returning: false) } }
}

@MainActor private final class SeekRecoveryAudio: PlaybackAudioSession {
    private(set) var activations = 0
    var failActivation: Int?
    var usesAirPlay = false
    func activate() async throws { activations += 1; if activations == failActivation { throw URLError(.timedOut) } }
    func deactivate() async throws {}
    func invalidate() {}
}
