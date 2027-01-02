import XCTest
@testable import ArrifyCore

final class PerformanceDiagnosticTests: XCTestCase, @unchecked Sendable {
    func testStateBurstPersistsOnceAndReadOnlyExportsDoNotRewrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now, writes = PerformanceWriteCount()
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now }, flushInterval: .seconds(60),
            didPersist: { writes.record($0) })
        for index in 0..<20 {
            await archive.append(.init(kind: .stateTransition, start: now + Double(index) / 100,
                end: now + Double(index) / 100, receivedAt: now + 1,
                states: ["phase": index.isMultiple(of: 2) ? "buffering" : "playing"]))
        }
        XCTAssertEqual(writes.count, 0)
        let collected = await archive.collect()
        XCTAssertEqual(collected.count, 20); XCTAssertEqual(writes.count, 1)
        let file = directory.appendingPathComponent("performance.json"), original = try Data(contentsOf: file)
        _ = await archive.export(); _ = await archive.export()
        XCTAssertEqual(writes.count, 1, "Reading retained history must not replace the archive")
        XCTAssertEqual(try Data(contentsOf: file), original)
        let restored = await PerformanceDiagnosticArchive(directory: directory, now: { now }).collect()
        XCTAssertEqual(restored.count, 20, "Every transition in the burst must survive a new archive instance")
    }
    func testExceptionalReportFlushesStateAndClearDiscardsPendingHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now, writes = PerformanceWriteCount()
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now }, flushInterval: .seconds(60),
            didPersist: { writes.record($0) })
        let state = PerformanceDiagnosticRecord(kind: .stateTransition, start: now, end: now, receivedAt: now,
            states: ["phase": "playing"])
        await archive.append(state)
        await archive.append(.init(kind: .crash, start: now, end: now, receivedAt: now))
        XCTAssertEqual(writes.count, 1, "Crash evidence must flush without waiting for the routine timer")
        let stored = await PerformanceDiagnosticArchive(directory: directory, now: { now }).collect()
        XCTAssertEqual(stored.count, 2)
        await archive.append(state); await archive.clear(); await archive.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let cleared = await archive.collect(); XCTAssertEqual(cleared.status, .empty)
        XCTAssertEqual(writes.count, 1, "A cancelled pending burst cannot recreate deleted history")
    }
    func testScheduledStateFlushPersistsWithoutAnExport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now, writes = PerformanceWriteCount()
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now }, flushInterval: .milliseconds(10),
            didPersist: { writes.record($0) })
        await archive.append(.init(kind: .stateTransition, start: now, end: now, receivedAt: now))
        for _ in 0..<300 {
            if writes.count > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(writes.count, 1)
        let reopened = await PerformanceDiagnosticArchive(directory: directory, now: { now }).collect()
        XCTAssertEqual(reopened.count, 1)
    }
    func testDelayedStateFlushDoesNotPersistExpiredPendingRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let time = PerformanceTestClock(now), writes = PerformanceWriteCount()
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { time.value }, flushInterval: .seconds(60),
            didPersist: { writes.record($0) })
        await archive.append(.init(kind: .stateTransition, start: now, end: now, receivedAt: now))
        time.advance(7 * 86400 + 1)
        await archive.flush()
        XCTAssertEqual(writes.count, 0)
        let result = await archive.collect(); XCTAssertEqual(result.status, .empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
    func testPermanentDownloadFailuresSurviveSanitizationWithoutCapabilities() {
        let events = ["music-download-start bytes=1920044 resumed=false", "music-download-ready bytes=1920044",
                      "music-download-failed stage=verification http=200 check=3",
                      "music-download-failed stage=storage reason=space", "music-download-failed stage=manifest reason=source-changed"]
            + ["collection", "selection", "manifest", "storage", "routing", "request", "transfer", "publication"].map {
                "music-download-failed stage=\($0) kind=invalid-response http=0 code=4865"
            }
            + ["http", "invalid-response", "invalid-endpoint", "authentication", "transport", "local"].map {
                "music-download-failed stage=transfer kind=\($0) http=503 code=-1001"
            }
        for event in events {
            let raw = event + " title=private track_id=42 url=https://private.invalid grant=private.signature"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("100 " + raw)), "100 " + event + "\n")
        }
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("music-download-failed stage=secret kind=secret check=secret"), "music-download-failed")
    }
    func testDownloadedPlaybackStagesSurviveSanitizationWithoutAccountOrSongDetails() {
        for event in ["downloaded-playback-start stage=begin files=50",
                      "downloaded-playback-start stage=storage files=50",
                      "downloaded-playback-start stage=preparation source=system",
                      "downloaded-playback-start stage=local-open",
                      "downloaded-playback-ready stage=local-open cached=true",
                      "downloaded-playback-failed stage=begin reason=authentication",
                      "downloaded-playback-failed stage=local-open reason=file-missing",
                      "downloaded-playback-failed stage=preparation domain=NSURLErrorDomain code=-1001"] {
            let raw=event + " account=private title=private track_id=42 url=https://private.invalid grant=private.signature"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw),event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("100 " + raw)),"100 " + event + "\n")
        }
    }
    func testCachedControlAndAuthenticationCooldownEvidenceRemainSanitized() {
        for event in ["cached-resume local playing=true cached=true op=4",
                      "auth-refresh-cancelled", "auth-refresh-deferred-network",
                      "auth-refresh-deferred-server-or-storage", "auth-refresh-joined"] {
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(event + " account=private token=secret url=https://private.invalid"), event)
        }
        let fields = DiagnosticError.fields(APIError.retryDeferred(until: Date()))
        XCTAssertTrue(fields.hasSuffix(" reason=cooldown"))
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("command-failed " + fields), "command-failed " + fields)
        let rejected = DiagnosticError.fields(APIError.rejected(status: 403, code: "private", message: "private"))
        XCTAssertTrue(rejected.hasSuffix(" reason=http-403"))
        XCTAssertFalse(rejected.contains("private"))
    }
    func testSeekAndRequestedSuccessorEventsKeepOnlyBoundedPublicMeasurements() {
        let events = ["seek-start target=123.5 playing=true", "seek-completed completed=false landed=false playing=true",
                      "seek-progress-confirmed", "cache-requested-successor-finished",
                      "cache-requested-successor-deferred domain=NSURLErrorDomain code=-1001"]
        for event in events {
            let raw = event + " title=private-media endpoint=https://private.invalid token=secret account=private"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 " + raw)), "1000 " + event + "\n")
        }
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("seek-start target=nan playing=private completed=2"), "seek-start")
    }

    func testSearchKeyboardMilestonesRetainNoSearchTextOrAccountData() {
        let events = ["search-tab-entered", "search-tab-left", "search-interface-appeared",
                      "search-interface-disappeared", "search-keyboard-will-show",
                      "search-keyboard-did-show", "search-keyboard-will-hide", "search-keyboard-did-hide"]
        for event in events {
            let raw = event + " query=private-song account=private token=secret endpoint=https://private.example"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 " + raw)), "1000 " + event + "\n")
        }
    }

    func testPlaybackBoundaryRetainsFixedFailureAndBufferEvidenceWithoutPrivateData() {
        let safe = "playback-boundary reason=progress-timeout engine=1 status=1 time=1 waiting=buffer empty=true keep-up=false airplay=true domain=AVFoundationErrorDomain code=-11800 underlying-domain=NSURLErrorDomain underlying-code=-1001 access-log=true transferred=2048 transfer-ms=500 buffered-seconds=2.5"
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event(safe + " url=https://private.example title=private-song description=secret"), safe)
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("playback-boundary reason=private waiting=private keep-up=private airplay=private"), "playback-boundary")
        let advisory = "server-route-result stage=media-retry request=12 connected=true degraded=false local=true"
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event(advisory), advisory)
        for event in ["item-ended-premature position=170 duration=180 recovering=false",
                      "playback-boundary reason=premature-end cached=false position=170 duration=180",
                      "downloaded-sync-bootstrap local=true", "downloaded-sync-conflict reason=conflict local=false"] {
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(event + " title=private-song endpoint=https://private.example token=secret"), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 " + event)), "1000 " + event + "\n")
        }
    }

    func testAudioSessionContextAndAppDeactivationSurviveSanitizedExport() {
        let events = [
            "audio-session-context source=unknown context=false interruption=unknown reason=none",
            "audio-session-context source=system context=true interruption=false reason=none",
            "audio-session-context source=system context=true interruption=true reason=0",
            "audio-session-deactivation-start source=app",
            "audio-session-deactivation-finish outcome=success",
            "audio-session-deactivation-finish outcome=failed"
        ]
        for event in events {
            let raw = event + " account=private token=secret url=https://private.example title=private-media"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 " + raw)), "1000 " + event + "\n")
        }
        let unsafe = "audio-session-context source=private context=private interruption=private reason=private outcome=private"
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event(unsafe), "audio-session-context")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 " + unsafe)), "1000 audio-session-context\n")
    }

    func testCollectionDistinguishesMissingAndCorruptArchiveWithoutErasingEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now })
        let empty = await archive.collect()
        XCTAssertEqual(empty.status, .empty)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("performance.json")
        let original = Data("invalid".utf8)
        try original.write(to: file)
        let invalid = await archive.collect()
        XCTAssertEqual(invalid.status, .invalid)
        await archive.append(.init(kind: .hang, start: now, end: now, receivedAt: now))
        _ = await archive.export()
        XCTAssertEqual(try Data(contentsOf: file), original)
        await archive.clear()
        await archive.append(.init(kind: .hang, start: now, end: now, receivedAt: now))
        let recovered = await archive.collect()
        XCTAssertEqual(recovered.status, .complete)
        XCTAssertEqual(recovered.count, 1)
    }

    func testUserCollectionPrunesExpiredRecordsOnDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now })
        await archive.append(.init(kind: .hang, start: now, end: now, receivedAt: now))
        let expired = PerformanceDiagnosticArchive(directory: directory, now: { now + 8 * 86400 })
        let result = await expired.collect()
        XCTAssertEqual(result.status, .empty)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("performance.json")), Data("[]".utf8))
    }

    func testFailedPersistenceIsNotReportedAsAnEmptyArchiveAndCanRecover() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A regular file cannot host the archive directory. No chmod/root assumptions.
        try Data("obstruction".utf8).write(to: directory)
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { 2_000_000 })
        await archive.append(.init(kind: .hang, start: 2_000_000, end: 2_000_000, receivedAt: 2_000_000))
        let failed = await archive.collect()
        XCTAssertEqual(failed.status, .unavailable)
        try FileManager.default.removeItem(at: directory)
        await archive.append(.init(kind: .hang, start: 2_000_000, end: 2_000_000, receivedAt: 2_000_000))
        let recovered = await archive.collect()
        XCTAssertEqual(recovered.status, .complete)
        XCTAssertEqual(recovered.count, 1)
    }

    func testAudioLifecycleDiagnosticsKeepOnlyCoarseContext() {
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audio-session-active kind=music receiver=private"), "audio-session-active kind=music")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audio-session-inactive kind=audiobook source=system account=private"), "audio-session-inactive kind=audiobook source=system")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audio-session-resumption kind=audiobook resume=false title=private"), "audio-session-resumption kind=audiobook resume=false")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audio-session-inactive source=private-reason"), "audio-session-inactive")
    }
    func testErrorSummaryAllowsCodesButNeverDescriptionsOrUnknownDomains() {
        let underlying = NSError(domain: NSURLErrorDomain, code: -1005, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://secret/token"])
        let error = NSError(domain: "private-server-name", code: 6, userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: "Secret title"])
        let fields = DiagnosticError.fields(error)
        XCTAssertEqual(fields, "domain=unknown code=6 underlying-domain=NSURLErrorDomain underlying-code=-1005")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("command-failed \(fields) op=12"), "command-failed \(fields) op=12")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("network-path interface=wifi expensive=false ssid=secret"), "network-path interface=wifi expensive=false")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("cache-bypassed reason=playback-failure"), "cache-bypassed reason=playback-failure")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("activation-finish ms=5"), "activation-finish ms=5")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("item-ended position=18 duration=20 recovering=true title=private"), "item-ended position=18 duration=20 recovering=true")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-controls-connect-failed reason=network--1001 endpoint=private"), "remote-controls-connect-failed reason=network--1001")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("item-failed \(fields)"), "item-failed \(fields)")
    }
    func testReadRecoveryFailureCategoriesSurviveExportWithoutPrivateErrorText() {
        let fields = "domain=unknown code=4 underlying-domain=NSURLErrorDomain underlying-code=-1005"
        for reason in ["http-401", "http-409", "http-429", "http-503", "cooldown", "identity", "other", "network--1001"] {
            let raw = "remote-controls-connect-failed reason=\(reason) \(fields) endpoint=https://private/token message=secret account=private"
            let safe = "remote-controls-connect-failed reason=\(reason) \(fields)"
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(raw), safe)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1796561146 \(raw)")), "1796561146 \(safe)\n")
        }
        for reason in ["http-0", "http-600", "http-999999", "http-private", "private-server-error"] {
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-controls-connect-failed reason=\(reason)"), "remote-controls-connect-failed")
        }
    }

    func testFrequentStateTransitionsRetainCrashEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now })
        await archive.append(.init(kind: .crash, start: now - 100, end: now - 100, receivedAt: now))
        for _ in 0..<300 { await archive.append(.init(kind: .stateTransition, start: now, end: now, receivedAt: now)) }
        let data = await archive.export()
        let reports = try JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: data)
        XCTAssertEqual(reports.count, PerformanceDiagnosticArchive.maximumRecords)
        XCTAssertEqual(reports.filter { $0.kind == .crash }.count, 1)
    }

    func testCrashProvenanceAndHierarchyAreBoundedAndVersionStringsAreSanitized() throws {
        let frames = [PerformanceDiagnosticRecord.Frame(binaryUUID: UUID(), offset: 12, thread: 0, depth: 0, attributed: true),
                      .init(binaryUUID: UUID(), offset: 24, thread: 0, depth: 1, parent: 0, attributed: true),
                      .init(binaryUUID: UUID(), offset: 48, thread: 999, depth: -1, parent: 63)]
        let report = PerformanceDiagnosticRecord(kind: .crash, start: now, end: now, receivedAt: now,
            frames: frames, process: .application, build: "62", version: "private-url/token")
        let decoded = try JSONDecoder().decode(PerformanceDiagnosticRecord.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(decoded.process, .application); XCTAssertEqual(decoded.build, "62")
        XCTAssertNil(decoded.version)
        XCTAssertEqual(decoded.frames[1].parent, 0); XCTAssertEqual(decoded.frames[1].attributed, true)
        XCTAssertNil(decoded.frames[2].parent); XCTAssertNil(decoded.frames[2].thread)
    }
    private let now = 1_800_000_000.0
    func testOnlyOperationalStateAndAllowlistedFiniteMeasurementsSurvive() throws {
        let report = PerformanceDiagnosticRecord(kind: .hang, start: now - 2, end: now, receivedAt: now,
            measurements: ["hangSeconds": 2, "token": 1234, "cpuSeconds": .infinity, "peakMemoryBytes": -1],
            states: ["mode": "remoteController", "phase": "https://user:pass@host/private", "title": "Secret book", "visibility": "background"])
        let data = try JSONEncoder().encode(report)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(report.measurements, ["hangSeconds": 2])
        XCTAssertEqual(report.states, ["mode": "remoteController", "visibility": "background"])
        for sensitive in ["token", "pass", "Secret book", "host/private", "title"] { XCTAssertFalse(text.contains(sensitive)) }
    }
    func testInvalidCollectionTimesAndExpiredReportsAreRejected() {
        XCTAssertNil(PerformanceDiagnosticRecord(kind: .crash, start: now, end: now - 1, receivedAt: now).sanitized(now: now))
        XCTAssertNil(PerformanceDiagnosticRecord(kind: .crash, start: .nan, end: now, receivedAt: now).sanitized(now: now))
        XCTAssertNil(PerformanceDiagnosticRecord(kind: .crash, start: now, end: now, receivedAt: now).sanitized(now: now + 7 * 86400 + 1))
        XCTAssertNil(PerformanceDiagnosticRecord(kind: .crash, start: now, end: now + 301, receivedAt: now).sanitized(now: now))
    }
    func testLegacyStackKeepsSymbolicationOffsetsWithoutNamesOrURLs() throws {
        let uuid = UUID()
        let object: [String: Any] = ["callStackTree": ["callStacks": [["callStackRootFrames": [
            ["binaryUUID": uuid.uuidString, "offsetIntoBinaryTextSegment": 99, "binaryName": "Secret title", "address": "https://host?token=secret"],
            ["binaryUUID": "credential", "offsetIntoBinaryTextSegment": 2],
            ["binaryUUID": uuid.uuidString, "offsetIntoBinaryTextSegment": -1],
            ["binaryUUID": uuid.uuidString, "offsetIntoBinaryTextSegment": true]
        ]]]]]
        let frames = DiagnosticStackSanitizer.frames(from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.binaryUUID, uuid)
        XCTAssertEqual(frames.first?.offset, 99)
        let text = String(decoding: try JSONEncoder().encode(frames), as: UTF8.self)
        XCTAssertFalse(text.contains("Secret")); XCTAssertFalse(text.contains("token")); XCTAssertFalse(text.contains("host"))
    }
    func testStackTraversalAndPayloadSizeAreBounded() throws {
        let frame: [String: Any] = ["binaryUUID": UUID().uuidString, "offsetIntoBinaryTextSegment": 10]
        let object: [String: Any] = ["callStackRootFrames": Array(repeating: frame, count: 1000)]
        XCTAssertEqual(DiagnosticStackSanitizer.frames(from: try JSONSerialization.data(withJSONObject: object)).count, 64)
        XCTAssertTrue(DiagnosticStackSanitizer.frames(from: Data(repeating: 32, count: 1024 * 1024 + 1)).isEmpty)
    }
    func testArchiveRetainsCollectionTimesAndPrunesByReceiptAge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now })
        await archive.append(.init(kind: .hang, start: now - 86400, end: now - 86399, receivedAt: now))
        let data = await archive.export()
        let reports = try JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: data)
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.collectedStart, now - 86400)
        XCTAssertEqual(reports.first?.receivedAt, now)
        let later = PerformanceDiagnosticArchive(directory: directory, now: { now + 7 * 86400 + 1 })
        let pruned = await later.export()
        XCTAssertEqual(String(decoding: pruned, as: UTF8.self), "[]")
        await later.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
    func testArchiveBoundsBytesAndCountAndResanitizesStoredData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        let archive = PerformanceDiagnosticArchive(directory: directory, now: { now })
        let frames = Array(repeating: PerformanceDiagnosticRecord.Frame(binaryUUID: UUID(), offset: 512), count: 64)
        for _ in 0..<100 {
            await archive.append(.init(kind: .crash, start: now, end: now, receivedAt: now, frames: frames))
        }
        let data = await archive.export()
        XCTAssertLessThanOrEqual(data.count, PerformanceDiagnosticArchive.maximumBytes)
        let reports = try JSONDecoder().decode([PerformanceDiagnosticRecord].self, from: data)
        XCTAssertLessThanOrEqual(reports.count, PerformanceDiagnosticArchive.maximumRecords)
        XCTAssertGreaterThan(reports.count, 0)
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        objects[0]["states"] = ["mode": "Secret book", "token": "credential"]
        objects[0]["measurements"] = ["token": 999, "hangSeconds": 2]
        try JSONSerialization.data(withJSONObject: objects).write(to: directory.appendingPathComponent("performance.json"))
        let sanitized = await archive.export()
        let text = String(decoding: sanitized, as: UTF8.self)
        XCTAssertFalse(text.contains("Secret book")); XCTAssertFalse(text.contains("credential")); XCTAssertFalse(text.contains("token"))
    }
    func testPlaybackLogSanitizesBothNewEventsAndExistingExports() {
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("command-finish ms=213 token=private title=secret"), "command-finish ms=213")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-control-failed ms=2100 owner=private"), "remote-control-failed ms=2100")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-audiobook-command-unconfirmed"), "remote-audiobook-command-unconfirmed")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("item-failed code=-11800 domain=https://private.example?token=abc"), "item-failed code=-11800")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("read-recovery-retry attempt=2 reason=network--1009"), "read-recovery-retry attempt=2 reason=network--1009")
        XCTAssertNil(PlaybackDiagnosticSanitizer.event("Anomaly by Steve Harthun"))
        XCTAssertNil(PlaybackDiagnosticSanitizer.event("command-failed\ntoken=secret"))
        XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine("1796155730.191 audiobook-item-event kind=failed-to-end code=-11800 secret=abc"), "1796155730.191 audiobook-item-event kind=failed-to-end code=-11800\n")
        XCTAssertNil(PlaybackDiagnosticSanitizer.exportedLine("NaN command-failed"))
        XCTAssertNil(PlaybackDiagnosticSanitizer.exportedLine("1000 command-failed", now: 1000 + 7 * 86400 + 1))
        XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine("1000 command-failed", now: 1000 + 7 * 86400), "1000 command-failed\n")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("read-recovery-retry reason=network--9223372036854775808"), "read-recovery-retry")
    }
    func testCachedTransitionRejectionAndReconciliationLabelsSurviveExport() {
        for event in ["cached-transition rejected status=409", "cached-transition superseded", "cached-transition tail-changed"] {
            XCTAssertEqual(PlaybackDiagnosticSanitizer.event(event), event)
            XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 \(event)")), "1000 \(event)\n")
        }
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("cached-transition rejected status=409 owner=private server-message queue=https://private.example?token=secret"), "cached-transition rejected status=409")
    }
    func testAudiobookFailureStagesAndCategoriesRetainOnlyClosedVocabulary() {
        let stages = ["local-check", "resume-read", "local-open", "progress", "ownership", "begin", "stream-open"]
        let issues: [AudiobookPlaybackIssue] = [.offline, .temporary, .authentication, .missing, .invalidResponse,
            .progressPending, .conflict("Private server message"), .editionChanged, .storage, .media]
        for stage in stages {
            for issue in issues {
                let event = "audiobook-start-failed stage=\(stage) reason=\(issue.category) ms=387"
                XCTAssertEqual(PlaybackDiagnosticSanitizer.event(event), event)
                XCTAssertEqual(PlaybackDiagnosticSanitizer.exportedLine(Substring("1000 \(event)")), "1000 \(event)\n")
            }
        }
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audiobook-start-failed stage=https://private.example?token=secret reason=private-account title=private-book ms=387"), "audiobook-start-failed ms=387")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("audiobook-start-failed stage=local-open-private reason=media-private ms=387"), "audiobook-start-failed ms=387")
    }
}

private final class PerformanceWriteCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record(_ bytes: Int) { lock.withLock { value += 1 } }
}

private final class PerformanceTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Double
    init(_ value: Double) { time = value }
    var value: Double { lock.withLock { time } }
    func advance(_ seconds: Double) { lock.withLock { time += seconds } }
}
