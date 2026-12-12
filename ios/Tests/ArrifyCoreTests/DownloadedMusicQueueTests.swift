import XCTest
@testable import ArrifyCore

final class DownloadedMusicQueueTests: XCTestCase {
    private func collection() throws -> MusicDownloadCollection {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let songs = try (1...8).map { id in
            try decoder.decode(DownloadedSong.self, from: Data("""
            {"track":{"id":\(id),"title":"Song \(id)","artist":"Artist","album":"Album"},"source_revision":"\(String(repeating: "a", count: 64))","size_bytes":1234,"mime_type":"audio/mpeg"}
            """.utf8))
        }
        return MusicDownloadCollection(id: String(repeating: "b", count: 64), source: LibrarySource(kind: "albums", id: "album"),
            item: LibraryEntry(id: "album", kind: "albums", name: "Album", trackCount: 8), revision: "snapshot", songs: songs)
    }
    func testArbitraryOfflineSelectionAndMoreThanTwoSkipsUseOnlyTheReadyQueue() throws {
        let saved = try collection()
        var queue = try DownloadedMusicQueue(collection: saved, readySongs: saved.songs, startingKey: saved.songs[2].key)
        XCTAssertEqual(queue.current?.id, 3)
        for id in 4...8 { XCTAssertTrue(queue.advance()); XCTAssertEqual(queue.current?.id, id) }
        XCTAssertFalse(queue.advance(automatic: true)); XCTAssertFalse(queue.playing)
        let text = String(decoding: try JSONEncoder().encode(queue), as: UTF8.self)
        for secret in ["ownerEpoch", "ownerDevice", "grant", "url", "queueRevision"] { XCTAssertFalse(text.contains(secret)) }
    }
    func testMissingForeignAndDuplicateReadySelectionsAreRejected() throws {
        let saved = try collection()
        XCTAssertThrowsError(try DownloadedMusicQueue(collection: saved, readySongs: []))
        XCTAssertThrowsError(try DownloadedMusicQueue(collection: saved, readySongs: [saved.songs[0], saved.songs[0]]))
        XCTAssertThrowsError(try DownloadedMusicQueue(collection: saved, readySongs: [saved.songs[0]], startingKey: saved.songs[1].key))
        let malformed = MusicDownloadCollection(id: saved.id, source: saved.source, item: saved.item, revision: saved.revision, songs: [saved.songs[0], saved.songs[0]])
        XCTAssertThrowsError(try DownloadedMusicQueue(collection: malformed, readySongs: [saved.songs[0]]))
    }
    func testShuffleRepeatAndQueueEditsPreserveCurrentOccurrenceUntilARealTransition() throws {
        let saved = try collection(); var queue = try DownloadedMusicQueue(collection: saved, readySongs: saved.songs)
        let occurrence = queue.occurrence
        queue.setShuffle(true) { $0.reverse() }
        XCTAssertEqual(queue.current?.id, 1); XCTAssertEqual(queue.upcoming.first?.id, 8)
        XCTAssertEqual(queue.occurrence, occurrence)
        queue.setShuffle(false); XCTAssertEqual(queue.upcoming.first?.id, 2)
        XCTAssertTrue(queue.move(saved.songs[0].key, before: nil)); XCTAssertEqual(queue.current?.id, 1)
        XCTAssertEqual(queue.occurrence, occurrence)
        XCTAssertTrue(queue.setRepeat("one")); XCTAssertTrue(queue.advance(automatic: true))
        XCTAssertEqual(queue.current?.id, 1); XCTAssertNotEqual(queue.occurrence, occurrence)
        XCTAssertTrue(queue.setRepeat("all")); XCTAssertTrue(queue.advance()); XCTAssertEqual(queue.index, 0)
        let current = try XCTUnwrap(queue.current)
        XCTAssertTrue(queue.remove(current.key)); XCTAssertNotEqual(queue.current?.key, current.key)
        XCTAssertFalse(queue.setRepeat("unknown"))
    }
    func testLocalTimerDeadlineSurvivesSongChangesButEndTimerCannotLeakToSuccessor() throws {
        let saved = try collection(); var queue = try DownloadedMusicQueue(collection: saved, readySongs: saved.songs)
        let now = Date(timeIntervalSince1970: 1000)
        var timer = MusicSleepTimer()
        timer.setLocal(.minutes(30), session: queue.id, occurrence: queue.occurrence, now: now)
        queue.advance(); timer.validateLocal(session: queue.id, occurrence: queue.occurrence)
        XCTAssertTrue(timer.isActive); XCTAssertEqual(timer.deadline, now.addingTimeInterval(1800))
        XCTAssertTrue(timer.hasExpired(now: now.addingTimeInterval(1800)))
        timer.setLocal(.endOfSong, session: queue.id, occurrence: queue.occurrence, now: now)
        XCTAssertTrue(timer.hasExpired(now: now, songEnded: true))
        queue.advance(); timer.validateLocal(session: queue.id, occurrence: queue.occurrence)
        XCTAssertFalse(timer.isActive)
        timer.setLocal(.minutes(60), session: queue.id, occurrence: queue.occurrence, now: now)
        timer.validateLocal(session: UUID(), occurrence: queue.occurrence); XCTAssertFalse(timer.isActive)
    }
    func testResumeCheckpointRejectsMalformedQueuesAndAlwaysRestoresPaused() throws {
        let saved = try collection(); var queue = try DownloadedMusicQueue(collection: saved, readySongs: saved.songs)
        queue.advance(); queue.setPlaying(true)
        let checkpoint = try XCTUnwrap(DownloadedMusicCheckpoint(queue: queue, position: 42))
        XCTAssertFalse(checkpoint.queue.playing); XCTAssertEqual(checkpoint.queue.current?.id, 2)
        XCTAssertEqual(checkpoint.queue.occurrence, queue.occurrence)
        XCTAssertNil(DownloadedMusicCheckpoint(queue: queue, position: .infinity))
        let bytes = try JSONEncoder().encode(queue)
        var malformed = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        malformed["index"] = 10001
        let decoded = try JSONDecoder().decode(DownloadedMusicQueue.self, from: JSONSerialization.data(withJSONObject: malformed))
        XCTAssertNil(DownloadedMusicCheckpoint(queue: decoded, position: 0))
        let songs = try XCTUnwrap(malformed["songs"] as? [[String: Any]])
        malformed["index"] = 0; malformed["songs"] = [songs[0], songs[0]]
        let duplicate = try JSONDecoder().decode(DownloadedMusicQueue.self, from: JSONSerialization.data(withJSONObject: malformed))
        XCTAssertNil(DownloadedMusicCheckpoint(queue: duplicate, position: 0))
    }
    func testRemoteOccurrenceCanBeAdoptedWithoutInventingAServerRevision() throws {
        let saved = try collection(); var queue = try DownloadedMusicQueue(collection: saved, readySongs: saved.songs)
        let occurrence = UUID()
        XCTAssertTrue(queue.adoptServerQueue(Array(saved.songs.dropFirst()), occurrence: occurrence,
                                            playing: false, shuffle: false, repeatMode: "off"))
        XCTAssertEqual(queue.current?.id, 2); XCTAssertEqual(queue.occurrence, occurrence)
        XCTAssertFalse(queue.playing); XCTAssertTrue(queue.valid)
        queue.setPlaying(true); XCTAssertTrue(queue.advance()); XCTAssertEqual(queue.current?.id, 3)
        XCTAssertNotEqual(queue.occurrence, occurrence)
        XCTAssertFalse(queue.adoptServerQueue([saved.songs[0], saved.songs[0]], occurrence: UUID(),
                                             playing: true, shuffle: false, repeatMode: "off"))
    }
}
