import XCTest
import UIKit
import ArrifyCore
import CryptoKit
@testable import Arrify

final class NetworkResilienceCacheTests: XCTestCase {
    @MainActor private func api() async throws -> APIClient {
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "Test")
        return api
    }

    private func manifest(_ ids: [Int], duration: Double = 120, sizes: [Int: Int] = [:], revision: String = "fixture-v1") throws -> Manifest {
        let items = ids.map { id in
            ["track_id": id, "source_revision": revision, "profile": "original", "state": "ready",
             "size_bytes": sizes[id] ?? 4, "mime_type": "audio/mpeg", "duration_seconds": duration,
             "url": "/api/v1/stream/\(id)"] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1,
                                                               "retry_after_seconds": 1, "items": items])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Manifest.self, from: data)
    }

    @MainActor func testHeldStartupPruningDoesNotBlockCacheUseOrDeleteNewLiveInstances() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stale = root.appendingPathComponent("arrify-audio-" + UUID().uuidString, isDirectory: true)
        let unrelated = root.appendingPathComponent("arrify-audio-not-a-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let entered = expectation(description: "Old directory enumeration is held off the main actor")
        let gate = StartupMaintenanceGate(entered: entered)
        let maintenance = CacheStartupMaintenance(temporaryRoot: root, cachesRoot: root, enumerate: { root, visit in gate.enumerate(root, visit: visit) })
        let probe = ResilienceDownloadProbe()
        let first = AudioCache(download: { try await probe.download($0) }, maintenance: maintenance)
        defer { gate.release(); first.reset(); try? FileManager.default.removeItem(at: root) }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(gate.ranOnMainThread)
        let mainTurn = expectation(description: "Main actor remains responsive during held filesystem I/O")
        Task { @MainActor in mainTurn.fulfill() }
        await fulfillment(of: [mainTurn], timeout: 1)
        let second = AudioCache(download: { try await probe.download($0) }, maintenance: maintenance)
        defer { second.reset() }
        let api = try await api(), media = try manifest([1])
        await first.fill(media, api: api); await second.fill(media, api: api)
        let firstFile = try XCTUnwrap(first.file(for: media.items[0]))
        let secondFile = try XCTUnwrap(second.file(for: media.items[0]))
        XCTAssertNotEqual(firstFile, secondFile)
        XCTAssertEqual(firstFile.deletingLastPathComponent().deletingLastPathComponent(), maintenance.audioRoot)
        first.reset()
        XCTAssertNotNil(second.file(for: media.items[0]), "Resetting one live instance must not touch another")
        // A new instance arriving after cleanup was queued remains protected
        // by the process namespace, without a check/delete registration race.
        let third = AudioCache(download: { try await probe.download($0) }, maintenance: maintenance)
        defer { third.reset() }
        await third.fill(media, api: api)
        let thirdFile = try XCTUnwrap(third.file(for: media.items[0]))
        gate.release(); await maintenance.waitForIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertEqual(second.file(for: media.items[0]), secondFile)
        XCTAssertEqual(third.file(for: media.items[0]), thirdFile)
        XCTAssertEqual(try Data(contentsOf: secondFile).count, 4)
        XCTAssertEqual(try Data(contentsOf: thirdFile).count, 4)
        XCTAssertEqual(gate.calls, 1, "The process-owned audio cleanup is claimed once")
    }

    @MainActor func testHeldLegacyArtworkRemovalDoesNotBlockCurrentArtworkReadWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for version in [1, 2] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("ArrifyArtwork-v\(version)"), withIntermediateDirectories: true)
        }
        let entered = expectation(description: "Legacy artwork deletion is held")
        let gate = StartupMaintenanceGate(entered: entered)
        let maintenance = CacheStartupMaintenance(temporaryRoot: root, cachesRoot: root, remove: { gate.remove($0) })
        let first = ArtworkDiskCache(maintenance: maintenance)
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(gate.ranOnMainThread)
        let bytes = Data([1, 2, 3, 4])
        await first.write(bytes, scope: "fixture-account", path: "/cover")
        let second = ArtworkDiskCache(maintenance: maintenance)
        let duringCleanup = await second.read(scope: "fixture-account", path: "/cover")
        XCTAssertEqual(duringCleanup, bytes, "Current artwork is usable while obsolete deletion is held")
        gate.release(); await maintenance.waitForIdle()
        let afterCleanup = await first.read(scope: "fixture-account", path: "/cover")
        XCTAssertEqual(afterCleanup, bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ArrifyArtwork-v1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ArrifyArtwork-v2").path))
        XCTAssertEqual(gate.calls, 2, "Repeated construction must not enqueue duplicate legacy pruning")
    }

    @MainActor func testStartupPruningStreamsPastUnrelatedEntriesAndRemovesAllStaleRootsSafely() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let sentinel = outside.appendingPathComponent("keep")
        try Data([7]).write(to: sentinel)
        let link = root.appendingPathComponent("arrify-audio-" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        var stale: [URL] = []
        for _ in 0..<20 {
            let path = root.appendingPathComponent("arrify-audio-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            stale.append(path)
        }
        var unrelated: [URL] = []
        for index in 0..<300 {
            let path = root.appendingPathComponent("unrelated-\(index)")
            try Data([9]).write(to: path)
            unrelated.append(path)
        }
        let candidates = unrelated + [link] + stale + [outside]
        let maintenance = CacheStartupMaintenance(temporaryRoot: root, cachesRoot: root, enumerate: { _, visit in
            // Ordered fixture proves cleanup reaches beyond300 unrelated paths
            // and the former16-deletion cap without collecting them itself.
            for candidate in candidates { visit(candidate) }
        })
        _ = maintenance.makeAudioDirectory()
        await maintenance.waitForIdle()
        XCTAssertEqual(stale.filter { !FileManager.default.fileExists(atPath: $0.path) }.count, 20)
        XCTAssertTrue(unrelated.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([7]))
    }

    @MainActor func testHealthyExpansionFillsSixtyFourAssetsAndBaselineRetainsUsefulFiles() async throws {
        let api = try await api(), manifest = try manifest(Array(1...70))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false)
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.items.count, 64)
        XCTAssertEqual(cache.downloadedBytes, 64 * 4)
        let calls = await probe.calls
        XCTAssertEqual(calls, Array(1...64), "Future media must be filled in queue order, within the bounded window")
        XCTAssertNotNil(cache.file(for: manifest.items[63]))
        XCTAssertNil(cache.file(for: manifest.items[64]))

        cache.configure(PredictiveCachePlan(), cellular: false)
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.items.count, 4)
        XCTAssertEqual(cache.downloadedBytes, 64 * 4, "Leaving expansion must not discard valid future media and force downloads again")
        XCTAssertNotNil(cache.file(for: manifest.items[41]))
        let after = await probe.calls
        XCTAssertEqual(after, calls)
    }

    @MainActor func testHealthyOptedInCellularExpandsBeyondThreeAheadWithinBudgetAndRevokes() async throws {
        let api = try await api(), manifest = try manifest(Array(1...12))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(requestDownload: { try await probe.download($0, multipath: $1) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cellular = ResiliencePath(.cellular, expensive: true)
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        var policy = NetworkResiliencePolicy()
        let baseline = policy.plan(options: options, path: cellular, lowPower: false, lowBattery: false, now: now)
        cache.configure(baseline, cellular: options.cellularPrefetch)
        await cache.fill(manifest, api: api)
        let baselineCalls = await probe.calls
        XCTAssertEqual(baselineCalls, [1, 2, 3, 4])
        let current = try XCTUnwrap(cache.file(for: manifest.items[0]))
        cache.protect([current])

        for _ in 0..<2 { policy.transfer(bytes: 2_000_000, seconds: 1, at: now) }
        var expanded = policy.plan(options: options, path: cellular, lowPower: false, lowBattery: false, now: now)
        XCTAssertEqual(expanded.mode, .fill)
        XCTAssertEqual(expanded.byteLimit, options.cacheSize.bytes)
        // A small fixture budget exercises admission with real four-byte files.
        expanded.byteLimit = 32
        cache.configure(expanded, cellular: options.cellularPrefetch)
        await cache.fill(manifest, api: api)
        let expandedCalls = await probe.calls, requests = await probe.requests, maximumActive = await probe.maximumActive
        XCTAssertEqual(expandedCalls, Array(1...8), "Expansion must pass three ahead without re-downloading the first four")
        XCTAssertEqual(cache.downloadedBytes, 32)
        XCTAssertEqual(cache.file(for: manifest.items[0]), current)
        XCTAssertTrue(cache.items.dropFirst(8).allSatisfy { $0.state == "budget" })
        XCTAssertEqual(maximumActive, 1, "Cellular opt-in must not increase download concurrency")
        XCTAssertEqual(requests.count, 8)
        XCTAssertTrue(requests.allSatisfy { $0.cellular && $0.expensive && !$0.constrained && $0.background })

        options.cellularPrefetch = false
        let revoked = policy.plan(options: options, path: cellular, lowPower: false, lowBattery: false, now: now)
        cache.configure(revoked, cellular: options.cellularPrefetch)
        await cache.fill(manifest, api: api)
        let finalCalls = await probe.calls
        XCTAssertEqual(finalCalls, expandedCalls, "Revocation must prevent new downloads without discarding completed audio")
        XCTAssertEqual(cache.downloadedBytes, 32)
        XCTAssertEqual(cache.file(for: manifest.items[0]), current)
    }

    @MainActor func testExpandedWindowRespectsByteBudgetWithoutDownloadingLaterAssets() async throws {
        let api = try await api(), manifest = try manifest(Array(1...70))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, byteLimit: 12, windowCount: 64), cellular: false)
        await cache.fill(manifest, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3])
        XCTAssertEqual(cache.downloadedBytes, 12)
        XCTAssertEqual(cache.items.filter { $0.state == "ready" }.map(\.id), [1, 2, 3])
        XCTAssertTrue(cache.items.dropFirst(3).allSatisfy { $0.state == "budget" })
    }

    @MainActor func testPredictionTargetUsesRemainingDurationRatherThanFullCurrentTrack() async throws {
        let api = try await api(), manifest = try manifest(Array(1...8))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .preparing, windowCount: 64, targetSeconds: 240), cellular: true)
        await cache.fill(manifest, api: api, position: 100, currentDuration: 120)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3], "Twenty current seconds plus two successors cover the requested four minutes")
        XCTAssertEqual(cache.coverage(current: 1, position: 100, currentDuration: 120), 260)
    }

    @MainActor func testBudgetReductionDuringTransferRejectsCompletedExcessWithoutEvictingCurrent() async throws {
        let api = try await api(), manifest = try manifest([1, 2])
        let entered = expectation(description: "Second asset is held in transfer")
        let probe = ResilienceDownloadProbe(held: [2], entered: { id in if id == 2 { entered.fulfill() } })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try self.manifest([1]), api: api)
        let current = try XCTUnwrap(cache.file(for: manifest.items[0]))
        cache.protect([current])
        let fill = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.configure(PredictiveCachePlan(byteLimit: 4), cellular: false)
        await probe.releaseAll(); await fill.value
        XCTAssertEqual(cache.downloadedBytes, 4)
        XCTAssertEqual(cache.file(for: manifest.items[0]), current)
        XCTAssertNil(cache.file(for: manifest.items[1]))
        XCTAssertEqual(cache.items.first { $0.id == 2 }?.state, "budget")
    }

    @MainActor func testTurningCacheOffRetainsInstalledFileUntilPlayerReleasesIt() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        let installed = try XCTUnwrap(cache.file(for: manifest.items[0]))
        cache.protect([installed])
        cache.configure(PredictiveCachePlan(mode: .off, byteLimit: 0, windowCount: 0, allowDownloads: false), cellular: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertEqual(cache.file(for: manifest.items[0]), installed)
        XCTAssertNil(cache.file(for: manifest.items[1]))
        XCTAssertNil(cache.file(for: manifest.items[2]))
        await cache.fill(manifest, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3], "Off must not schedule another transfer")
        cache.protect([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertEqual(cache.downloadedBytes, 0, "Release of the installed player item must enforce the new budget")
    }

    @MainActor func testOverlappingFillSharesTransferAndCachedLookupDoesNotWaitForNetwork() async throws {
        let api = try await api(), manifest = try manifest([1, 2])
        let entered = expectation(description: "Future download is held")
        let secondVisitedCurrent = expectation(description: "Overlapping fill reaches the cached current item")
        let probe = ResilienceDownloadProbe(held: [2], entered: { id in if id == 2 { entered.fulfill() } })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try self.manifest([1]), api: api)
        let local = try XCTUnwrap(cache.file(for: manifest.items[0]))
        let first = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        var visited = false
        let second = Task {
            await cache.fill(manifest, api: api) {
                if !visited { visited = true; secondVisitedCurrent.fulfill() }
            }
        }
        await fulfillment(of: [secondVisitedCurrent], timeout: 3)
        // A real suspended transfer is still held. There is no time-based fake
        // startup result: the current local file remains synchronously usable.
        XCTAssertEqual(cache.file(for: manifest.items[0]), local)
        XCTAssertEqual(try Data(contentsOf: local), Data([1, 2, 3, 4]))
        let heldCalls = await probe.calls
        XCTAssertEqual(heldCalls, [1, 2])
        let waiting = await probe.waiting
        XCTAssertEqual(waiting, [2])
        await probe.releaseAll(); await first.value; await second.value
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2], "Readers must share one in-flight download")
        XCTAssertNotNil(cache.file(for: manifest.items[1]))
    }

    @MainActor func testReorderedSixtyFourPositionWindowsKeepOneUsefulTransfer() async throws {
        let api = try await api(), manifest = try manifest(Array(1...64))
        let entered = expectation(description: "Second file is held")
        let probe = ResilienceDownloadProbe(held: Set(2...64), entered: { id in if id == 2 { entered.fulfill() } })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        cache.configure(PredictiveCachePlan(mode: .fill, byteLimit: 256, windowCount: 64), cellular: false)
        await cache.fill(try self.manifest([1]), api: api)
        let first = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        var readers: [Task<Void, Never>] = []
        for next in 3...64 {
            let visited = expectation(description: "Reordered pass \(next) reached cached current")
            var notified = false
            let reader = Task {
                await cache.fill(manifest, api: api, prioritizing: [1, next, 2]) {
                    if !notified { notified = true; visited.fulfill() }
                }
            }
            readers.append(reader)
            await fulfillment(of: [visited], timeout: 3)
        }
        let heldCalls = await probe.calls, waiting = await probe.waiting, active = await probe.active
        XCTAssertEqual(heldCalls, [1, 2], "Reordering a retained transfer must not start another one")
        XCTAssertEqual(waiting, [2]); XCTAssertEqual(active, 1)
        XCTAssertEqual(cache.downloadedBytes + cache.reservedBytes, 8)
        await probe.releaseAll(); await first.value
        for reader in readers { await reader.value }
        let calls = await probe.calls, peak = await probe.maximumActive
        XCTAssertEqual(calls, [1, 2, 64] + Array(3...63), "Only the latest requested order may select the next worker")
        XCTAssertEqual(peak, 1); XCTAssertEqual(cache.reservedBytes, 0)
        XCTAssertEqual(cache.downloadedBytes, 256)
    }

    @MainActor func testPlaybackStartupCancelsWithoutWaitingAndReplacementWaitsForDrain() async throws {
        let api = try await api(), original = try manifest([1, 2]), replacement = try manifest([1, 3, 4])
        let entered = expectation(description: "Speculative transfer is held")
        let cancelled = expectation(description: "Speculative transfer observes cancellation")
        let probe = ResilienceDownloadProbe(held: [2], entered: { _ in entered.fulfill() }, cancelled: { _ in cancelled.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try manifest([1]), api: api)
        let current = try XCTUnwrap(cache.file(for: original.items[0]))
        let first = Task { await cache.fill(original, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.prioritizePlaybackStartup()
        XCTAssertTrue(cache.startupPending)
        XCTAssertEqual(cache.file(for: original.items[0]), current, "Local playback remains synchronous while cancellation is held")
        XCTAssertEqual(cache.reservedBytes, 4, "Cancellation cannot release partial-file capacity before the worker drains")
        cache.playbackStarted()
        let visited = expectation(description: "Replacement sees cached current without waiting")
        var notified = false
        let next = Task {
            await cache.fill(replacement, api: api) {
                if !notified { notified = true; visited.fulfill() }
            }
        }
        await fulfillment(of: [cancelled, visited], timeout: 3)
        let callsBeforeDrain = await probe.calls
        XCTAssertEqual(callsBeforeDrain, [1, 2])
        await probe.releaseAll(); await first.value; await next.value
        let calls = await probe.calls, peak = await probe.maximumActive
        XCTAssertEqual(calls, [1, 2, 3, 4]); XCTAssertEqual(peak, 1)
        XCTAssertNil(cache.file(for: original.items[1]))
        XCTAssertTrue(replacement.items.allSatisfy { cache.file(for: $0) != nil })
        XCTAssertEqual(cache.reservedBytes, 0)
    }

    @MainActor func testCachedTransitionInstallsUsefulTransferButDoesNotStartNewWorkUntilProgress() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3, 4])
        let entered = expectation(description: "Future transfer is held")
        let probe = ResilienceDownloadProbe(held: [3], entered: { _ in entered.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try self.manifest([1, 2]), api: api)
        let fill = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.prioritizeCachedTransition(keeping: [2, 3, 4])
        XCTAssertNotNil(cache.file(for: manifest.items[1]))
        await probe.releaseAll(); await fill.value
        XCTAssertTrue(cache.startupPending)
        XCTAssertNotNil(cache.file(for: manifest.items[2]), "A valid completion must install even before local playback progress")
        XCTAssertNil(cache.file(for: manifest.items[3]))
        let heldCalls = await probe.calls
        XCTAssertEqual(heldCalls, [1, 2, 3], "Transition gating must prevent the old reader starting more work")
        cache.playbackStarted()
        await cache.fill(manifest, api: api, prioritizing: [2, 3, 4])
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 4])
        XCTAssertEqual(cache.reservedBytes, 0)
    }

    @MainActor func testCachedTransitionRejectsLateTransferOutsideWitnessedQueue() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3])
        let entered = expectation(description: "Obsolete transfer is held")
        let cancelled = expectation(description: "Obsolete transfer is cancelled")
        let probe = ResilienceDownloadProbe(held: [3], entered: { _ in entered.fulfill() }, cancelled: { _ in cancelled.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try self.manifest([1, 2]), api: api)
        let fill = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.prioritizeCachedTransition(keeping: [2])
        await fulfillment(of: [cancelled], timeout: 3)
        await probe.releaseAll(); await fill.value
        XCTAssertNil(cache.file(for: manifest.items[2]))
        XCTAssertEqual(cache.downloadedBytes, 8)
    }

    @MainActor func testPredictionTargetDoesNotCountOversizedOrFailedMediaAsReadyCoverage() async throws {
        for oversized in [false, true] {
            let api = try await api()
            let manifest = try manifest([1, 2, 3], duration: 600, sizes: [1: oversized ? 257 << 20 : 4])
            let probe = TimedOutCacheProbe()
            let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
            defer { cache.reset() }
            cache.configure(PredictiveCachePlan(mode: .preparing, windowCount: 64, targetSeconds: 300), cellular: true)
            await cache.fill(manifest, api: api)
            let calls = await probe.calls
            XCTAssertEqual(calls, oversized ? [2] : [1, 2], "A long unusable item cannot satisfy the prediction target")
            XCTAssertNotNil(cache.file(for: manifest.items[1]))
            XCTAssertNil(cache.file(for: manifest.items[2]), "Completed useful audio still bounds prediction work")
            XCTAssertEqual(cache.coverage(current: 1, position: 0, currentDuration: 600), 0,
                           "Saving later media must not invent contiguous coverage over a gap")
        }
    }

    @MainActor func testWarmBaselineGraduallyCachesUsefulCellularSuccessorsWithoutFastSamples() async throws {
        let api = try await api(), manifest = try manifest(Array(1...8))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try JSONSerialization.data(withJSONObject: [
            "partial": false, "current_track_id": 1, "position_seconds": 0, "server_time": 1,
            "queue_revision": 1, "owner_device_id": "fixture", "owner_epoch": 1, "intent": 1,
            "playing": true, "observed": "playing", "seek_target_seconds": 0, "seek_intent": 0,
            "play_id": 1, "upcoming_track_ids": Array(2...8)])
        let state = try decoder.decode(PlaybackState.self, from: data)
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.readyPrefixCount(state: state), 4)
        let cellular = ResiliencePath(.cellular, expensive: true)
        var options = NetworkResilienceOptions(); options.cellularPrefetch = true
        var policy = NetworkResiliencePolicy()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        for count in 5...8 {
            let plan = policy.plan(options: options, path: cellular, lowPower: false, lowBattery: false,
                                   now: now, readyPrefix: cache.readyPrefixCount(state: state))
            XCTAssertEqual(plan.windowCount, count)
            cache.configure(plan, cellular: true)
            await cache.fill(manifest, api: api)
            XCTAssertEqual(cache.readyPrefixCount(state: state), count)
            // Simulate completed useful transfers at2Mbps, below the old5Mbps
            // fill floor. Growth resumes after cooldown without fake probes.
            policy.transfer(bytes: 2_000_000, seconds: 8, at: now)
            now = now.addingTimeInterval(31)
        }
        let calls = await probe.calls, maximum = await probe.maximumActive
        XCTAssertEqual(calls, Array(1...8), "Completed assets must never be redownloaded just to obtain measurements")
        XCTAssertEqual(maximum, 1)
        XCTAssertEqual(cache.downloadedBytes, 32)
    }

    @MainActor func testTransferMetricsRequireCurrentPathAndLifecycleAdmissionTicket() {
        var options = NetworkResilienceOptions(); options.predictions = false; options.cellularPrefetch = true
        let resilience = NetworkResilience(options: options, subscribe: { _ in })
        defer { resilience.stop() }
        resilience.networkChanged(.init(.wifi)); resilience.start()
        let wifiTicket = resilience.measurementTicket
        for _ in 0..<2 { resilience.measuredTransfer(bytes: 2_000_000, seconds: 1, ticket: wifiTicket) }
        XCTAssertEqual(resilience.plan.mode, .fill)
        let cellular = ResiliencePath(.cellular, expensive: true)
        resilience.networkChanged(cellular)
        let cellularTicket = resilience.measurementTicket
        XCTAssertNotEqual(cellularTicket, wifiTicket)
        for _ in 0..<2 { resilience.measuredTransfer(bytes: 2_000_000, seconds: 1, ticket: wifiTicket) }
        XCTAssertEqual(resilience.plan.mode, .baseline, "A late old-path completion cannot qualify cellular fill")
        resilience.measuredTransfer(bytes: 2_000_000, seconds: 1, ticket: cellularTicket)
        XCTAssertEqual(resilience.plan.mode, .baseline)
        resilience.measuredTransfer(bytes: 2_000_000, seconds: 1, ticket: cellularTicket)
        XCTAssertEqual(resilience.plan.mode, .fill)
        resilience.networkChanged(cellular)
        XCTAssertEqual(resilience.measurementTicket, cellularTicket, "Equivalent path observations must preserve valid measurements")
        resilience.stop(); resilience.start(); resilience.networkChanged(cellular)
        XCTAssertNotEqual(resilience.measurementTicket, cellularTicket)
        for _ in 0..<2 { resilience.measuredTransfer(bytes: 2_000_000, seconds: 1, ticket: cellularTicket) }
        XCTAssertEqual(resilience.plan.mode, .baseline, "Previous account/lifecycle completions cannot qualify a new cache")
    }

    @MainActor func testStoragePressureSkipsLargeCandidateWhenLaterSmallFileFits() async throws {
        let api = try await api(), manifest = try manifest([1, 2], sizes: [1: 8])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { (128 << 20) + 4 })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, [2])
        XCTAssertEqual(cache.items.first?.state, "storage-full")
        XCTAssertEqual(cache.downloadedBytes, 4)
        XCTAssertNotNil(cache.file(for: manifest.items[1]))
    }

    @MainActor func testRealPathRestorationAdmitsOneRetryWithoutEquivalentCallbackStorms() async throws {
        let api = try await api(), manifest = try manifest([1])
        let probe = TimedOutCacheProbe(), clock = CacheRetryClock()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 }, uptime: { clock.now })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(), cellular: true)
        let cellular = ResiliencePath(.cellular, expensive: true), wifi = ResiliencePath(.wifi)
        cache.networkChanged(cellular)
        await cache.fill(manifest, api: api)
        cache.networkChanged(wifi)
        await cache.fill(manifest, api: api)
        for _ in 0..<10 { cache.networkChanged(wifi); await cache.fill(manifest, api: api) }
        cache.networkChanged(.init(.unavailable)); cache.networkChanged(cellular)
        await cache.fill(manifest, api: api)
        let beforeCooldown = await probe.calls
        XCTAssertEqual(beforeCooldown, [1, 1], "Equivalent updates and rapid flapping cannot reset backoff")
        clock.now = 31
        cache.networkChanged(wifi)
        await cache.fill(manifest, api: api)
        clock.now = 61
        await cache.fill(manifest, api: api)
        let afterRestoration = await probe.calls
        XCTAssertEqual(afterRestoration, [1, 1, 1], "Restoration admits work but preserves increasing failure history")
    }

    @MainActor func testRestoredPathRetriesOnlyNearestCoolingAsset() async throws {
        let api = try await api(), manifest = try manifest([1, 2])
        let probe = TimedOutCacheProbe(failing: [1, 2]), clock = CacheRetryClock()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 }, uptime: { clock.now })
        defer { cache.reset() }
        cache.networkChanged(.init(.cellular, expensive: true))
        await cache.fill(manifest, api: api)
        cache.networkChanged(.init(.wifi))
        await cache.fill(manifest, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 1], "Restoration must not release every failed asset into a retry burst")
    }

    @MainActor func testTimedOutLargeAssetBacksOffWhileSmallSuccessorsBecomeReady() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3], sizes: [1: 108_347_819])
        let probe = TimedOutCacheProbe(), clock = CacheRetryClock()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 }, uptime: { clock.now })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        for _ in 0..<10 { await cache.fill(manifest, api: api) }
        var calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3], "A failing large file must not monopolize every scheduler pass")
        XCTAssertNotNil(cache.file(for: manifest.items[1]))
        XCTAssertNotNil(cache.file(for: manifest.items[2]))
        XCTAssertEqual(cache.downloadedBytes, 8)
        XCTAssertEqual(cache.reservedBytes, 0)
        clock.now = 30
        await cache.fill(manifest, api: api)
        clock.now = 60
        await cache.fill(manifest, api: api)
        calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 1], "The second failure must back off longer than the first")
        clock.now = 90
        await cache.fill(manifest, api: api)
        calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 1, 1])
        // New source bytes must not inherit the old representation's failure.
        await cache.fill(try self.manifest([1], sizes: [1: 108_347_819], revision: "fixture-v2"), api: api)
        calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 1, 1, 1])
        cache.reset()
        await cache.fill(manifest, api: api)
        calls = await probe.calls
        XCTAssertEqual(Array(calls.suffix(3)), [1, 2, 3], "Account reset must clear private retry history")
    }

    @MainActor func testResetKeepsCancelledWorkerSlotUntilItsLateCompletion() async throws {
        let api = try await api(), old = try manifest([1]), replacement = try manifest([2])
        let entered = expectation(description: "Old account worker is held")
        let cancelled = expectation(description: "Old account worker is cancelled")
        let probe = ResilienceDownloadProbe(held: [1], entered: { _ in entered.fulfill() }, cancelled: { _ in cancelled.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        let first = Task { await cache.fill(old, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.reset()
        let next = Task { await cache.fill(replacement, api: api) }
        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertEqual(cache.downloadedBytes, 0); XCTAssertEqual(cache.reservedBytes, 4)
        await probe.releaseAll(); await first.value; await next.value
        let peak = await probe.maximumActive, calls = await probe.calls
        XCTAssertEqual(peak, 1); XCTAssertEqual(calls, [1, 2])
        XCTAssertNil(cache.file(for: old.items[0])); XCTAssertNotNil(cache.file(for: replacement.items[0]))
        XCTAssertEqual(cache.reservedBytes, 0)
    }

    @MainActor func testReorderedWaiterRechecksReducedBudgetAndStorageAfterDrain() async throws {
        for reduceBudget in [true, false] {
            let api = try await api(), manifest = try manifest([1, 2, 3])
            let entered = expectation(description: "Transfer held before changing capacity")
            let visited = expectation(description: "Reordered waiter reaches current")
            let probe = ResilienceDownloadProbe(held: [2], entered: { _ in entered.fulfill() })
            var available: Int64 = 2 << 30
            let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { available })
            defer { cache.reset(); Task { await probe.releaseAll() } }
            cache.configure(PredictiveCachePlan(byteLimit: 12), cellular: false)
            await cache.fill(try self.manifest([1]), api: api)
            let current = try XCTUnwrap(cache.file(for: manifest.items[0])); cache.protect([current])
            let first = Task { await cache.fill(manifest, api: api) }
            await fulfillment(of: [entered], timeout: 3)
            var notified = false
            let next = Task {
                await cache.fill(manifest, api: api, prioritizing: [1, 3, 2]) {
                    if !notified { notified = true; visited.fulfill() }
                }
            }
            await fulfillment(of: [visited], timeout: 3)
            XCTAssertEqual(cache.downloadedBytes + cache.reservedBytes, 8)
            if reduceBudget { cache.configure(PredictiveCachePlan(byteLimit: 4), cellular: false) }
            else { available = 128 << 20 }
            await probe.releaseAll(); await first.value; await next.value
            let calls = await probe.calls, peak = await probe.maximumActive
            XCTAssertEqual(calls, [1, 2]); XCTAssertEqual(peak, 1)
            XCTAssertNil(cache.file(for: manifest.items[2]))
            XCTAssertEqual(cache.items.first { $0.id == 3 }?.state, reduceBudget ? "budget" : "storage-full")
            XCTAssertEqual(cache.file(for: manifest.items[0]), current)
            XCTAssertLessThanOrEqual(cache.downloadedBytes, cache.plan.byteLimit)
            XCTAssertEqual(cache.reservedBytes, 0)
        }
    }

    @MainActor func testStorageReserveAndUnknownCapacityStopPrefetch() async throws {
        let api = try await api(), manifest = try manifest([1])
        let capacities: [Int64?] = [nil, (128 << 20) + 3]
        for available in capacities {
            let probe = ResilienceDownloadProbe()
            let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { available })
            await cache.fill(manifest, api: api)
            let calls = await probe.calls
            XCTAssertTrue(calls.isEmpty)
            XCTAssertEqual(cache.items.first?.state, "storage-full")
            XCTAssertEqual(cache.downloadedBytes, 0)
            cache.reset()
        }
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { (128 << 20) + 4 })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        XCTAssertNotNil(cache.file(for: manifest.items[0]), "The exact reserve boundary permits the asset")
    }

    @MainActor func testQueueReplacementRejectsOldDownloadAndPreservesInstalledBytes() async throws {
        let api = try await api(), oldManifest = try manifest([1, 2]), newManifest = try manifest([3, 4])
        let entered = expectation(description: "Old successor download is held")
        let probe = ResilienceDownloadProbe(held: [2], entered: { id in if id == 2 { entered.fulfill() } })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        await cache.fill(try self.manifest([1]), api: api)
        let installed = try XCTUnwrap(cache.file(for: oldManifest.items[0]))
        cache.protect([installed])
        let obsolete = Task { await cache.fill(oldManifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        let replacement = Task { await cache.fill(newManifest, api: api) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        await probe.releaseAll(); await obsolete.value; await replacement.value
        XCTAssertNil(cache.file(for: oldManifest.items[1]))
        XCTAssertTrue(newManifest.items.allSatisfy { cache.file(for: $0) != nil })
        XCTAssertEqual(cache.items.map(\.id), [3, 4])
        XCTAssertEqual(cache.downloadedBytes, 12, "Installed retained bytes still count against the budget")
        cache.protect([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path), "Queue replacement must preserve completed bytes without budget pressure")
        XCTAssertEqual(cache.downloadedBytes, 12)
    }

    @MainActor func testCoverageCountsRepeatedQueueOccurrencesAndStopsAtUnavailableMedia() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120, queue: [1, 2, 1, 3]), 450)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120, queue: [2, 1]), 0)
        let missing = try XCTUnwrap(cache.file(for: manifest.items[1]))
        try FileManager.default.removeItem(at: missing)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120, queue: [1, 2, 1, 3]), 90,
                       "Metadata alone must not claim audio that is no longer on disk")
    }

    @MainActor func testCoverageRejectsTruncatedAndBypassedFiles() async throws {
        let api = try await api(), manifest = try manifest([1, 2, 3])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        await cache.fill(manifest, api: api)
        let second = try XCTUnwrap(cache.file(for: manifest.items[1]))
        try Data([1]).write(to: second)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120), 90)
        let first = try XCTUnwrap(cache.file(for: manifest.items[0]))
        cache.bypass(1, matching: first)
        XCTAssertEqual(cache.coverage(current: 1, position: 30, currentDuration: 120), 0)
    }

    @MainActor func testRequestOptionsRespectCellularPreferenceAndIndependentMultipathSwitch() async throws {
        let saved = NetworkResilienceSettings.current
        defer { NetworkResilienceSettings.save(saved) }
        var options = saved; options.multipath = false; NetworkResilienceSettings.save(options)
        let api = try await api(), probe = ResilienceDownloadProbe()
        let cache = AudioCache(requestDownload: { request, multipath in try await probe.download(request, multipath: multipath) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(), cellular: false)
        await cache.fill(try manifest([1]), api: api)
        options.multipath = true; NetworkResilienceSettings.save(options)
        cache.configure(PredictiveCachePlan(), cellular: true)
        await cache.fill(try manifest([2]), api: api)
        let requests = await probe.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first), second = try XCTUnwrap(requests.last)
        XCTAssertFalse(first.cellular); XCTAssertFalse(first.expensive); XCTAssertFalse(first.multipath)
        XCTAssertTrue(second.cellular); XCTAssertTrue(second.expensive)
        XCTAssertEqual(second.multipath, !ProcessInfo.processInfo.isLowPowerModeEnabled)
        XCTAssertTrue(requests.allSatisfy { !$0.constrained && $0.background })
    }

    @MainActor func testVerifiedHomeAndPublicCacheTransfersUseTheSameTransportPreferences() async throws {
        let saved = NetworkResilienceSettings.current
        defer { NetworkResilienceSettings.save(saved) }
        let transport = CacheRouteEvidenceTransport(entered: {}, holdPublicProof: false)
        let client = APIClient(transport: transport, store: UITestStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test",
                               username: "fixture", password: "fixture", deviceName: "Test")
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(requestDownload: { request, multipath in
            try await probe.download(request, multipath: multipath)
        }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        var trackID = 0
        for home in [false, true] {
            for multipathEnabled in [false, true] {
                for cellularAllowed in [false, true] {
                    trackID += 1
                    await transport.setHomeAvailable(home)
                    await client.networkChanged()
                    var options = saved; options.multipath = multipathEnabled
                    NetworkResilienceSettings.save(options)
                    cache.configure(PredictiveCachePlan(), cellular: cellularAllowed)
                    await cache.fill(try manifest([trackID]), api: client)
                    let requests = await probe.requests
                    let request = try XCTUnwrap(requests.last)
                    XCTAssertEqual(requests.count, trackID, "Each case must make a new uncached transfer")
                    XCTAssertEqual(request.url.host, home ? "home.test" : "public.test", "The request must use the actually verified selected origin")
                    XCTAssertEqual(request.url.lastPathComponent, String(trackID))
                    XCTAssertEqual(request.multipath, multipathEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled,
                                   "Origin designation must not change the user's multipath choice")
                    XCTAssertEqual(request.cellular, cellularAllowed)
                    XCTAssertEqual(request.expensive, cellularAllowed)
                    XCTAssertFalse(request.constrained)
                    XCTAssertTrue(request.background)
                    XCTAssertEqual(cache.items.first?.state, "ready")
                }
            }
        }
    }

    @MainActor func testRevokingCellularPrefetchRejectsLateCompletion() async throws {
        let api = try await api(), manifest = try manifest([1])
        let entered = expectation(description: "Cellular-enabled prefetch entered")
        let probe = ResilienceDownloadProbe(held: [1], entered: { _ in entered.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        cache.configure(PredictiveCachePlan(), cellular: true)
        let fill = Task { await cache.fill(manifest, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        cache.configure(PredictiveCachePlan(), cellular: false)
        // The fixture deliberately completes after cancellation, exercising the
        // installation fence rather than trusting cooperative cancellation.
        await probe.releaseAll(); await fill.value
        XCTAssertNil(cache.file(for: manifest.items[0]))
        XCTAssertEqual(cache.downloadedBytes, 0)
    }

    @MainActor func testPredictionSubscriptionNeverOverlapsAndIgnoresCancelledConsumer() async {
        let first = expectation(description: "First subscription starts"), second = expectation(description: "Replacement subscription starts")
        let probe = ResiliencePredictionProbe { count in if count == 1 { first.fulfill() }; if count == 2 { second.fulfill() } }
        let resilience = NetworkResilience(options: NetworkResilienceOptions(), subscribe: { try await probe.subscribe($0) })
        defer { resilience.stop(); probe.finishAll() }
        resilience.networkChanged(ResiliencePath(.wifi)); resilience.start(); resilience.start()
        await fulfillment(of: [first], timeout: 3)
        probe.emit(prediction(), to: 0)
        XCTAssertEqual(resilience.predictionStatus, "Cellular prediction received")
        resilience.executionAllowed(false)
        let stoppedStatus = resilience.predictionStatus
        resilience.executionAllowed(true)
        resilience.networkChanged(ResiliencePath(.cellular))
        XCTAssertEqual(probe.starts, 1, "Cancellation must complete before another consumer is installed")
        probe.emit(prediction(), to: 0)
        XCTAssertEqual(resilience.predictionStatus, stoppedStatus, "Late provider delivery must not revive cancelled advice")
        probe.finish(0)
        await fulfillment(of: [second], timeout: 3)
        XCTAssertEqual(probe.maximumActive, 1)
        probe.emit(prediction(), to: 1)
        XCTAssertEqual(resilience.predictionStatus, "Cellular prediction received")
        resilience.stop()
        let status = resilience.predictionStatus
        probe.emit([], to: 1)
        XCTAssertEqual(resilience.predictionStatus, status)
    }

    @MainActor func testDisablingPredictionsCancelsOneSubscriptionAndRejectsStaleAdvice() async {
        let saved = NetworkResilienceSettings.current
        defer { NetworkResilienceSettings.save(saved) }
        let started = expectation(description: "Prediction subscription starts")
        let probe = ResiliencePredictionProbe { _ in started.fulfill() }
        let resilience = NetworkResilience(options: NetworkResilienceOptions(), subscribe: { try await probe.subscribe($0) })
        defer { resilience.stop(); probe.finishAll() }
        resilience.networkChanged(ResiliencePath(.wifi)); resilience.start()
        await fulfillment(of: [started], timeout: 3)
        probe.emit(prediction(), to: 0)
        resilience.options.predictions = false
        let status = resilience.predictionStatus
        probe.emit(prediction(), to: 0)
        XCTAssertEqual(resilience.predictionStatus, status)
        XCTAssertNil(resilience.plan.targetSeconds)
        probe.finish(0)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(probe.starts, 1)
        XCTAssertEqual(probe.active, 0)
    }

    @MainActor func testUnsupportedPredictionsDoNotRetryOnNetworkOrLifecycleChanges() async {
        let entered = expectation(description: "Unsupported provider queried once")
        var calls = 0
        let resilience = NetworkResilience(options: NetworkResilienceOptions(), subscribe: { _ in
            calls += 1; if calls == 1 { entered.fulfill() }
            throw PredictionSourceError.unsupported
        })
        defer { resilience.stop() }
        resilience.start()
        await fulfillment(of: [entered], timeout: 3)
        for _ in 0..<5 {
            resilience.executionAllowed(false); resilience.executionAllowed(true)
            resilience.networkChanged(ResiliencePath(.wifi)); resilience.refresh()
            await Task.yield()
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(resilience.predictionStatus, "Predictions unavailable on this device")
        XCTAssertNil(resilience.plan.targetSeconds)
    }

    @MainActor func testPredictionFailureClearsAdviceAndDoesNotSpinDuringCooldown() async {
        let entered = expectation(description: "Prediction provider fails")
        var calls = 0
        let advice = prediction()
        let resilience = NetworkResilience(options: NetworkResilienceOptions(), subscribe: { receive in
            calls += 1; receive(advice)
            if calls == 1 { entered.fulfill() }
            throw PredictionSourceError.unavailable
        })
        defer { resilience.stop() }
        resilience.networkChanged(ResiliencePath(.wifi)); resilience.start()
        await fulfillment(of: [entered], timeout: 3)
        for _ in 0..<5 {
            resilience.networkChanged(ResiliencePath(.cellular)); resilience.refresh()
            resilience.networkChanged(ResiliencePath(.wifi)); resilience.refresh()
            await Task.yield()
        }
        XCTAssertEqual(calls, 1, "Path updates must not create an immediate retry loop")
        XCTAssertNil(resilience.plan.targetSeconds)
        XCTAssertEqual(resilience.predictionStatus, "Predictions temporarily unavailable")
    }

    @MainActor func testShortManifestRetainsInstalledSuccessorsAsReusableCacheAfterPlayerReleasesThem() async throws {
        let api = try await api(), full = try manifest([1, 2, 3, 4]), currentOnly = try manifest([1])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        await cache.fill(full, api: api)
        let urls = try full.items.map { try XCTUnwrap(cache.file(for: $0)) }
        // The player protects current plus queued successors. A current-only
        // response must not move those successors out of completed-file lookup.
        cache.protect(Set(urls))
        await cache.fill(currentOnly, api: api)
        XCTAssertEqual(full.items.compactMap { cache.file(for: $0) }, urls,
                       "A shorter manifest must keep installed successors discoverable")
        cache.protect([])
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                      "Releasing player items must not delete healthy retained cache")
        XCTAssertEqual(full.items.compactMap { cache.file(for: $0) }, urls)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 4], "No replacement server download is necessary")
    }

    @MainActor func testShortManifestRetainsAllCompletedFilesWithoutRedownloadingOnExpansion() async throws {
        let api = try await api(), expanded = try manifest(Array(1...64)), short = try manifest(Array(1...4))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false)
        await cache.fill(expanded, api: api)
        let originals = try expanded.items.map { try XCTUnwrap(cache.file(for: $0)) }
        cache.protect([originals[0]])
        await cache.fill(short, api: api)
        XCTAssertEqual(cache.items.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(cache.downloadedBytes, 256, "Manifest contraction must not become completed-file eviction")
        XCTAssertEqual(cache.coverage(current: 1, position: 0, currentDuration: 120), 480,
                       "Retained bytes do not expand the currently authorized metadata window")
        XCTAssertEqual(expanded.items.compactMap { cache.file(for: $0) }, originals)
        await cache.fill(expanded, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, Array(1...64))
        XCTAssertEqual(expanded.items.compactMap { cache.file(for: $0) }, originals)
    }

    @MainActor func testNewQueueReclaimsOnlyUnrequestedFilesNeededForAdmission() async throws {
        let api = try await api(), original = try manifest([1, 2, 3, 4]), next = try manifest([3, 4, 5, 6])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(byteLimit: 16), cellular: false)
        await cache.fill(original, api: api)
        let useful = try original.items.suffix(2).map { try XCTUnwrap(cache.file(for: $0)) }
        await cache.fill(next, api: api)
        await cache.fill(next, api: api)
        XCTAssertEqual(cache.downloadedBytes, 16)
        XCTAssertNil(cache.file(for: original.items[0])); XCTAssertNil(cache.file(for: original.items[1]))
        XCTAssertEqual(next.items.prefix(2).compactMap { cache.file(for: $0) }, useful)
        XCTAssertTrue(next.items.allSatisfy { cache.file(for: $0) != nil })
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 4, 5, 6], "Refilling a full requested queue must not cycle its ready files")
    }

    @MainActor func testAdmissionCanReplaceFartherRequestedFilesWithoutCyclingNearerFiles() async throws {
        let api = try await api(), far = try manifest([3, 4]), full = try manifest([1, 2, 3, 4])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(byteLimit: 8), cellular: false)
        await cache.fill(far, api: api)
        await cache.fill(full, api: api)
        await cache.fill(full, api: api)
        XCTAssertEqual(cache.downloadedBytes, 8)
        XCTAssertEqual(cache.items.filter { $0.state == "ready" }.map(\.id), [1, 2])
        XCTAssertTrue(cache.items.suffix(2).allSatisfy { $0.state == "budget" })
        let calls = await probe.calls
        XCTAssertEqual(calls, [3, 4, 1, 2])
    }

    @MainActor func testReducedLimitAndOffReachFilesOutsideTheLatestManifest() async throws {
        let api = try await api(), expanded = try manifest(Array(1...8)), short = try manifest([1, 2])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, byteLimit: 32, windowCount: 64), cellular: false)
        await cache.fill(expanded, api: api)
        let original = try expanded.items.map { try XCTUnwrap(cache.file(for: $0)) }
        cache.protect([original[0]])
        await cache.fill(short, api: api)
        cache.configure(PredictiveCachePlan(byteLimit: 12), cellular: false)
        XCTAssertEqual(cache.downloadedBytes, 12)
        XCTAssertTrue(original.prefix(3).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(original.dropFirst(3).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        cache.configure(PredictiveCachePlan(mode: .off, byteLimit: 0, windowCount: 0, allowDownloads: false), cellular: false)
        XCTAssertEqual(cache.downloadedBytes, 4)
        XCTAssertTrue(original.dropFirst().allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        cache.protect([])
        XCTAssertEqual(cache.downloadedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original[0].path))
    }

    @MainActor func testPublicAndHomeRouteGrantChangesReuseTheSameCompletedRepresentation() async throws {
        for initialHome in [false, true] {
            let transport = CacheRouteEvidenceTransport(entered: {}, holdPublicProof: false)
            await transport.setHomeAvailable(initialHome)
            let client = APIClient(transport: transport, store: UITestStore())
            try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test",
                                   username: "fixture", password: "fixture", deviceName: "Test")
            let probe = ResilienceDownloadProbe()
            let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
            defer { cache.reset() }
            var completed: URL?
            for (index, home) in [initialHome, !initialHome, initialHome].enumerated() {
                await transport.setHomeAvailable(home)
                await client.networkChanged()
                // A stream capability may be reissued with a different path,
                // query and expiry while its media identity remains unchanged.
                let path = index == 1 ? "/api/v1/stream/reissued/1" : "/api/v1/stream/1"
                let item: [String: Any] = ["track_id": 1, "source_revision": "fixture-v1", "profile": "original",
                    "state": "ready", "size_bytes": 4, "mime_type": "audio/mpeg", "duration_seconds": 120,
                    "url": path + "?native_grant=fixture-\(index)&profile=original",
                    "url_expires": Int(Date().timeIntervalSince1970) + 3600 + index * 900]
                let raw = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1,
                    "retry_after_seconds": 1, "items": [item]])
                let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
                let media = try decoder.decode(Manifest.self, from: raw)
                let route = try await client.mediaURL(media.items[0])
                XCTAssertEqual(route.host, home ? "home.test" : "public.test", "Exercise actual verified public/home selection in both directions")
                let connection = await client.connection()
                XCTAssertEqual(connection.home, home)
                await cache.fill(media, api: client)
                let file = try XCTUnwrap(cache.file(for: media.items[0]))
                if let completed { XCTAssertEqual(file, completed, "Server route and capability renewal must not change the cache key") }
                else { completed = file }
                XCTAssertEqual(cache.items.first?.state, "ready")
                XCTAssertEqual(cache.downloadedBytes, 4)
                XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3, 4]))
            }
            let downloads = await probe.calls
            XCTAssertEqual(downloads, [1], "Switching public↔home must reuse bytes rather than duplicate the download")
        }
    }

    @MainActor func testRetainedFilesStillRequireMatchingSourceAndQualityAndAreClearedOnReset() async throws {
        let api = try await api(), original = try manifest([1, 2, 3, 4])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        await cache.fill(original, api: api)
        let originalURLs = try original.items.map { try XCTUnwrap(cache.file(for: $0)) }
        await cache.fill(try manifest([1]), api: api)
        for (id, source, profile) in [(3, "fixture-v2", "original"), (4, "fixture-v1", "aac")] {
            let revised = try retentionManifest([id], source: source, profile: profile)
            XCTAssertNil(cache.file(for: revised.items[0]), "Retaining bytes must not authorize a different media identity")
            XCTAssertTrue(FileManager.default.fileExists(atPath: originalURLs[id - 1].path), "A mismatched lookup must not delete a usable representation")
            XCTAssertEqual(cache.file(for: original.items[id - 1]), originalURLs[id - 1])
            await cache.fill(revised, api: api)
            XCTAssertNotNil(cache.file(for: revised.items[0]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: originalURLs[id - 1].path), "A completed replacement may retire the old representation")
        }
        XCTAssertEqual(cache.downloadedBytes, 16)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 4, 3, 4])
        cache.reset()
        XCTAssertEqual(cache.downloadedBytes, 0)
        XCTAssertTrue(originalURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(original.items.allSatisfy { cache.file(for: $0) == nil })
    }

    @MainActor func testReplacementCanReclaimOlderRepresentationOnlyWhenRealDownloadNeedsItsBudget() async throws {
        let api = try await api(), original = try manifest([1]), changed = try manifest([1], revision: "fixture-v2")
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(byteLimit: 4), cellular: false)
        await cache.fill(original, api: api)
        let old = try XCTUnwrap(cache.file(for: original.items[0]))
        XCTAssertNil(cache.file(for: changed.items[0]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "Lookup alone must preserve the original completed file")
        await cache.fill(changed, api: api)
        XCTAssertNotNil(cache.file(for: changed.items[0]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "Actual replacement may reclaim the old bytes to respect the budget")
        XCTAssertEqual(cache.downloadedBytes, 4)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 1])
    }

    @MainActor func testBypassedSameRepresentationCanBeReplacedWithinFullCacheBudget() async throws {
        let api = try await api(), media = try manifest([1])
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(byteLimit: 4), cellular: false)
        await cache.fill(media, api: api)
        let old = try XCTUnwrap(cache.file(for: media.items[0]))
        cache.bypass(1, matching: old)
        XCTAssertNil(cache.file(for: media.items[0]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        await cache.fill(media, api: api)
        let replacement = try XCTUnwrap(cache.file(for: media.items[0]), "A bypassed resident must not permanently consume the only slot for its own replacement")
        XCTAssertNotEqual(replacement, old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(cache.downloadedBytes, 4)
        XCTAssertEqual(cache.items.first?.state, "ready")
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 1])
    }

    @MainActor func testEntryBoundIncludesRetainedAndInstalledRetiredFilesAcrossQueues() async throws {
        let api = try await api(), old = try manifest(Array(1...64)), next = try manifest(Array(65...128))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false)
        await cache.fill(old, api: api)
        let installed = try XCTUnwrap(cache.file(for: old.items[0]))
        cache.protect([installed])
        await cache.fill(next, api: api)
        XCTAssertEqual(cache.downloadedBytes, 256, "Installed retained bytes consume an entry until budget reclamation")
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertEqual(cache.file(for: old.items[0]), installed)
        XCTAssertTrue(old.items.dropFirst().allSatisfy { cache.file(for: $0) == nil })
        XCTAssertTrue(next.items.dropLast().allSatisfy { cache.file(for: $0) != nil })
        XCTAssertNil(cache.file(for: next.items[63]))
        let boundedCalls = await probe.calls
        XCTAssertEqual(boundedCalls, Array(1...127))
        cache.protect([])
        await cache.fill(next, api: api)
        XCTAssertEqual(cache.downloadedBytes, 256)
        let calls = await probe.calls
        XCTAssertEqual(calls, Array(1...128))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
    }

    @MainActor func testOversizedWindowPlanCannotExceedSixtyFourFiles() async throws {
        let api = try await api(), all = try manifest(Array(1...128))
        let probe = ResilienceDownloadProbe()
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset() }
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 128), cellular: false)
        await cache.fill(all, api: api)
        XCTAssertEqual(cache.items.count, 64)
        XCTAssertEqual(cache.downloadedBytes, 256)
        let calls = await probe.calls
        XCTAssertEqual(calls, Array(1...64))
    }

    @MainActor func testImpossibleAdmissionPreservesUsableRetainedFiles() async throws {
        for storagePressure in [false, true] {
            let api = try await api(), original = try manifest([1, 2, 3, 4])
            let probe = ResilienceDownloadProbe()
            var available: Int64 = 2 << 30
            let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { available })
            defer { cache.reset() }
            cache.configure(PredictiveCachePlan(byteLimit: 16), cellular: false)
            await cache.fill(original, api: api)
            let urls = try original.items.map { try XCTUnwrap(cache.file(for: $0)) }
            cache.protect([urls[0]])
            if storagePressure { available = (128 << 20) - 20 }
            let next = try retentionManifest([5], size: storagePressure ? 4 : 16)
            await cache.fill(next, api: api)
            XCTAssertEqual(cache.downloadedBytes, 16)
            XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            XCTAssertEqual(cache.items.first?.state, storagePressure ? "storage-full" : "budget")
            let calls = await probe.calls
            XCTAssertEqual(calls, [1, 2, 3, 4], "An impossible incoming asset must not evict then fail")
        }
    }

    @MainActor func testStorageAdmissionReclaimsOnlyRequiredUnrequestedBytes() async throws {
        let api = try await api(), original = try manifest([1, 2, 3, 4])
        let probe = ResilienceDownloadProbe()
        var constrained = false, originals: [URL] = []
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: {
            if !constrained { return 2 << 30 }
            let released = originals.filter { !FileManager.default.fileExists(atPath: $0.path) }.count
            return Int64(128 << 20) + 3 + Int64(released * 4)
        })
        defer { cache.reset() }
        await cache.fill(original, api: api)
        originals = try original.items.map { try XCTUnwrap(cache.file(for: $0)) }
        constrained = true
        await cache.fill(try manifest([5]), api: api)
        XCTAssertEqual(originals.filter { FileManager.default.fileExists(atPath: $0.path) }.count, 3)
        XCTAssertEqual(cache.downloadedBytes, 16)
        let calls = await probe.calls
        XCTAssertEqual(calls, [1, 2, 3, 4, 5])
    }

    @MainActor func testShortManifestCancelsObsoleteTransferWithoutDiscardingCompletedFiles() async throws {
        let api = try await api(), expanded = try manifest(Array(1...64)), short = try manifest(Array(1...4))
        let entered = expectation(description: "Expanded window reaches held transfer")
        let cancelled = expectation(description: "Contraction cancels obsolete transfer")
        let probe = ResilienceDownloadProbe(held: [6], entered: { _ in entered.fulfill() }, cancelled: { _ in cancelled.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.releaseAll() } }
        cache.configure(PredictiveCachePlan(mode: .fill, windowCount: 64), cellular: false)
        let first = Task { await cache.fill(expanded, api: api) }
        await fulfillment(of: [entered], timeout: 3)
        let fifth = try XCTUnwrap(cache.file(for: expanded.items[4]))
        await cache.fill(short, api: api)
        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertEqual(cache.downloadedBytes, 20)
        XCTAssertEqual(cache.reservedBytes, 4, "Cancellation keeps its reservation until the worker drains")
        XCTAssertEqual(cache.file(for: expanded.items[4]), fifth)
        await probe.releaseAll(); await first.value
        XCTAssertNil(cache.file(for: expanded.items[5]), "A stale download completion cannot be installed")
        await cache.fill(expanded, api: api)
        let calls = await probe.calls
        XCTAssertEqual(calls, Array(1...6) + Array(6...64))
        XCTAssertEqual(cache.file(for: expanded.items[4]), fifth)
        XCTAssertEqual(cache.downloadedBytes, 256); XCTAssertEqual(cache.reservedBytes, 0)
    }

    private func retentionManifest(_ ids: [Int], source: String = "fixture-v1", profile: String = "original", size: Int = 4) throws -> Manifest {
        let items = ids.map { id in
            ["track_id": id, "source_revision": source, "profile": profile, "state": "ready",
             "size_bytes": size, "mime_type": "audio/mpeg", "duration_seconds": 120,
             "url": "/api/v1/stream/\(id)"] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1,
                                                               "retry_after_seconds": 1, "items": items])
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Manifest.self, from: data)
    }

    private func prediction() -> [NetworkPrediction] {
        [NetworkPrediction(start: Date().addingTimeInterval(120), duration: 600, impact: .high, confidence: .high)]
    }
}

@MainActor private final class CacheRetryClock { var now: TimeInterval = 0 }

private actor TimedOutCacheProbe {
    private(set) var calls: [Int] = []
    private let failing: Set<Int>
    init(failing: Set<Int> = [1]) { self.failing = failing }
    func download(_ url: URL) throws -> (URL, URLResponse) {
        let id = Int(url.lastPathComponent) ?? -1
        calls.append(id)
        if failing.contains(id) { throw URLError(.timedOut) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: file)
        return (file, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}

private actor ResilienceDownloadProbe {
    struct Request: Sendable {
        let url: URL
        let cellular: Bool
        let expensive: Bool
        let constrained: Bool
        let background: Bool
        let multipath: Bool
    }
    private(set) var calls: [Int] = []
    private(set) var requests: [Request] = []
    private(set) var active = 0
    private(set) var maximumActive = 0
    private var held: Set<Int>
    private var gates: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private let entered: @Sendable (Int) -> Void
    private let cancelled: @Sendable (Int) -> Void
    var waiting: Set<Int> { Set(gates.keys) }
    init(held: Set<Int> = [], entered: @escaping @Sendable (Int) -> Void = { _ in }, cancelled: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.held = held; self.entered = entered; self.cancelled = cancelled
    }
    func download(_ request: URLRequest, multipath: Bool) async throws -> (URL, URLResponse) {
        requests.append(Request(url: try XCTUnwrap(request.url), cellular: request.allowsCellularAccess, expensive: request.allowsExpensiveNetworkAccess,
                                constrained: request.allowsConstrainedNetworkAccess,
                                background: request.networkServiceType == .background, multipath: multipath))
        return try await download(XCTUnwrap(request.url))
    }
    func download(_ url: URL) async throws -> (URL, URLResponse) {
        let id = Int(url.lastPathComponent) ?? -1
        calls.append(id)
        active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if held.contains(id) {
            // Completion remains under test control even after cancellation.
            let cancelled = cancelled
            await withTaskCancellationHandler {
                await withCheckedContinuation { gates[id, default: []].append($0); entered(id) }
            } onCancel: { cancelled(id) }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: file)
        return (file, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
    func releaseAll() {
        held = []; let waiting = gates.values.flatMap { $0 }; gates = [:]
        for continuation in waiting { continuation.resume() }
    }
}

@MainActor private final class ResiliencePredictionProbe {
    private(set) var starts = 0
    private(set) var active = 0
    private(set) var maximumActive = 0
    private var consumers: [PredictionConsumer] = []
    private var gates: [Int: CheckedContinuation<Void, Error>] = [:]
    private let entered: (Int) -> Void
    init(entered: @escaping (Int) -> Void) { self.entered = entered }
    func subscribe(_ receive: @escaping PredictionConsumer) async throws {
        let index = consumers.count; consumers.append(receive)
        starts += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        try await withCheckedThrowingContinuation { gates[index] = $0; entered(starts) }
    }
    func emit(_ predictions: [NetworkPrediction], to index: Int) {
        guard consumers.indices.contains(index) else { XCTFail("The expected subscription did not start"); return }
        consumers[index](predictions)
    }
    func finish(_ index: Int) { gates.removeValue(forKey: index)?.resume() }
    func finishAll() {
        let waiting = Array(gates.values); gates = [:]
        for continuation in waiting { continuation.resume(throwing: CancellationError()) }
    }
}


extension NetworkResilienceCacheTests {
    @MainActor func testCacheTransportFailureRemainsOfflineWhileAlternateIsVerified() async throws {
        try await exerciseCacheRouteEvidence(status: nil)
    }

    @MainActor func testCacheServerFailureRemainsReachableButDegradedWhileAlternateIsVerified() async throws {
        try await exerciseCacheRouteEvidence(status: 503)
    }

    @MainActor private func exerciseCacheRouteEvidence(status: Int?) async throws {
        let held = expectation(description: "Cache fallback verifies the configured alternate")
        let transport = CacheRouteEvidenceTransport(entered: { held.fulfill() })
        let client = APIClient(transport: transport, store: UITestStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test", username: "fixture", password: "fixture", deviceName: "Test")
        let events = CacheRouteEvidenceEvents()
        await client.setConnectionEvents { events.append($0) }
        let probe = CacheRouteEvidenceDownload(status: status)
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await transport.release() } }
        let media = try manifest([1])
        let fill = Task { await cache.fill(media, api: client) }
        await fulfillment(of: [held], timeout: 3)
        let whileHeld = await client.connection()
        XCTAssertTrue(whileHeld.home)
        XCTAssertTrue(whileHeld.degraded)
        if status == nil {
            XCTAssertFalse(whileHeld.connected, "A failed URLSession transfer is actual transport evidence")
            XCTAssertTrue(events.snapshot().contains { $0.contains("stage=transport") && $0.contains("connected=false") })
        } else {
            XCTAssertTrue(whileHeld.connected, "HTTP 503 proves the server responded; it does not prove the endpoint is offline")
            XCTAssertTrue(events.snapshot().contains { $0.contains("stage=response") && $0.contains("degraded=true") })
            XCTAssertFalse(events.snapshot().contains { $0.contains("stage=transport") })
        }
        await transport.release()
        await fill.value
        let hosts = await probe.hosts
        XCTAssertEqual(hosts, ["home.test", "public.test"])
        XCTAssertEqual(cache.items.first?.state, "ready")
        XCTAssertEqual(cache.downloadedBytes, 4)
        let recovered = await client.connection()
        XCTAssertTrue(recovered.connected)
        XCTAssertFalse(recovered.home)
    }
}

private final class CacheRouteEvidenceEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func append(_ event: String) { lock.lock(); defer { lock.unlock() }; events.append(event) }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return events }
}

private actor CacheRouteEvidenceDownload {
    let status: Int?
    private(set) var hosts: [String] = []
    private let entered: (@Sendable () -> Void)?
    private var gate: CheckedContinuation<Void, Never>?
    init(status: Int?, entered: (@Sendable () -> Void)? = nil) { self.status = status; self.entered = entered }
    func release() { gate?.resume(); gate = nil }
    func download(_ url: URL) async throws -> (URL, URLResponse) {
        hosts.append(url.host ?? "missing")
        if url.host == "home.test", let entered {
            await withCheckedContinuation { gate = $0; entered() }
        }
        if url.host == "home.test", status == nil { throw URLError(.timedOut) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: file)
        let code = url.host == "home.test" ? (status ?? 200) : 200
        return (file, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)))
    }
}

private actor CacheRouteEvidenceTransport: HTTPTransport {
    private let key = P256.Signing.PrivateKey()
    private let entered: @Sendable () -> Void
    private let holdPublicProof: Bool
    private var homeAvailable = true
    private var continuation: CheckedContinuation<Void, Never>?
    init(entered: @escaping @Sendable () -> Void, holdPublicProof: Bool = true) {
        self.entered = entered; self.holdPublicProof = holdPublicProof
    }
    func setHomeAvailable(_ value: Bool) { homeAvailable = value }
    func release() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = try XCTUnwrap(request.url).path
        if path.hasSuffix("capabilities") {
            return try result(["server_id": "test", "server_public_key": key.publicKey.derRepresentation.base64EncodedString(),
                               "features": ["rotating_refresh", "native_media_manifest_v1", "native_catalog_v1", "native_playback_v1"]])
        }
        if path.hasSuffix("server-proof") {
            if request.url?.host == "home.test", !homeAvailable { throw URLError(.notConnectedToInternet) }
            if request.url?.host == "public.test", holdPublicProof {
                await withCheckedContinuation { continuation = $0; entered() }
            }
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
            let nonce = try XCTUnwrap(input["nonce"])
            let signature = try key.signature(for: Data("arrify-server-proof-v1\ntest\n\(nonce)".utf8))
            return try result(["server_id": "test", "nonce": nonce, "signature": signature.derRepresentation.base64EncodedString()])
        }
        if path.hasSuffix("catalog") { return try result(["revision": "fixture", "items": []]) }
        return try result(["access_token": "access", "refresh_token": "refresh", "expires_in": 900,
                           "refresh_expires_in": 9000, "session_id": "fixture"])
    }
    private func result(_ value: [String: Any]) throws -> HTTPResult {
        HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value))
    }
}

/// Holds real enumeration/deletion on a worker, while constructors/cache operations run on
/// MainActor. The timeout only prevents a broken test from stranding a worker.
private final class StartupMaintenanceGate: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let entered: XCTestExpectation
    private var released = false
    private var count = 0
    private var onMain = false
    init(entered: XCTestExpectation) { self.entered = entered }
    private func holdIO() {
        lock.lock(); count += 1; onMain = onMain || Thread.isMainThread
        let first = count == 1, wait = !released; lock.unlock()
        if first { entered.fulfill() }
        if wait { _ = gate.wait(timeout: .now() + 20) }
    }
    func enumerate(_ root: URL, visit: @Sendable (URL) -> Void) {
        holdIO()
        for candidate in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            visit(candidate)
        }
    }
    func remove(_ url: URL) {
        holdIO()
        try? FileManager.default.removeItem(at: url)
    }
    func release() { lock.lock(); released = true; lock.unlock(); gate.signal() }
    var ranOnMainThread: Bool { lock.lock(); defer { lock.unlock() }; return onMain }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
}


extension NetworkResilienceCacheTests {
    @MainActor func testOldCacheTransferFailurePreservesNewerSuccessfulConnectionWhileAlternateVerifies() async throws {
        let bodyHeld = expectation(description: "Actual old cache GET is held")
        let proofHeld = expectation(description: "Alternate proof is held after old transfer fails")
        let transport = CacheRouteEvidenceTransport(entered: { proofHeld.fulfill() })
        let client = APIClient(transport: transport, store: UITestStore())
        try await client.login(endpoint: "https://public.test", homeEndpoint: "https://home.test",
                               username: "fixture", password: "fixture", deviceName: "Test")
        let probe = CacheRouteEvidenceDownload(status: nil, entered: { bodyHeld.fulfill() })
        let cache = AudioCache(download: { try await probe.download($0) }, freeSpace: { 2 << 30 })
        defer { cache.reset(); Task { await probe.release(); await transport.release() } }
        let media = try manifest([1])
        let fill = Task { await cache.fill(media, api: client) }
        await fulfillment(of: [bodyHeld], timeout: 3)
        _ = try await client.catalog(query: "newer-success")
        let newer = await client.connection()
        XCTAssertTrue(newer.connected); XCTAssertFalse(newer.degraded); XCTAssertTrue(newer.home)
        await probe.release()
        await fulfillment(of: [proofHeld], timeout: 3)
        let whileHeld = await client.connection()
        XCTAssertEqual(whileHeld, newer, "An older real GET failure cannot overwrite newer successful reachability")
        await transport.release(); await fill.value
        let hosts = await probe.hosts
        XCTAssertEqual(hosts, ["home.test", "public.test"])
        XCTAssertEqual(cache.items.first?.state, "ready")
        let file = try XCTUnwrap(cache.file(for: media.items[0]))
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3, 4]))
    }
}
