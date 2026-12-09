import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

/// Exercise the real coordinator's command admission, including a read that
/// ignores cancellation and a mutation whose acknowledgement is lost after commit.
@MainActor final class PlayHereAdmissionTests: XCTestCase {
    private struct Fixture {
        let player: PlaybackCoordinator
        let transport: PlayHereAdmissionTransport
        let audio: URL
    }
    private enum WaitFailure: Error { case timeout }

    private func wait(_ description: String, seconds: Double = 5,
                      file: StaticString = #filePath, line: UInt = #line,
                      until ready: @MainActor () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !(await ready()) {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                XCTFail(description, file: file, line: line)
                throw WaitFailure.timeout
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func fixture(reconcile: Bool = true, preparedSeek: PlaybackCoordinator.PreparedSeek? = nil,
                         seek: @escaping @MainActor (AVPlayer, Double) async -> Bool = { player, target in
                             await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                         }) async throws -> Fixture {
        let audio = try UITestAudiobookAudio.make(seconds: 60)
        let bytes = try Data(contentsOf: audio)
        let transport = PlayHereAdmissionTransport(mediaBytes: bytes.count)
        let api = APIClient(transport: transport, store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture",
                            password: "fixture", deviceName: "Test")
        let cache = AudioCache(download: { url in
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try bytes.write(to: temporary)
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let player = PlaybackCoordinator(api: api, audioSession: UITestAudioSession(), cache: cache,
            makePlayerItem: { _ in AVPlayerItem(url: audio) }, monitorNetwork: false,
            seekPlayer: seek, preparedSeek: preparedSeek)
        if reconcile {
            await player.reconcile(report: false)
            XCTAssertNotEqual(player.state?.ownerDeviceId, player.deviceId)
            XCTAssertEqual(player.state?.currentTrackId, 1)
        } else { XCTAssertNil(player.state) }
        return Fixture(player: player, transport: transport, audio: audio)
    }
    private func cleanup(_ value: Fixture) {
        value.player.stop()
        Task { await value.transport.releaseAll() }
        try? FileManager.default.removeItem(at: value.audio)
    }

    func testRepeatedPlayHereWaitingForStateSendsOnlyLatestAcceptedStart() async throws {
        let value = try await fixture(reconcile: false); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        var admitted = 0
        player.onUserPlaybackIntent = { admitted += 1 }
        await transport.holdNextState()
        var requests = [Task { await player.send("takeover") }]
        defer { requests.forEach { $0.cancel() } }
        try await wait("First Play here must reach its held state read") { await transport.stateWaiting }
        for target in 2...6 {
            requests.append(Task { await player.send("takeover") })
            try await wait("Repeated Play here must enter coordinator admission") { admitted == target }
        }
        let before = await transport.commands
        XCTAssertTrue(before.isEmpty, "A held GET is not a committed takeover")
        await transport.releaseState()
        for request in requests { await request.value }
        let commands = await transport.commands
        XCTAssertEqual(commands.map(\.action), ["takeover"], "Obsolete unsent starts must never reach the server")
        XCTAssertEqual(player.state?.ownerDeviceId, player.deviceId)
        XCTAssertEqual(player.state?.ownerEpoch, 2)
        try await wait("Latest Play here must produce real local media progress", seconds: 10) {
            player.playbackProgressConfirmed
        }
    }

    func testKnownStatePlayHereSendsPostBeforeAnyNewStateRead() async throws {
        let value = try await fixture(); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        let readsBeforeTap = await transport.stateRequests
        // A preliminary GET would stall here. Hold the committed POST too so
        // later playback/status reads cannot obscure the admission ordering.
        await transport.holdNextState()
        await transport.holdNextCommittedPost()
        let request = Task { await player.send("takeover") }
        defer { request.cancel() }
        try await wait("Known-state Play here must reach POST without its held preliminary GET") {
            await transport.postWaiting
        }
        let readsAtPost = await transport.stateReadsAtFirstPost
        let attempts = await transport.postAttempts
        XCTAssertEqual(readsAtPost, readsBeforeTap)
        XCTAssertEqual(attempts, 1)
        let committed = await transport.snapshot()
        XCTAssertEqual(committed.owner, player.deviceId)
        XCTAssertEqual(committed.epoch, 2)
        await transport.releaseState(); await transport.releasePost()
        await request.value
        try await wait("Known-state takeover must still produce real local media progress", seconds: 10) {
            player.playbackProgressConfirmed
        }
    }

    func testStaleKnownStateTakeoverIsRejectedOnceWithoutMutationOrAutomaticResend() async throws {
        let value = try await fixture(); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        await transport.bumpRevision()
        let before = await transport.snapshot()
        let readsBeforeTap = await transport.stateRequests
        // The failed POST may reconcile with a GET. Keep that GET held until
        // the rejected mutation and unchanged server state have been observed.
        await transport.holdNextState()
        let request = Task { await player.send("takeover") }
        defer { request.cancel() }
        try await wait("A stale known snapshot must be submitted once and rejected by the server fence") {
            await transport.postAttempts == 1
        }
        await request.value
        let afterRejection = await transport.snapshot()
        let readsAtPost = await transport.stateReadsAtFirstPost
        XCTAssertEqual(afterRejection, before, "A rejected takeover must retain owner, epoch, queue, intent and cursor")
        XCTAssertEqual(readsAtPost, readsBeforeTap, "Staleness must be resolved by the atomic POST fence")
        let mutations = await transport.commands
        XCTAssertTrue(mutations.isEmpty)
        XCTAssertEqual(player.player.rate, 0)
        try await wait("A rejected takeover may perform a read-only reconciliation") { await transport.stateWaiting }
        await transport.releaseState()
        try await wait("The safe reconciliation must expose the newer server revision") {
            player.state?.queueRevision == before.revision
        }
        let attempts = await transport.postAttempts
        let reconciled = await transport.snapshot()
        XCTAssertEqual(attempts, 1, "A conflict must never replay the takeover automatically")
        XCTAssertEqual(reconciled, before)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNotEqual(player.state?.ownerDeviceId, player.deviceId)
    }

    func testNewSelectionRetiresQueuedPlayHereButDoesNotReplayAmbiguousCommittedPost() async throws {
        let value = try await fixture(); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        var admitted = 0
        player.onUserPlaybackIntent = { admitted += 1 }
        await transport.holdNextCommittedPost(losingAcknowledgement: true)
        var requests = [Task { await player.send("takeover") }]
        defer { requests.forEach { $0.cancel() } }
        try await wait("Takeover must commit before its response is held") { await transport.postWaiting }
        let committedOwner = await transport.serverOwner()
        XCTAssertEqual(committedOwner, player.deviceId)
        for target in 2...4 {
            requests.append(Task { await player.send("takeover") })
            try await wait("Repeated start must be queued while the POST is ambiguous") { admitted == target }
        }
        requests.append(Task { await player.send("play", ids: [3]) })
        try await wait("A distinct latest selection must enter admission") { admitted == 5 }
        let held = await transport.commands
        XCTAssertEqual(held.map(\.action), ["takeover"], "No other mutation may pass the unresolved POST")
        await transport.releasePost()
        for request in requests { await request.value }
        let commands = await transport.commands
        XCTAssertEqual(commands.map(\.action), ["takeover", "play"])
        XCTAssertEqual(commands.last?.track, 3)
        XCTAssertEqual(player.state?.currentTrackId, 3)
        XCTAssertEqual(player.state?.ownerDeviceId, player.deviceId)
        try await wait("The latest selected song must actually play", seconds: 10) { player.playbackProgressConfirmed }
        let completedCommands = await transport.commands
        let postAttempts = await transport.postAttempts
        XCTAssertEqual(completedCommands.filter { $0.action == "takeover" }.count, 1,
                       "An unknown mutation outcome must not cause an automatic resend")
        XCTAssertEqual(postAttempts, 2, "The ambiguous takeover and latest Play are the only mutation attempts")
    }

    func testPauseRetiresQueuedStartsWhileCommittedTakeoverDrains() async throws {
        let value = try await fixture(); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        let acknowledgedOwner = try XCTUnwrap(player.state?.ownerDeviceId)
        XCTAssertNotEqual(acknowledgedOwner, player.deviceId)
        var admitted = 0
        player.onUserPlaybackIntent = { admitted += 1 }
        await transport.holdNextCommittedPost()
        var requests = [Task { await player.send("takeover") }]
        defer { requests.forEach { $0.cancel() } }
        try await wait("Takeover must be in flight") { await transport.postWaiting }
        for target in 2...4 {
            requests.append(Task { await player.send("takeover") })
            try await wait("Repeated start must be queued") { admitted == target }
        }
        await player.send("pause")
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.playbackProgressConfirmed)
        // The committed takeover has not been acknowledged. Pause must stop local
        // playback immediately without inventing a new canonical remote state.
        XCTAssertEqual(player.state?.ownerDeviceId, acknowledgedOwner)
        XCTAssertEqual(player.state?.playing, true)
        let heldCommands = await transport.commands
        XCTAssertEqual(heldCommands.map(\.action), ["takeover"])
        await transport.releasePost()
        for request in requests { await request.value }
        try await wait("Deferred Pause must be applied by both server and coordinator") {
            let commands = await transport.commands
            let serverPlaying = await transport.serverIsPlaying()
            return commands.map(\.action) == ["takeover", "pause"] &&
                player.state?.playing == false && !serverPlaying
        }
        XCTAssertEqual(player.player.rate, 0)
        XCTAssertFalse(player.showsPauseControl)
        XCTAssertFalse(player.playbackProgressConfirmed)
    }

    func testLatestSeekDuringTakeoverPreparationWaitsForInitialSeek() async throws {
        let initial = HeldTakeoverPreparationSeek()
        var loadedTargets: [Double] = []
        let value = try await fixture(preparedSeek: { initial.hold($0, target: $1, complete: $2) }, seek: { player, target in
            loadedTargets.append(target)
            return await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        })
        defer { initial.release(); cleanup(value) }
        let player = value.player, transport = value.transport
        await player.send("takeover")
        try await wait("The initial resume seek must be held after item readiness") { initial.waiting }
        XCTAssertEqual(initial.target, 3)
        await player.send("seek", seek: 12)
        await player.send("seek", seek: 27)
        // Give any incorrectly concurrent loaded seek a chance to enter its hook.
        await Task.yield()
        XCTAssertTrue(loadedTargets.isEmpty, "The older preparation seek must finish before a newer seek can touch this item")
        XCTAssertEqual(player.player.rate, 0, "Preparation cannot play the obsolete resume position")
        await initial.landAndRelease()
        try await wait("Only the latest target must reach real playback", seconds: 10) {
            player.playbackProgressConfirmed && player.player.currentTime().seconds >= 27
        }
        XCTAssertEqual(loadedTargets, [27], "Intermediate seeks must not revive after preparation")
        let commands = await transport.commands
        XCTAssertEqual(commands.map(\.action), ["takeover", "seek", "seek"])
        XCTAssertEqual(commands.last?.position, 27)
        XCTAssertFalse(player.recovering)
        XCTAssertFalse(player.playbackFailed)
    }

    func testSeekFollowingTakeoverUsesItsCommittedOwnershipReceipt() async throws {
        let value = try await fixture(); defer { cleanup(value) }
        let player = value.player, transport = value.transport
        var admitted = 0
        player.onUserPlaybackIntent = { admitted += 1 }
        await transport.holdNextCommittedPost()
        let takeover = Task { await player.send("takeover") }
        defer { takeover.cancel() }
        try await wait("Takeover must commit before Seek is requested") { await transport.postWaiting }
        let seek = Task { await player.send("seek", seek: 12) }
        defer { seek.cancel() }
        try await wait("Seek must enter while the takeover response is pending") { admitted == 2 }
        await transport.releasePost()
        await takeover.value; await seek.value
        let commands = await transport.commands
        XCTAssertEqual(commands.map(\.action), ["takeover", "seek"], "Seek must not cancel its causal ownership transfer")
        XCTAssertEqual(commands.last?.epoch, 2)
        XCTAssertEqual(commands.last?.revision, 2)
        XCTAssertEqual(commands.last?.position, 12)
        XCTAssertEqual(player.state?.ownerDeviceId, player.deviceId)
        XCTAssertEqual(player.state?.currentTrackId, 1)
        try await wait("The retained seek must reach real playback at its target", seconds: 10) {
            player.playbackProgressConfirmed && player.player.currentTime().seconds >= 12
        }
    }
}

@MainActor private final class HeldTakeoverPreparationSeek {
    private var pending: (AVPlayer, Double, @MainActor (Bool) -> Void)?
    var waiting: Bool { pending != nil }
    var target: Double? { pending?.1 }
    func hold(_ player: AVPlayer, target: Double, complete: @escaping @MainActor (Bool) -> Void) {
        pending = (player, target, complete)
    }
    func landAndRelease() async {
        guard let (player, target, complete) = pending else { return }
        pending = nil
        let finished = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        complete(finished)
    }
    func release() { let completion = pending?.2; pending = nil; completion?(false) }
}

private actor PlayHereAdmissionTransport: HTTPTransport {
    struct Snapshot: Sendable, Equatable {
        let owner: String
        let epoch: Int
        let revision: Int
        let intent: Int
        let current: Int
        let play: Int
        let seekIntent: Int
        let position: Double
        let playing: Bool
    }
    struct Command: Sendable {
        let action: String
        let track: Int?
        let epoch: Int?
        let revision: Int?
        let position: Double?
    }
    private let fallback = CallResumeTransitionTransport()
    private let mediaBytes: Int
    private var owner = "other-playback-device"
    private var epoch = 1, revision = 1, intent = 1, current = 1, play = 1, seekIntent = 1
    private var playing = true
    private var position = 3.0
    private var holdState = false, holdPost = false, losePostAcknowledgement = false
    private var stateWaiter: CheckedContinuation<Void, Never>?
    private var postWaiter: CheckedContinuation<Void, Never>?
    private(set) var commands: [Command] = []
    private(set) var stateRequests = 0
    private(set) var postAttempts = 0
    private(set) var stateReadsAtFirstPost: Int?
    var stateWaiting: Bool { stateWaiter != nil }
    var postWaiting: Bool { postWaiter != nil }
    init(mediaBytes: Int) { self.mediaBytes = mediaBytes }
    func serverOwner() -> String { owner }
    func serverIsPlaying() -> Bool { playing }
    func snapshot() -> Snapshot {
        Snapshot(owner: owner, epoch: epoch, revision: revision, intent: intent, current: current,
                 play: play, seekIntent: seekIntent, position: position, playing: playing)
    }
    func bumpRevision() { revision += 1; intent += 1 }
    func holdNextState() { holdState = true }
    func holdNextCommittedPost(losingAcknowledgement: Bool = false) {
        holdPost = true; losePostAcknowledgement = losingAcknowledgement
    }
    func releaseState() { holdState = false; stateWaiter?.resume(); stateWaiter = nil }
    func releasePost() { holdPost = false; postWaiter?.resume(); postWaiter = nil }
    func releaseAll() { releaseState(); releasePost() }
    private func json(_ value: [String: Any], status: Int = 200) throws -> HTTPResult {
        HTTPResult(status: status, data: try JSONSerialization.data(withJSONObject: value))
    }
    private func state() throws -> HTTPResult {
        try json(["partial": false, "current_track_id": current, "position_seconds": position,
            "server_time": Date().timeIntervalSince1970, "queue_revision": revision,
            "owner_device_id": owner, "owner_active": true, "owner_epoch": epoch,
            "intent": intent, "playing": playing, "observed": playing ? "playing" : "paused",
            "seek_target_seconds": position, "seek_intent": seekIntent, "play_id": play,
            "upcoming_track_ids": current < 3 ? Array((current + 1)...3) : [], "repeat_mode": "off"])
    }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path == "/api/v1/native/playback" {
            if request.httpMethod != "POST" {
                stateRequests += 1
                let response = try state()
                if holdState {
                    holdState = false
                    // Deliberately ignore cancellation: obsolete reads must be
                    // fenced after they return, not assumed to disappear.
                    await withCheckedContinuation { stateWaiter = $0 }
                }
                return response
            }
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            let action = body["action"] as? String ?? ""
            if action == "heartbeat" { return try state() }
            if stateReadsAtFirstPost == nil { stateReadsAtFirstPost = stateRequests }
            postAttempts += 1
            guard body["expected_revision"] as? Int == revision else {
                return try json(["error": ["code": "playback_changed", "message": "The queue changed."]], status: 409)
            }
            commands.append(Command(action: action, track: body["track_id"] as? Int ?? (body["ids"] as? [Int])?.first,
                epoch: body["owner_epoch"] as? Int, revision: body["expected_revision"] as? Int,
                position: body["position"] as? Double))
            if action == "takeover" {
                let device = body["device_id"] as? String ?? ""
                if owner != device { epoch += 1 }
                owner = device; playing = true; seekIntent += 1
            } else if action == "play" {
                current = body["track_id"] as? Int ?? (body["ids"] as? [Int])?.first ?? current
                play += 1; seekIntent += 1; position = 0; playing = true
            } else if action == "pause" { playing = false }
            else if action == "resume" { playing = true }
            else if action == "seek" {
                guard body["owner_epoch"] as? Int == epoch, body["expected_current"] as? Int == current else {
                    return try json(["error": ["code": "playback_changed", "message": "Playback moved."]], status: 409)
                }
                position = body["position"] as? Double ?? 0; seekIntent += 1
            }
            revision += 1; intent += 1
            let response = try state()
            if holdPost {
                holdPost = false
                await withCheckedContinuation { postWaiter = $0 }
                if losePostAcknowledgement {
                    losePostAcknowledgement = false
                    throw URLError(.networkConnectionLost)
                }
            }
            return response
        }
        if path == "/api/v1/native/playback/manifest" {
            return try json(["owner_epoch": epoch, "queue_revision": revision, "retry_after_seconds": 1,
                "items": [["track_id": current, "source_revision": "fixture-\(current)", "profile": "original",
                    "state": "ready", "url": "/api/v1/stream/\(current)", "size_bytes": mediaBytes,
                    "mime_type": "audio/wav", "duration_seconds": 60]]])
        }
        if path.hasPrefix("/api/v1/tracks/"), let id = Int(request.url!.lastPathComponent) {
            return try json(["track": ["id": id, "title": "Fixture song \(id)", "artist": "Fixture artist", "album": "Fixture album"]])
        }
        return try await fallback.send(request)
    }
}
