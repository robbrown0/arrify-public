import XCTest
@testable import ArrifyCore

final class NextCommandRecoveryTests: XCTestCase {
    private func state(_ changes: [String: Any] = [:]) throws -> PlaybackState {
        var body: [String: Any] = ["partial": false, "current_track_id": 1,
            "position_seconds": 12, "server_time": 100, "queue_revision": 4,
            "owner_device_id": "aabbccddeeff0011", "owner_epoch": 2, "intent": 3,
            "playing": true, "observed": "playing", "seek_target_seconds": 0,
            "seek_intent": 3, "play_id": 7, "upcoming_track_ids": [2, 3],
            "shuffle": false, "repeat_mode": "off", "queue_controls_available": false,
            "context": ["kind": "channels", "id": "bridge", "name": "The Bridge"]]
        body.merge(changes) { _, new in new }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: JSONSerialization.data(withJSONObject: body))
    }
    private var command: PlaybackCommand {
        var command = PlaybackCommand(action: "next", deviceId: "aabbccddeeff0011")
        command.expectedRevision = 4; command.ownerEpoch = 2
        command.expectedCurrent = 1; command.expectedNext = 2
        command.transitionId = "same-immutable-transition"; command.automatic = false
        return command
    }
    func testAppendedTailRebasesRevisionWithoutChangingTransitionIdentity() throws {
        let before = try state(), fresh = try state(["queue_revision": 5, "upcoming_track_ids": [2, 3, 4]])
        let rebased = try XCTUnwrap(command.rebasingRejectedNext(from: before, to: fresh))
        XCTAssertEqual(rebased.expectedRevision, 5)
        XCTAssertEqual(rebased.transitionId, command.transitionId)
        XCTAssertEqual(rebased.expectedCurrent, 1)
        XCTAssertEqual(rebased.expectedNext, 2)
        XCTAssertEqual(rebased.ownerEpoch, 2)
        XCTAssertEqual(rebased.automatic, false)
    }
    func testChangedPlaybackOrEditedPrefixCannotReplayNext() throws {
        let changes: [[String: Any]] = [
            ["owner_device_id": "other"], ["owner_epoch": 3], ["current_track_id": 2],
            ["intent": 4], ["play_id": 8], ["seek_intent": 4], ["seek_target_seconds": 9],
            ["playing": false], ["shuffle": true], ["repeat_mode": "one"],
            ["queue_controls_available": true], ["last_transition_id": "already-committed"],
            ["upcoming_track_ids": [3, 2]], ["upcoming_track_ids": [2]],
            ["partial": true], ["server_time": 99],
            ["context": ["kind": "channels", "id": "spectrum", "name": "Other"]]
        ]
        for change in changes {
            var updated = change; updated["queue_revision"] = 5
            XCTAssertNil(command.rebasingRejectedNext(from: try state(), to: try state(updated)), "\(change)")
        }
    }
    func testIncompleteIdentityOrNonNextCommandCannotBeRebased() throws {
        let fresh = try state(["queue_revision": 5])
        for action in ["pause", "resume", "previous", "play", "seek"] {
            var value = command; value.action = action
            XCTAssertNil(value.rebasingRejectedNext(from: try state(), to: fresh))
        }
        var missing = command; missing.expectedNext = nil
        XCTAssertNil(missing.rebasingRejectedNext(from: try state(), to: fresh))
        XCTAssertNil(command.rebasingRejectedNext(from: try state(), to: try state()))
        XCTAssertNil(command.rebasingRejectedNext(from: try state(["upcoming_track_ids": NSNull()]), to: fresh))
        XCTAssertNotNil(command.rebasingRejectedNext(from: try state(["partial": true]), to: fresh),
                        "A merged heartbeat retains known queue context despite its partial flag")
    }
}
