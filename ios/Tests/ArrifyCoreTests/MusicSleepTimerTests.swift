import XCTest
@testable import ArrifyCore

final class MusicSleepTimerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private func state(track: Int = 1, play: Int = 1, epoch: Int = 1, owner: String = "local", playing: Bool = true) throws -> PlaybackState {
        let data = try JSONSerialization.data(withJSONObject: ["partial": false, "current_track_id": track,
            "position_seconds": 0, "server_time": 1, "queue_revision": 1, "owner_device_id": owner,
            "owner_epoch": epoch, "intent": 1, "playing": playing, "observed": "playing",
            "seek_target_seconds": 0, "seek_intent": 1, "play_id": play])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: data)
    }
    func testDeadlineIncludesPausedTimeAndContinuesAcrossSongs() throws {
        var timer = MusicSleepTimer()
        timer.set(.minutes(30), state: try state(), localDevice: "local", now: start)
        timer.validate(state: try state(track: 2, play: 2, playing: false), localDevice: "local")
        XCTAssertTrue(timer.isActive)
        XCTAssertEqual(timer.remaining(at: start.addingTimeInterval(1)), "29:59")
        XCTAssertFalse(timer.hasExpired(now: start.addingTimeInterval(1799)))
        XCTAssertTrue(timer.hasExpired(now: start.addingTimeInterval(1800)))
        XCTAssertTrue(timer.hasExpired(now: start.addingTimeInterval(10_000)), "A delayed callback must still expire")
        XCTAssertEqual(timer.remaining(at: start.addingTimeInterval(10_000)), "0:00")
    }
    func testEndOfSongUsesActualCompletionAndCancelsWhenSkippedOrRepeated() throws {
        for next in [try state(track: 2, play: 2), try state(play: 2)] {
            var timer = MusicSleepTimer()
            timer.set(.endOfSong, state: try state(), localDevice: "local", now: start)
            XCTAssertFalse(timer.hasExpired(now: start.addingTimeInterval(100_000)))
            XCTAssertTrue(timer.hasExpired(now: start, songEnded: true))
            timer.validate(state: next, localDevice: "local")
            XCTAssertFalse(timer.isActive, "Skipping cannot attach the end timer to a different occurrence")
        }
    }
    func testHandoffAndOwnerEpochChangeCancelBothTimerKinds() throws {
        for choice in [MusicSleepTimer.Choice.minutes(30), .endOfSong] {
            for next in [try state(owner: "remote"), try state(epoch: 2)] {
                var timer = MusicSleepTimer()
                timer.set(choice, state: try state(), localDevice: "local", now: start)
                timer.validate(state: next, localDevice: "local")
                XCTAssertFalse(timer.isActive)
                XCTAssertFalse(timer.hasExpired(now: start.addingTimeInterval(10_000), songEnded: true))
            }
        }
    }
    func testReplacementCancellationAndMissingOwnershipCannotLeaveAnOldDeadline() throws {
        var timer = MusicSleepTimer()
        timer.set(.minutes(30), state: try state(), localDevice: "local", now: start)
        timer.set(.minutes(180), state: try state(), localDevice: "local", now: start)
        XCTAssertFalse(timer.hasExpired(now: start.addingTimeInterval(1800)))
        timer.set(.off, state: try state(), localDevice: "local")
        XCTAssertNil(timer.deadline)
        timer.set(.minutes(30), state: try state(owner: "remote"), localDevice: "local")
        XCTAssertFalse(timer.isActive)
        timer.set(.minutes(-1), state: try state(), localDevice: "local")
        XCTAssertFalse(timer.isActive)
    }
    func testRequestedPresetsAndHourLabels() {
        XCTAssertEqual(MusicSleepTimer.presetMinutes, [30, 60, 90, 120, 150, 180, 240, 300, 360])
        XCTAssertEqual(MusicSleepTimer.presetMinutes.map(MusicSleepTimer.durationLabel),
                       ["30 minutes", "1 hour", "1.5 hours", "2 hours", "2.5 hours", "3 hours", "4 hours", "5 hours", "6 hours"])
    }
}
