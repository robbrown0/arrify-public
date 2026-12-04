import XCTest
@testable import ArrifyCore

final class AuthorizedQueueWindowTests: XCTestCase {
    private func state(current: Int = 1, upcoming: [Int] = [2,3,4], revision: Int = 1, owner: String = "device", epoch: Int = 1) throws -> PlaybackState {
        let data = try JSONSerialization.data(withJSONObject: ["partial": false, "current_track_id": current,
            "position_seconds": 0, "server_time": revision, "queue_revision": revision, "owner_device_id": owner,
            "owner_epoch": epoch, "intent": revision, "playing": true, "observed": "playing",
            "seek_target_seconds": 0, "seek_intent": revision, "play_id": revision, "upcoming_track_ids": upcoming])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: data)
    }
    private func manifest(_ ids: [Int], revision: Int = 1, epoch: Int = 1) -> Manifest {
        Manifest(ownerEpoch: epoch, queueRevision: revision, items: Array(Set(ids)).map {
            MediaItem(track: nil, trackId: $0, sourceRevision: "fixture", profile: "original", state: "ready", url: nil, urlExpires: nil, sizeBytes: 1024, mimeType: "audio/mp4")
        }, retryAfterSeconds: 2, windowCount: min(64, max(4, ids.count)), queueTrackIds: ids)
    }
    func testFullWindowAdvancesMoreThanThreeThenReconcilesWithoutNetworkDependency() throws {
        let ids = Array(1...20); let initial = try state()
        var window = try XCTUnwrap(AuthorizedQueueWindow(manifest: manifest(ids), state: initial))
        var local = try XCTUnwrap(window.expanding(initial)); var journal: [PlaybackCommand] = []
        for next in 2...10 {
            var command = PlaybackCommand(action: "next", deviceId: "device")
            command.ownerEpoch = 1; command.expectedRevision = local.queueRevision; command.expectedCurrent = local.currentTrackId
            command.expectedNext = next; command.automatic = false; journal.append(command)
            let after = try XCTUnwrap(local.advancingCached(to: next, automatic: false))
            window.witnessedNext(from: local, to: after); local = after
        }
        let ack = try state(current: 2, upcoming: [3,4,5], revision: 2)
        let projected = try XCTUnwrap(window.expanding(ack)?.applyingPendingTransitions(Array(journal.dropFirst())))
        XCTAssertEqual(projected.currentTrackId, local.currentTrackId); XCTAssertEqual(projected.playId, local.playId)
        XCTAssertEqual(projected.upcomingTrackIds, Array(11...20))
    }
    func testNeverResurrectsTruncatedOrEditedTail() throws {
        let initial = try state(); let manifest = manifest(Array(1...8))
        var window = try XCTUnwrap(AuthorizedQueueWindow(manifest: manifest, state: initial))
        let before = try XCTUnwrap(window.expanding(initial)); let after = try XCTUnwrap(before.advancingCached(to: 2))
        window.witnessedNext(from: before, to: after)
        for tail in [[], [3], [3,4], [3,4,99]] {
            XCTAssertNil(window.expanding(try state(current: 2, upcoming: tail, revision: 2)))
        }
        XCTAssertNil(AuthorizedQueueWindow(manifest: manifest, state: try state(upcoming: [])))
    }
    func testOwnerEpochRevisionAndUnwitnessedTransitionsAreRejected() throws {
        let initial = try state(); let window = try XCTUnwrap(AuthorizedQueueWindow(manifest: manifest(Array(1...8)), state: initial))
        XCTAssertNil(window.expanding(try state(owner: "other")))
        XCTAssertNil(window.expanding(try state(epoch: 2)))
        XCTAssertNil(window.expanding(try state(current: 2, upcoming: [3,4,5], revision: 2)))
        XCTAssertNil(AuthorizedQueueWindow(manifest: manifest(Array(1...65)), state: initial))
    }
    func testDuplicateQueueOccurrencesPreserveOrder() throws {
        let initial = try state(upcoming: [2,1,3]); var window = try XCTUnwrap(AuthorizedQueueWindow(manifest: manifest([1,2,1,3,4]), state: initial))
        var current = try XCTUnwrap(window.expanding(initial))
        for next in [2,1] {
            let after = try XCTUnwrap(current.advancingCached(to: next)); window.witnessedNext(from: current, to: after); current = after
        }
        XCTAssertEqual(window.expanding(current)?.upcomingTrackIds, [3,4])
    }
    func testOldServerWithoutOrderedManifestRemainsLegacy() throws {
        var manifest = manifest([1,2,3,4]); manifest.queueTrackIds = nil
        XCTAssertNil(AuthorizedQueueWindow(manifest: manifest, state: try state()))
    }
}
