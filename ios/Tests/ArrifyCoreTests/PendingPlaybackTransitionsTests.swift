import XCTest
@testable import ArrifyCore

final class PendingPlaybackTransitionsTests: XCTestCase {
    private func acknowledged() throws -> PlaybackState {
        let data = Data("""
        {"partial":false,"current_track_id":2,"position_seconds":0,"server_time":2,"queue_revision":2,"owner_device_id":"device","owner_epoch":1,"intent":2,"playing":true,"observed":"playing","seek_target_seconds":0,"seek_intent":2,"play_id":2,"upcoming_track_ids":[3,4,5]}
        """.utf8)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: data)
    }
    private func next(_ current: Int, _ next: Int, revision: Int) -> PlaybackCommand {
        var command = PlaybackCommand(action: "next", deviceId: "device")
        command.ownerEpoch = 1; command.expectedRevision = revision
        command.expectedCurrent = current; command.expectedNext = next; command.automatic = false
        return command
    }
    func testProjectionPreservesLocalPlayAndReplenishesTailInOrder() throws {
        let result = try XCTUnwrap(acknowledged().applyingPendingTransitions([next(2,3,revision:2), next(3,4,revision:3)]))
        XCTAssertEqual(result.currentTrackId,4)
        XCTAssertEqual(result.playId,4)
        XCTAssertEqual(result.queueRevision,4)
        XCTAssertEqual(result.upcomingTrackIds,[5])
    }
    func testSelectionAndNextProjectionPreserveRepeatedCachedOccurrences() throws {
        let before = try acknowledged()
        var selection = PlaybackCommand(action: "play", deviceId: "device")
        selection.cachedTransitionId = "immutable-selection"; selection.cachedPrefixIds = [9, 7, 9, 6]
        selection.ownerEpoch = 1; selection.expectedCurrent = 2; selection.expectedRevision = 2
        selection.expectedIntent = 2; selection.expectedPlayId = 2
        let result = try XCTUnwrap(before.applyingPendingTransitions([selection, next(9,7,revision:3)]))
        XCTAssertEqual(result.currentTrackId, 7); XCTAssertEqual(result.upcomingTrackIds, [9,6])
        XCTAssertEqual(result.playId, 4); XCTAssertEqual(result.intent, 4); XCTAssertEqual(result.queueRevision, 4)
        XCTAssertTrue(result.playing)
        selection.expectedIntent = 1
        XCTAssertNil(before.applyingPendingTransitions([selection]), "Newer remote intent must invalidate an unsent cached selection")
    }

    func testProjectionRejectsChangedQueueRevisionOwnerAndUnexpectedSuccessor() throws {
        let state = try acknowledged()
        XCTAssertNil(state.applyingPendingTransitions([next(2,3,revision:3)]))
        XCTAssertNil(state.applyingPendingTransitions([next(2,4,revision:2)]))
        XCTAssertNil(state.applyingPendingTransitions([next(1,3,revision:2)]))
        var command = next(2,3,revision:2); command.ownerEpoch = 2
        XCTAssertNil(state.applyingPendingTransitions([command]))
        command = next(2,3,revision:2); command.action = "pause"
        XCTAssertNil(state.applyingPendingTransitions([command]))
    }
    private func authority(_ changes: [String: Any] = [:]) throws -> PlaybackState {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(acknowledged())) as? [String: Any])
        value["last_transition_id"] = "pending-transition"
        for (key, item) in changes { value[key] = item }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: JSONSerialization.data(withJSONObject: value))
    }
    func testFullReadCanConfirmCurrentOrStrictlyNewerSameOwnerPlay() throws {
        let projected = try acknowledged()
        XCTAssertTrue(try authority().confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"))
        XCTAssertTrue(try authority(["queue_revision": 3, "intent": 3]).confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"))
        XCTAssertTrue(try authority(["current_track_id": 3, "play_id": 3, "queue_revision": 3, "intent": 3]).confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"))
    }
    func testPartialStalePausedAndChangedOwnershipCannotAuthorizeResume() throws {
        let projected = try acknowledged()
        let changes: [[String: Any]] = [
            ["last_transition_id": NSNull()], ["last_transition_id": "different-transition"], ["partial": true], ["playing": false], ["owner_device_id": "other"], ["owner_epoch": 2],
            ["queue_revision": 1], ["intent": 1], ["play_id": 1], ["current_track_id": NSNull()],
            ["current_track_id": 3], ["current_track_id": 3, "play_id": 3],
            ["current_track_id": 3, "play_id": 3, "queue_revision": 3]
        ]
        for change in changes {
            XCTAssertFalse(try authority(change).confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"), "\(change)")
        }
    }
    func testAuthorityMustCatchUpWithEntireLocalJournal() throws {
        let projected = try XCTUnwrap(acknowledged().applyingPendingTransitions([next(2,3,revision:2), next(3,4,revision:3)]))
        XCTAssertFalse(try authority(["current_track_id": 3, "play_id": 3, "queue_revision": 3, "intent": 3]).confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"))
        XCTAssertTrue(try authority(["current_track_id": 4, "play_id": 4, "queue_revision": 4, "intent": 4]).confirmsCachedPlayback(projected, deviceId: "device", transitionId: "pending-transition"))
    }
}
