import XCTest
import ArrifyCore
@testable import Arrify

final class ListeningCacheCoverageTests: XCTestCase {
    private func state(_ ids: [Int] = [1, 2, 3, 4], revision: Int = 1, epoch: Int = 1, owner: String = "fixture-owner", repeatMode: String = "off") throws -> PlaybackState {
        let current = try XCTUnwrap(ids.first)
        let data = try JSONSerialization.data(withJSONObject: ["partial": false, "current_track_id": current,
            "position_seconds": 0, "server_time": revision, "queue_revision": revision, "owner_epoch": epoch,
            "owner_device_id": owner, "intent": revision, "playing": true, "observed": "playing",
            "seek_target_seconds": 0, "seek_intent": 0, "play_id": revision,
            "upcoming_track_ids": Array(ids.dropFirst()), "repeat_mode": repeatMode])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: data)
    }
    private func manifest(_ ids: [Int], revision: Int = 1, epoch: Int = 1, source: String = "fixture-v1", profile: String = "original", unknown: Set<Int> = [], ordered: Bool = true) throws -> Manifest {
        var seen: Set<Int> = []
        let items: [[String: Any]] = ids.filter { seen.insert($0).inserted }.map { id in
            var item: [String: Any] = ["track_id": id, "source_revision": source, "profile": profile,
                "state": "ready", "size_bytes": 4, "mime_type": "audio/mpeg", "url": "/api/v1/stream/\(id)"]
            if !unknown.contains(id) { item["duration_seconds"] = 120 }
            return item
        }
        var result: [String: Any] = ["owner_epoch": epoch, "queue_revision": revision, "items": items,
                                    "retry_after_seconds": 1, "window_count": max(4, ids.count)]
        if ordered { result["queue_track_ids"] = ids }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Manifest.self, from: JSONSerialization.data(withJSONObject: result))
    }
    private func compactHeartbeat(current: Int = 1, revision: Int = 1, epoch: Int = 1, owner: String = "fixture-owner") throws -> PlaybackState {
        let data = try JSONSerialization.data(withJSONObject: ["partial": true, "current_track_id": current,
            "position_seconds": 30, "server_time": 10, "queue_revision": revision, "owner_epoch": epoch,
            "owner_device_id": owner, "intent": revision, "playing": true, "observed": "playing",
            "seek_target_seconds": 0, "seek_intent": 0, "play_id": 1,
            "upcoming_track_ids": NSNull(), "context": NSNull(), "shuffle": NSNull(), "repeat_mode": NSNull()])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PlaybackState.self, from: data)
    }
    @MainActor private func fixture() async throws -> (AudioCache, APIClient) {
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        let cache = AudioCache(download: { url in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data([1, 2, 3, 4]).write(to: file)
            return (file, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }, freeSpace: { 2 << 30 })
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false)
        return (cache, api)
    }

    @MainActor func testVerifiedTwentySevenItemWindowOutlivesThreeSuccessorStatusPreview() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), status = try state()
        cache.rememberCoverage(expanded, state: status)
        await cache.fill(expanded, api: api)
        XCTAssertEqual(cache.items.count, 27)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 3210)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120, queue: [1, 2, 3, 4]), 450)
    }

    @MainActor func testCompactHeartbeatMergePreservesVerifiedCoverageThroughShortRefresh() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), status = try state()
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        let heartbeat = try compactHeartbeat()
        XCTAssertEqual(cache.coverage(state: heartbeat, position: 30, currentDuration: 120), 0,
                       "An unmerged heartbeat with no queue cannot create display evidence")
        let merged = PlaybackState.merging(heartbeat, into: status)
        XCTAssertTrue(merged.partial, "The production merge intentionally retains the compact DTO flag")
        XCTAssertEqual(merged.upcomingTrackIds, status.upcomingTrackIds)
        XCTAssertEqual(cache.coverage(state: merged, position: 30, currentDuration: 120), 3210)
        let short = try manifest([1, 2, 3, 4])
        cache.rememberCoverage(short, state: merged); await cache.fill(short, api: api)
        XCTAssertEqual(cache.coverage(state: merged, position: 45, currentDuration: 120), 3195,
                       "A later UI position refresh keeps the validated full tail after the compact heartbeat")
        XCTAssertEqual(cache.downloadedBytes, 108)
        let window = try XCTUnwrap(AuthorizedQueueWindow(manifest: expanded, state: status))
        let before = try XCTUnwrap(window.expanding(merged))
        let after = try XCTUnwrap(before.advancingCached(to: 2))
        cache.witnessedCoverageNext(from: before, to: after)
        XCTAssertEqual(cache.coverage(state: after, position: 0, currentDuration: 120), 3120)
    }

    @MainActor func testPartialStateCannotEstablishCoverageOrPreserveChangedQueueProof() async throws {
        for change in ["owner", "epoch", "revision", "current", "order", "manifest-order", "manifest-revision"] {
            let (cache, api) = try await fixture(); defer { cache.reset() }
            let expanded = try manifest(Array(1...27)), status = try state()
            await cache.fill(expanded, api: api)
            var partial = PlaybackState.merging(try compactHeartbeat(), into: status)
            XCTAssertEqual(cache.coverage(state: partial, position: 0, currentDuration: 120), 0,
                           "Retained files and a partial queue are not a full-manifest proof")
            cache.rememberCoverage(expanded, state: status)
            partial = PlaybackState.merging(try compactHeartbeat(current: change == "current" ? 2 : 1,
                revision: change == "revision" ? 2 : 1, epoch: change == "epoch" ? 2 : 1,
                owner: change == "owner" ? "other-owner" : "fixture-owner"), into: status)
            if change == "order" { partial.upcomingTrackIds = [3, 2, 4] }
            let short = try manifest(change == "manifest-order" ? [1, 3, 2, 4] : [1, 2, 3, 4],
                                     revision: change == "manifest-revision" ? 2 : 1)
            cache.rememberCoverage(short, state: partial)
            XCTAssertEqual(cache.coverage(state: partial, position: 0, currentDuration: 120), 0,
                           "Changed identity/order must revoke, not expand, partial-state coverage")
        }
    }

    @MainActor func testPartialRefreshAtKnownQueueEndRetainsOnlyTheExactVerifiedRemainder() async throws {
        for ids in [[1, 2, 3], Array(1...27)] {
            let (cache, api) = try await fixture(); defer { cache.reset() }
            let expanded = try manifest(ids), status = try state(Array(ids.prefix(4)))
            cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
            let merged = PlaybackState.merging(try compactHeartbeat(), into: status)
            let short = try manifest([1, 2, 3])
            XCTAssertEqual(short.windowCount, 4)
            cache.rememberCoverage(short, state: merged)
            XCTAssertEqual(cache.coverage(state: merged, position: 30, currentDuration: 120), ids.count == 3 ? 330 : 0,
                           "A below-request prefix preserves an exact known queue end, never an inferred shorter queue")
        }
    }

    @MainActor func testShortManifestRetainsVerifiedTailAndResidentDurationMetadata() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), status = try state(), short = try manifest([1, 2, 3, 4])
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        let bytes = cache.downloadedBytes
        cache.rememberCoverage(short, state: status); await cache.fill(short, api: api)
        XCTAssertEqual(cache.downloadedBytes, bytes)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 3210)
        XCTAssertEqual(cache.coverage(current: 1, position: 0, currentDuration: 120), 480,
                       "The legacy calculator still defaults to its explicit latest manifest window")
    }

    @MainActor func testQueueRevisionOwnershipAndObservedOrderRevokeExpandedDisplayEvidence() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), original = try state()
        cache.rememberCoverage(expanded, state: original); await cache.fill(expanded, api: api)
        for changed in [try state(revision: 2), try state(epoch: 2), try state(owner: "other-owner"),
                        try state([1, 3, 2, 4])] {
            XCTAssertEqual(cache.coverage(state: changed, position: 0, currentDuration: 120), 480,
                           "Only the newly observed queue may be counted after the full-window proof fails")
        }
        let shorter = try state([1, 9], revision: 2)
        cache.rememberCoverage(try manifest([1, 9], revision: 2), state: shorter)
        XCTAssertEqual(cache.coverage(state: shorter, position: 0, currentDuration: 120), 240)
        XCTAssertEqual(cache.downloadedBytes, 108, "Retained files are not the current queue")
    }

    @MainActor func testCoverageStopsAtUnknownDurationOrMissingFileAndCountsCurrentRemainder() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), unknown = try manifest(Array(1...27), unknown: [5])
        cache.rememberCoverage(unknown, state: status); await cache.fill(unknown, api: api)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 450)
        let known = try manifest(Array(1...27))
        cache.rememberCoverage(known, state: status)
        let missing = try XCTUnwrap(cache.file(for: known.items[9]))
        try FileManager.default.removeItem(at: missing)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 1050)
        let current = try XCTUnwrap(cache.file(for: known.items[0]))
        let before = cache.coverageKey(state: status, position: 30, currentDuration: 120)
        cache.bypass(1, matching: current)
        XCTAssertNotEqual(cache.coverageKey(state: status, position: 30, currentDuration: 120), before)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 0)
    }

    @MainActor func testDurationRefreshChangesCoverageKeyWithoutDownloadingOrChangingBytes() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), unknown = try manifest(Array(1...27), unknown: [5])
        cache.rememberCoverage(unknown, state: status); await cache.fill(unknown, api: api)
        let before = cache.coverageKey(state: status, position: 30, currentDuration: 120), bytes = cache.downloadedBytes
        cache.rememberCoverage(try manifest(Array(1...27)), state: status)
        XCTAssertEqual(cache.downloadedBytes, bytes)
        XCTAssertNotEqual(cache.coverageKey(state: status, position: 30, currentDuration: 120), before)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 3210)
        // A duration parser cache miss for the same exact media representation
        // does not erase an already verified local duration.
        cache.rememberCoverage(unknown, state: status)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 3210)
    }

    @MainActor func testCurrentOrderDurationAndRepeatChangeRefreshKeyAtConstantBytes() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), expanded = try manifest(Array(1...27))
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        let before = cache.coverageKey(state: status, position: 30, currentDuration: 120)
        for changed in [try state([2, 3, 4, 5]), try state([1, 3, 2, 4]), try state(repeatMode: "one")] {
            XCTAssertNotEqual(cache.coverageKey(state: changed, position: 30, currentDuration: 120), before)
        }
        XCTAssertNotEqual(cache.coverageKey(state: status, position: 30, currentDuration: 180), before)
        XCTAssertEqual(cache.coverage(state: try state(repeatMode: "one"), position: 30, currentDuration: 120), 90)
        XCTAssertEqual(cache.downloadedBytes, 108)
    }

    @MainActor func testRepeatedOccurrencesAndWitnessedAdvanceUseVerifiedOrder() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let ids = [1, 2, 1, 3, 4], status = try state([1, 2, 1, 3]), expanded = try manifest(ids)
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        XCTAssertEqual(cache.coverage(state: status, position: 30, currentDuration: 120), 570)
        var window = try XCTUnwrap(AuthorizedQueueWindow(manifest: expanded, state: status))
        let before = try XCTUnwrap(window.expanding(status))
        let after = try XCTUnwrap(before.advancingCached(to: 2))
        window.witnessedNext(from: before, to: after)
        XCTAssertEqual(cache.coverage(state: window.expanding(after), position: 0, currentDuration: 120), 480)
    }

    @MainActor func testWitnessedAdvancesKeepExpandedCoverageAfterRepeatedShortRefreshes() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), status = try state()
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        var window = try XCTUnwrap(AuthorizedQueueWindow(manifest: expanded, state: status))
        var current = try XCTUnwrap(window.expanding(status))
        let bytes = cache.downloadedBytes
        for next in 2...4 {
            let before = current, after = try XCTUnwrap(before.advancingCached(to: next))
            // Use the same two witnesses as the coordinator's real cached Next.
            window.witnessedNext(from: before, to: after)
            cache.witnessedCoverageNext(from: before, to: after)
            // The subsequent acknowledgement/status has the server's usual
            // three successors, even when the prior short window ran shorter.
            let acknowledged = try state(Array(next...(next + 3)), revision: after.queueRevision)
            current = window.expanding(acknowledged) ?? acknowledged
            let short = try manifest(Array(next...(next + 3)), revision: current.queueRevision)
            cache.rememberCoverage(short, state: current)
            await cache.fill(short, api: api)
            // The coordinator replaces its playback authorization with this
            // short manifest; Ready ahead keeps only the separately proven tail.
            window = try XCTUnwrap(AuthorizedQueueWindow(manifest: short, state: current))
            current = try XCTUnwrap(window.expanding(current))
            XCTAssertEqual(current.upcomingTrackIds?.count, 3)
            XCTAssertEqual(cache.coverage(state: current, position: 30, currentDuration: 120),
                           Double(28 - next) * 120 - 30)
            XCTAssertEqual(cache.downloadedBytes, bytes)
        }
    }

    @MainActor func testUnwitnessedAdvanceCannotPreserveExpandedCoverageAcrossShortRefresh() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let expanded = try manifest(Array(1...27)), status = try state()
        cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
        let advanced = try state([2, 3, 4, 5], revision: 2)
        // Same revision arithmetic/current track is insufficient without an
        // actual cached transition from the currently witnessed ordered state.
        cache.witnessedCoverageNext(from: try state([1, 8, 9, 10]), to: advanced)
        let short = try manifest([2, 3, 4, 5], revision: 2)
        cache.rememberCoverage(short, state: advanced); await cache.fill(short, api: api)
        XCTAssertEqual(cache.coverage(state: advanced, position: 30, currentDuration: 120), 450)
        XCTAssertEqual(cache.downloadedBytes, 108)
    }

    @MainActor func testWitnessedTailStillRevokesOnChangedOwnerOrderOrProfile() async throws {
        for change in ["owner", "epoch", "order", "profile"] {
            let (cache, api) = try await fixture(); defer { cache.reset() }
            let expanded = try manifest(Array(1...27)), status = try state()
            cache.rememberCoverage(expanded, state: status); await cache.fill(expanded, api: api)
            let window = try XCTUnwrap(AuthorizedQueueWindow(manifest: expanded, state: status))
            let before = try XCTUnwrap(window.expanding(status))
            let after = try XCTUnwrap(before.advancingCached(to: 2))
            cache.witnessedCoverageNext(from: before, to: after)
            let ids = change == "order" ? [2, 4, 3, 5] : [2, 3, 4, 5]
            let fresh = try state(ids, revision: 2, epoch: change == "epoch" ? 2 : 1,
                                  owner: change == "owner" ? "other-owner" : "fixture-owner")
            let short = try manifest(ids, revision: 2, epoch: fresh.ownerEpoch,
                                     profile: change == "profile" ? "aac" : "original")
            cache.rememberCoverage(short, state: fresh)
            XCTAssertEqual(cache.coverage(state: fresh, position: 30, currentDuration: 120), change == "profile" ? 0 : 450)
        }
    }

    @MainActor func testMissingOrderedProofAndChangedRepresentationCannotClaimRetainedCoverage() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), legacy = try manifest(Array(1...27), ordered: false)
        cache.rememberCoverage(legacy, state: status); await cache.fill(legacy, api: api)
        XCTAssertEqual(cache.coverage(state: status, position: 0, currentDuration: 120), 480)
        cache.rememberCoverage(try manifest(Array(1...27), source: "fixture-v2"), state: status)
        XCTAssertEqual(cache.coverage(state: status, position: 0, currentDuration: 120), 0)
        cache.rememberCoverage(try manifest(Array(1...27), profile: "aac"), state: status)
        XCTAssertEqual(cache.coverage(state: status, position: 0, currentDuration: 120), 0)
        cache.reset()
        XCTAssertEqual(cache.coverage(state: status, position: 0, currentDuration: 120), 0)
    }
}
