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

    @MainActor func testReadyRowsRejectBypassedFilesWithoutWaitingForAnotherFill() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), media = try manifest([1, 2, 3, 4])
        cache.rememberCoverage(media, state: status); await cache.fill(media, api: api)
        let first = try XCTUnwrap(cache.file(for: media.items[0]))
        XCTAssertTrue(cache.statusItems(state: status, profile: "original").allSatisfy { $0.state == "ready" })
        cache.bypass(1, matching: first)
        let rows = cache.statusItems(state: status, profile: "original")
        XCTAssertEqual(rows.map(\.id), [1, 2, 3, 4])
        XCTAssertNotEqual(rows[0].state, "ready", "A file playback refuses cannot retain a green Ready label")
        XCTAssertEqual(rows[0].loadedBytes, 0)
        XCTAssertTrue(rows.dropFirst().allSatisfy { $0.state == "ready" })
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2, 3, 4]), "Updating readiness must not delete installed or retained bytes")
    }

    @MainActor func testReadyRowsValidateMissingAndTruncatedFilesWithoutAnotherFill() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state(), media = try manifest([1, 2, 3, 4])
        cache.rememberCoverage(media, state: status); await cache.fill(media, api: api)
        let first = try XCTUnwrap(cache.file(for: media.items[0])), second = try XCTUnwrap(cache.file(for: media.items[1]))
        try FileManager.default.removeItem(at: first)
        try Data([1]).write(to: second)
        let rows = cache.statusItems(state: status, profile: "original")
        XCTAssertEqual(rows.map(\.id), [1, 2, 3, 4])
        XCTAssertTrue(rows.prefix(2).allSatisfy { $0.state != "ready" && $0.loadedBytes == 0 })
        XCTAssertTrue(rows.dropFirst(2).allSatisfy { $0.state == "ready" })
    }

    @MainActor func testReadyRowsHonorNewRevisionAndQualityMetadataBeforeDownloadsResume() async throws {
        for change in ["revision", "quality"] {
            let (cache, api) = try await fixture(); defer { cache.reset() }
            let status = try state(), original = try manifest([1, 2, 3, 4])
            cache.rememberCoverage(original, state: status); await cache.fill(original, api: api)
            let bytes = cache.downloadedBytes
            let revised = try manifest([1, 2, 3, 4], source: change == "revision" ? "fixture-v2" : "fixture-v1",
                                       profile: change == "quality" ? "aac" : "original")
            cache.rememberCoverage(revised, state: status)
            let rows = cache.statusItems(state: status, profile: change == "quality" ? "aac" : "original")
            XCTAssertEqual(rows.map(\.id), [1, 2, 3, 4])
            XCTAssertTrue(rows.allSatisfy { $0.state != "ready" && $0.loadedBytes == 0 }, "Old green rows cannot describe a newly requested representation: \(change)")
            XCTAssertEqual(cache.downloadedBytes, bytes)
            XCTAssertTrue(original.items.allSatisfy { cache.file(for: $0) != nil }, "A display mismatch must preserve usable older files")
        }
    }

    @MainActor func testReadyRowsFollowWitnessedOfflineSkipsWithoutAnotherManifestOrFill() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let original = try state(), media = try manifest([1, 2, 3, 4])
        cache.rememberCoverage(media, state: original); await cache.fill(media, api: api)
        let next = try XCTUnwrap(original.advancingCached(to: 2))
        cache.witnessedCoverageNext(from: original, to: next)
        XCTAssertEqual(cache.statusItems(state: next, profile: "original").map(\.id), [2, 3, 4])
        let third = try XCTUnwrap(next.advancingCached(to: 3))
        cache.witnessedCoverageNext(from: next, to: third)
        let rows = cache.statusItems(state: third, profile: "original")
        XCTAssertEqual(rows.map(\.id), [3, 4], "Current song and Next labels must move with local playback, even while every server read is unavailable")
        XCTAssertTrue(rows.allSatisfy { $0.state == "ready" })
        XCTAssertEqual(cache.downloadedBytes, 16, "Changing the displayed queue must not evict earlier completed audio")
    }

    @MainActor func testReadyRowsDoNotInventQueueFromResidentFilesAndRespectRepeatOne() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let media = try manifest([1, 2, 3, 4]), original = try state()
        cache.rememberCoverage(media, state: original); await cache.fill(media, api: api)
        XCTAssertTrue(cache.statusItems(state: nil, profile: "original").isEmpty)
        let changed = try state([9, 10], revision: 2)
        let rows = cache.statusItems(state: changed, profile: "original")
        XCTAssertEqual(rows.map(\.id), [9, 10])
        XCTAssertTrue(rows.allSatisfy { $0.state != "ready" })
        XCTAssertEqual(cache.statusItems(state: try state(repeatMode: "one"), profile: "original").map(\.id), [1])
    }

    @MainActor func testRepeatedQueueOccurrencesRemainVisibleButHeartbeatCountsEachFileOnce() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let status = try state([1, 2, 1, 3, 2]), media = try manifest([1, 2, 1, 3, 2])
        cache.rememberCoverage(media, state: status); await cache.fill(media, api: api)
        let rows = cache.statusItems(state: status, profile: "original")
        XCTAssertEqual(rows.map(\.id), [1, 2, 1, 3, 2], "The listening queue contains occurrences, including repeated songs")
        XCTAssertTrue(rows.allSatisfy { $0.state == "ready" })
        let report = cache.bufferItems(state: status, profile: "original")
        XCTAssertEqual(report.map(\.id), [1, 2, 3], "The server buffer-report contract requires unique track IDs")
        XCTAssertEqual(report.reduce(0) { $0 + $1.loadedBytes }, cache.downloadedBytes,
                       "Repeated queue occurrences must not claim more resident bytes than exist")
    }

    @MainActor func testPartialHeartbeatCannotInventReadyRowsWithoutVerifiedQueueProof() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let media = try manifest([1, 2, 3, 4]), full = try state()
        await cache.fill(media, api: api)
        let partial = PlaybackState.merging(try compactHeartbeat(), into: full)
        XCTAssertTrue(cache.statusItems(state: partial, profile: "original").isEmpty,
                      "A partial DTO plus resident files cannot manufacture a verified queue")
        XCTAssertTrue(cache.bufferItems(state: partial, profile: "original").isEmpty)
        cache.rememberCoverage(media, state: full)
        XCTAssertEqual(cache.statusItems(state: partial, profile: "original").map(\.id), [1, 2, 3, 4])
        let wrongOwner = PlaybackState.merging(try compactHeartbeat(owner: "another-owner"), into: full)
        XCTAssertTrue(cache.statusItems(state: wrongOwner, profile: "original").isEmpty)
    }

    @MainActor func testUnavailableRevisionFallbackStillHonorsKnownRequestedQuality() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let media = try manifest([1, 2, 3, 4]), full = try state()
        cache.rememberCoverage(media, state: full); await cache.fill(media, api: api)
        func placeholder(_ profile: String) throws -> MediaItem {
            let data = try JSONSerialization.data(withJSONObject: ["track_id": 1, "source_revision": NSNull(),
                "profile": profile, "state": "unavailable", "size_bytes": NSNull()])
            let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(MediaItem.self, from: data)
        }
        let old = try XCTUnwrap(cache.completedMedia(1))
        XCTAssertEqual(cache.playbackMedia(1, preferred: try placeholder("original"))?.sourceRevision, old.sourceRevision,
                       "An unavailable same-quality manifest is not a revocation of completed bytes")
        XCTAssertNil(cache.playbackMedia(1, preferred: try placeholder("aac")),
                     "Missing source metadata must not silently substitute a known different quality")
        XCTAssertNotNil(cache.file(for: old), "A quality mismatch does not damage or delete the old representation")
    }

    @MainActor func testPreparingManifestWithoutSizeKeepsCompletedRepresentationReadyAndReportable() async throws {
        let (cache, api) = try await fixture(); defer { cache.reset() }
        let current = try state([1]), complete = try manifest([1], profile: "aac")
        cache.rememberCoverage(complete, state: current); await cache.fill(complete, api: api)
        let file = try XCTUnwrap(cache.file(for: complete.items[0])), bytes = cache.downloadedBytes
        // The server retains the source revision and requested profile while
        // preparing a rendition, but deliberately supplies no stream or size.
        let raw = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1,
            "window_count": 4, "queue_track_ids": [1], "retry_after_seconds": 1,
            "items": [["track_id": 1, "source_revision": "fixture-v1", "profile": "aac", "state": "queued",
                       "size_bytes": NSNull(), "url": NSNull(), "url_expires": NSNull(), "mime_type": "audio/mp4"]]])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let preparing = try decoder.decode(Manifest.self, from: raw)
        XCTAssertNil(preparing.items[0].sizeBytes)
        XCTAssertNil(preparing.items[0].url)
        cache.rememberCoverage(preparing, state: current)
        for rows in [cache.statusItems(state: current, profile: "aac"), cache.bufferItems(state: current, profile: "aac")] {
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.state, "ready", "Preparing server media must not hide matching completed local bytes")
            XCTAssertEqual(row.loadedBytes, bytes)
            XCTAssertEqual(row.totalBytes, bytes, "The server rejects loaded bytes greater than a missing/zero total")
        }
        XCTAssertEqual(cache.file(for: preparing.items[0]), file)
        XCTAssertEqual(cache.downloadedBytes, bytes)
        cache.bypass(1, matching: file)
        for rows in [cache.statusItems(state: current, profile: "aac"), cache.bufferItems(state: current, profile: "aac")] {
            let row = try XCTUnwrap(rows.first)
            XCTAssertNotEqual(row.state, "ready")
            XCTAssertEqual(row.loadedBytes, 0)
        }
        XCTAssertEqual(cache.downloadedBytes, bytes, "A bypass changes eligibility without discarding retained bytes")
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
