import XCTest
import ArrifyCore
@testable import Arrify

final class CachePartialRetentionTests: XCTestCase {
    @MainActor func testPreHeaderResumedFailurePreservesOnlyNewlyReturnedOpaqueData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = URL(string: "https://fixture.invalid/original-grant")!
        let fresh = URL(string: "https://fixture.invalid/fresh-grant")!
        let file = root.appendingPathComponent("whole"), bytes = Data([1, 2, 3, 4])
        let firstOpaque = Data([7]), updatedOpaque = Data([8])
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, request, resume, _, _ in
            calls += 1
            XCTAssertEqual(request.url, original, "A transient pre-header failure must not force a whole fresh-grant download")
            if calls == 1 {
                return .init(file: nil, response: self.response(original, etag: "a"), error: URLError(.networkConnectionLost),
                    resumeData: firstOpaque, totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            if calls == 2 {
                XCTAssertEqual(resume, firstOpaque)
                return .init(file: nil, response: nil, error: URLError(.networkConnectionLost),
                    resumeData: updatedOpaque, totalWritten: 0, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 1)
            }
            XCTAssertEqual(resume, updatedOpaque, "Use only the new state returned by Foundation, never fabricate or edit it")
            try! bytes.write(to: file)
            return .init(file: file, response: self.response(original, code: 206, etag: "a"), error: nil,
                resumeData: nil, totalWritten: 4, resumedOffset: 2, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        let context = identity("a", scope: UUID())
        func download(_ url: URL) async throws -> CacheResumableDownloads.Completion {
            try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                staging: root, multipath: false, cellular: false, valid: { true }, canRetain: { _ in true },
                progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
        }
        for url in [original, fresh] {
            do { _ = try await download(url); XCTFail("The controlled transport attempt must fail") }
            catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
            XCTAssertTrue(driver.hasPartial(for: "a"))
        }
        let result = try await download(fresh)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(try Data(contentsOf: result.file), bytes)
    }

    @MainActor func testFullAttemptBudgetStopsBeforeNineteenthSliceAndReleasesTerminalReservation() async throws {
        for finishLastAllowed in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = URL(string: "https://fixture.invalid/grant")!, file = root.appendingPathComponent("whole")
            let bytes = Data(repeating: 0x31, count: 4096)
            var calls = 0
            let driver = CacheResumableDownloads(perform: { _, _, _, _, _ in
                calls += 1
                if finishLastAllowed, calls == 18 {
                    try! bytes.write(to: file)
                    let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                        headerFields: ["ETag": "\"a\"", "Content-Range": "bytes 1700-4095/4096"])!
                    return .init(file: file, response: response, error: nil, resumeData: nil,
                        totalWritten: 4096, resumedOffset: 1700, elapsed: 180, secondsSinceProgress: 0)
                }
                return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.timedOut),
                    resumeData: Data([7]), totalWritten: Int64(calls * 100), resumedOffset: Int64((calls - 1) * 100),
                    elapsed: 180, secondsSinceProgress: 0)
            }, checkpointPause: {})
            defer { driver.shutdown() }
            let context = CachePartialIdentity(accountGeneration: UUID(), representation: "a", ownerEpoch: 3,
                playbackDeviceGeneration: UUID(), expectedBytes: Int64(bytes.count))
            do {
                let result = try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600),
                    identity: context, staging: root, multipath: false, cellular: false, valid: { true },
                    canRetain: { _ in true }, progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
                XCTAssertTrue(finishLastAllowed)
                XCTAssertEqual(try Data(contentsOf: result.file), bytes)
            } catch CacheResumableDownloads.Failure.workBudget { XCTAssertFalse(finishLastAllowed) }
            XCTAssertEqual(calls, 18, "A nineteenth full slice would exceed the active-work budget")
            XCTAssertEqual(driver.reservedPartialBytes, 0, "A terminal prefix must not remain permanently reserved but inadmissible")
        }
    }
    @MainActor func testPartialReservationPreventsEvictingCompletedAudioForImpossibleAdmission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var calls = 0
        let body = Data(repeating: 0x44, count: 40)
        let driver = CacheResumableDownloads(perform: { _, request, _, _, _ in
            calls += 1
            let url = request.url!
            if calls == 1 {
                return .init(file: nil, response: self.response(url, etag: "one"), error: URLError(.networkConnectionLost),
                    resumeData: Data([7]), totalWritten: 20, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            XCTAssertEqual(url.lastPathComponent, "2", "An impossible farther asset must never be admitted")
            let file = root.appendingPathComponent(UUID().uuidString)
            try! body.write(to: file)
            return .init(file: file, response: self.response(url, etag: "two"), error: nil,
                resumeData: nil, totalWritten: 40, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
        })
        let api = APIClient(transport: UITestTransport(), store: UITestStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "fixture", password: "fixture", deviceName: "test")
        let cache = AudioCache(freeSpace: { 2 << 30 }, resumableDownloads: driver)
        defer { cache.reset(); driver.shutdown() }
        cache.configure(PredictiveCachePlan(byteLimit: 101), cellular: false)
        func manifest(_ ids: [Int]) throws -> Manifest {
            let items: [[String: Any]] = ids.map { id in
                ["track_id": id, "source_revision": "fixture-v1", "profile": "original", "state": "ready",
                 "size_bytes": id == 2 ? 40 : 60, "mime_type": "audio/mpeg", "url": "/api/v1/stream/\(id)",
                 "url_expires": Int(Date().timeIntervalSince1970) + 3600]
            }
            let data = try JSONSerialization.data(withJSONObject: ["owner_epoch": 1, "queue_revision": 1,
                "retry_after_seconds": 1, "items": items])
            let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(Manifest.self, from: data)
        }
        let initial = try manifest([1, 2])
        await cache.fill(initial, api: api)
        let complete = try XCTUnwrap(cache.file(for: initial.items[1]))
        XCTAssertEqual(cache.reservedBytes, 61)
        XCTAssertEqual(cache.downloadedBytes, 40)
        await cache.fill(try manifest([3, 2, 1]), api: api)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(cache.items.first?.state, "budget")
        XCTAssertEqual(cache.file(for: initial.items[1]), complete)
        XCTAssertEqual(try Data(contentsOf: complete), body, "Do not evict playable bytes when all eligible eviction still cannot admit the request")
        cache.pausePrefetch()
        XCTAssertGreaterThan(driver.reservedPartialBytes, 0, "An ordinary priority pause preserves authorized resumable progress")
        cache.revokePrefetchAuthorization()
        XCTAssertEqual(driver.reservedPartialBytes, 0, "An output handoff must discard the previous grant's partial")
        XCTAssertEqual(cache.reservedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: complete), body, "Revoking authorization must preserve completed reusable audio")
    }
    @MainActor func testProgressingResourceCheckpointContinuesInsideWorkerAndValidatesWholeFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://fixture.invalid/grant")!, opaque = Data([7]), bytes = Data([1, 2, 3, 4])
        let file = root.appendingPathComponent("whole")
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, _, resume, _, _ in
            calls += 1
            if calls == 1 {
                return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.timedOut),
                    resumeData: opaque, totalWritten: 2, resumedOffset: 0, elapsed: 180, secondsSinceProgress: 0)
            }
            XCTAssertEqual(resume, opaque)
            try! bytes.write(to: file)
            return .init(file: file, response: self.response(url, code: 206, etag: "a"), error: nil,
                resumeData: nil, totalWritten: 4, resumedOffset: 2, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        let result = try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600),
            identity: identity("a", scope: UUID()), staging: root, multipath: false, cellular: false,
            valid: { true }, canRetain: { _ in true }, progress: { _, _ in }, beforeAttempt: { _ in },
            metricsForAttempt: { { _, _ in } })
        XCTAssertEqual(calls, 2, "A progressing checkpoint continues without returning to exponential scheduler backoff")
        XCTAssertEqual(try Data(contentsOf: result.file), bytes)
        XCTAssertTrue(result.resumedWholeFile)
        XCTAssertFalse(driver.hasPartial(for: "a"))
    }

    @MainActor func testMalformedResumedRangeCannotPublishEvenAFullSizedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://fixture.invalid/grant")!, file = root.appendingPathComponent("wrong-range")
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, _, _, _, _ in
            calls += 1
            if calls == 1 {
                return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.networkConnectionLost),
                    resumeData: Data([7]), totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            try! Data([1, 2, 3, 4]).write(to: file)
            let wrong = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                headerFields: ["ETag": "\"a\"", "Content-Range": "bytes 1-3/4"])!
            return .init(file: file, response: wrong, error: nil,
                resumeData: nil, totalWritten: 4, resumedOffset: 2, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        let context = identity("a", scope: UUID())
        func download() async throws -> CacheResumableDownloads.Completion {
            try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                staging: root, multipath: false, cellular: false, valid: { true }, canRetain: { _ in true },
                progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
        }
        do { _ = try await download(); XCTFail("The first attempt must preserve its interrupted prefix") }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        do { _ = try await download(); XCTFail("A mismatching resumed offset cannot produce ready audio") }
        catch CacheResumableDownloads.Failure.invalidCompletion {}
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    private func identity(_ key: String, scope: UUID) -> CachePartialIdentity {
        .init(accountGeneration: scope, representation: key, ownerEpoch: 3,
              playbackDeviceGeneration: scope, expectedBytes: 4)
    }
    private func response(_ url: URL, code: Int = 200, etag: String) -> HTTPURLResponse {
        var headers = ["ETag": "\"" + etag + "\"", "Accept-Ranges": "bytes"]
        if code == 206 { headers["Content-Range"] = "bytes 2-3/4" }
        return HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
    @MainActor func testEarlierPartialSurvivesSuccessorAndResumesOriginalUnexpiredGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldURL = URL(string: "https://fixture.invalid/old-grant-a")!
        let newURL = URL(string: "https://fixture.invalid/new-grant-a")!
        let otherURL = URL(string: "https://fixture.invalid/grant-b")!
        let opaque = Data([7, 8])
        let bytes = Data([1, 2, 3, 4])
        let file = root.appendingPathComponent("complete")
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, request, resume, _, _ in
            calls += 1
            if calls == 1 {
                XCTAssertNil(resume)
                return .init(file: nil, response: self.response(oldURL, etag: "a"), error: URLError(.networkConnectionLost),
                    resumeData: opaque, totalWritten: 2, resumedOffset: 0, elapsed: 2, secondsSinceProgress: 0)
            }
            try! bytes.write(to: file)
            if calls == 2 {
                XCTAssertEqual(request.url, otherURL); XCTAssertNil(resume)
                return .init(file: file, response: self.response(otherURL, etag: "b"), error: nil,
                    resumeData: nil, totalWritten: 4, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            XCTAssertEqual(request.url, oldURL, "A refreshed manifest must not rewrite opaque resume data's original grant")
            XCTAssertEqual(resume, opaque)
            return .init(file: file, response: self.response(oldURL, code: 206, etag: "a"), error: nil,
                resumeData: nil, totalWritten: 4, resumedOffset: 2, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        let scope = UUID(), expires = Date().addingTimeInterval(3600)
        let first = identity("a", scope: scope), second = identity("b", scope: scope)
        func download(_ url: URL, _ identity: CachePartialIdentity) async throws -> CacheResumableDownloads.Completion {
            try await driver.download(originalURL: url, expires: expires, identity: identity, staging: root,
                multipath: false, cellular: false, valid: { true }, canRetain: { $0 <= 1024 },
                progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
        }
        do { _ = try await download(oldURL, first); XCTFail("First transport must fail with a useful retained prefix") }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        XCTAssertTrue(driver.hasPartial(for: "a"))
        XCTAssertEqual(driver.reservedPartialBytes, 6, "Whole4-byte representation plus2-byte metadata is reserved")
        _ = try await download(otherURL, second)
        XCTAssertTrue(driver.hasPartial(for: "a"), "A later asset's successful transfer must not erase the nearer prefix")
        let completed = try await download(newURL, first)
        XCTAssertTrue(completed.resumedWholeFile)
        XCTAssertEqual(try Data(contentsOf: completed.file), bytes)
        XCTAssertEqual(driver.reservedPartialBytes, 0)
    }

    @MainActor func testPriorityDeferralChargesPartialAttemptAndFullWorkBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://fixture.invalid/grant")!
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, _, _, _, _ in
            calls += 1
            if calls == 18 {
                let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1",
                    headerFields: ["X-Arrify-Deferred": "playback-priority", "Retry-After": "1"])!
                return .init(file: nil, response: response, error: nil, resumeData: nil,
                    totalWritten: 0, resumedOffset: 0, elapsed: 180, secondsSinceProgress: 0)
            }
            return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.timedOut),
                resumeData: Data([7]), totalWritten: Int64(calls * 100), resumedOffset: Int64((calls - 1) * 100),
                elapsed: 180, secondsSinceProgress: 0)
        }, checkpointPause: {})
        defer { driver.shutdown() }
        let context = CachePartialIdentity(accountGeneration: UUID(), representation: "a", ownerEpoch: 3,
            playbackDeviceGeneration: UUID(), expectedBytes: 4096)
        do {
            _ = try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600),
                identity: context, staging: root, multipath: false, cellular: false, valid: { true },
                canRetain: { _ in true }, progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
            XCTFail("The last priority response consumed the remaining logical transfer budget")
        } catch CacheResumableDownloads.Failure.workBudget {}
        catch { XCTFail("A terminal work budget must not turn into another short priority retry") }
        XCTAssertEqual(calls, 18, "A nineteenth full slice is not admitted after the charged503 attempt")
        XCTAssertEqual(driver.reservedPartialBytes, 0)

        var shortCalls = 0
        let short = CacheResumableDownloads(perform: { _, _, _, _, _ in
            shortCalls += 1
            if shortCalls == 1 {
                return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.networkConnectionLost),
                    resumeData: Data([7]), totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1",
                headerFields: ["X-Arrify-Deferred": "playback-priority", "Retry-After": "1"])!
            return .init(file: nil, response: response, error: nil, resumeData: nil,
                totalWritten: 0, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { short.shutdown() }
        for attempt in 1...20 {
            do {
                _ = try await short.download(originalURL: url, expires: Date().addingTimeInterval(3600),
                    identity: context, staging: root, multipath: false, cellular: false, valid: { true },
                    canRetain: { _ in true }, progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
                XCTFail("This controlled sequence never returns complete media")
            } catch CacheResumableDownloads.Failure.workBudget { XCTAssertEqual(attempt, 20) }
            catch is CachePlaybackPriorityDeferral { XCTAssertTrue((2..<20).contains(attempt)) }
            catch { XCTAssertEqual(attempt, 1); XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        }
        XCTAssertEqual(shortCalls, 20, "Short priority responses still count toward the20-attempt logical cap")
        XCTAssertEqual(short.reservedPartialBytes, 0)
    }

    @MainActor func testPriorityDeferralPreservesOriginalAuthorizedOpaquePartial() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = URL(string: "https://fixture.invalid/original-grant")!
        let fresh = URL(string: "https://fixture.invalid/refreshed-grant")!
        let opaque = Data([7, 8]), bytes = Data([1, 2, 3, 4])
        let file = root.appendingPathComponent("result")
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, request, resume, _, _ in
            calls += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Arrify-Work"), "prefetch",
                           "Fresh and resumed attempts stay supporting work without editing opaque resume data")
            if calls == 1 {
                return .init(file: nil, response: self.response(original, etag: "a"), error: URLError(.networkConnectionLost),
                    resumeData: opaque, totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            XCTAssertEqual(request.url, original, "A short priority deferral cannot widen or refresh the original grant")
            XCTAssertEqual(resume, opaque)
            if calls == 2 {
                try! Data([9, 9]).write(to: file)
                let deferred = HTTPURLResponse(url: original, statusCode: 503, httpVersion: "HTTP/1.1",
                    headerFields: ["X-Arrify-Deferred": "playback-priority", "Retry-After": "1"])!
                return .init(file: file, response: deferred, error: nil, resumeData: Data([0]),
                    totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            }
            try! bytes.write(to: file)
            return .init(file: file, response: self.response(original, code: 206, etag: "a"), error: nil,
                resumeData: nil, totalWritten: 4, resumedOffset: 2, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        let context = identity("a", scope: UUID())
        func download(_ url: URL) async throws -> CacheResumableDownloads.Completion {
            try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                staging: root, multipath: false, cellular: false, valid: { true }, canRetain: { _ in true },
                progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
        }
        do { _ = try await download(original); XCTFail("The first controlled request must fail") }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        XCTAssertTrue(driver.hasPartial(for: "a"))
        let reserved = driver.reservedPartialBytes
        do { _ = try await download(fresh); XCTFail("The server intentionally deferred this supporting request") }
        catch let deferred as CachePlaybackPriorityDeferral { XCTAssertEqual(deferred.seconds, 1) }
        catch { XCTFail("Priority admission must stay distinct from a failed media transfer") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The503body is not media")
        XCTAssertTrue(driver.hasPartial(for: "a"))
        XCTAssertEqual(driver.reservedPartialBytes, reserved)
        let completed = try await download(fresh)
        XCTAssertTrue(completed.resumedWholeFile)
        XCTAssertEqual(try Data(contentsOf: completed.file), bytes)
        XCTAssertEqual(driver.reservedPartialBytes, 0)
        XCTAssertEqual(calls, 3, "No hidden same-request retry is allowed while current Play owns priority")
    }

    @MainActor func testCompletedHTTP503BodyPreservesServerStatusAndCannotBecomeReady() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("http-error")
        try Data([8, 9]).write(to: file)
        let url = URL(string: "https://fixture.invalid/grant")!
        var calls = 0
        let driver = CacheResumableDownloads(perform: { _, _, _, _, _ in
            calls += 1
            return .init(file: file, response: self.response(url, code: 503, etag: "error"), error: nil,
                resumeData: nil, totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
        })
        defer { driver.shutdown() }
        do {
            _ = try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600),
                identity: identity("a", scope: UUID()), staging: root, multipath: false, cellular: false,
                valid: { true }, canRetain: { _ in true }, progress: { _, _ in },
                beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
            XCTFail("A completed error body must not become a cached asset")
        } catch APIError.rejected(let status, _, _) { XCTAssertEqual(status, 503) }
        catch { XCTFail("Actual503 must reach route evidence, not collapse into invalid completion") }
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(driver.reservedPartialBytes, 0)
    }

    @MainActor func testResumedHTTP416GetsExactlyOneFreshAttemptBeforeNormalFailure() async throws {
        for freshSucceeds in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let oldURL = URL(string: "https://fixture.invalid/old-grant")!
            let freshURL = URL(string: "https://fixture.invalid/fresh-grant")!
            let file = root.appendingPathComponent("body")
            var calls = 0
            let driver = CacheResumableDownloads(perform: { _, request, resume, _, _ in
                calls += 1
                if calls == 1 {
                    return .init(file: nil, response: self.response(oldURL, etag: "a"), error: URLError(.networkConnectionLost),
                        resumeData: Data([7]), totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
                }
                if calls == 2 {
                    XCTAssertEqual(request.url, oldURL); XCTAssertNotNil(resume)
                } else {
                    XCTAssertEqual(calls, 3, "There is at most one fresh retry")
                    XCTAssertEqual(request.url, freshURL); XCTAssertNil(resume)
                }
                let code = calls == 3 && freshSucceeds ? 200 : 416
                try! Data([1, 2, 3, 4]).write(to: file)
                return .init(file: file, response: self.response(request.url!, code: code, etag: "a"), error: nil,
                    resumeData: nil, totalWritten: 4, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            })
            defer { driver.shutdown() }
            let context = identity("a", scope: UUID())
            func download(_ url: URL) async throws -> CacheResumableDownloads.Completion {
                try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                    staging: root, multipath: false, cellular: false, valid: { true }, canRetain: { _ in true },
                    progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
            }
            do { _ = try await download(oldURL); XCTFail("Seeded partial must accompany a real transport failure") }
            catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
            do {
                let result = try await download(freshURL)
                XCTAssertTrue(freshSucceeds)
                XCTAssertFalse(result.resumedWholeFile)
                XCTAssertEqual(try Data(contentsOf: result.file), Data([1, 2, 3, 4]))
            } catch APIError.rejected(let status, _, _) {
                XCTAssertFalse(freshSucceeds); XCTAssertEqual(status, 416)
            } catch { XCTFail("Unexpected fallback error category") }
            XCTAssertEqual(calls, 3)
            XCTAssertFalse(driver.hasPartial(for: "a"))
        }
    }

    @MainActor func testOpaqueResumeNeverCarriesMorePermissiveFlagsIntoRestrictedTransfer() async throws {
        for initiallyAllowed in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let oldURL = URL(string: "https://fixture.invalid/old-grant")!
            let freshURL = URL(string: "https://fixture.invalid/fresh-grant")!
            let file = root.appendingPathComponent("whole-body")
            let bytes = Data([1, 2, 3, 4]), opaque = Data([7])
            var calls = 0
            let driver = CacheResumableDownloads(perform: { _, request, resume, _, cellular in
                calls += 1
                XCTAssertFalse(request.allowsConstrainedNetworkAccess)
                XCTAssertEqual(request.allowsCellularAccess, cellular)
                XCTAssertEqual(request.allowsExpensiveNetworkAccess, cellular)
                if calls == 1 {
                    XCTAssertEqual(cellular, initiallyAllowed); XCTAssertNil(resume)
                    return .init(file: nil, response: self.response(oldURL, etag: "a"), error: URLError(.networkConnectionLost),
                        resumeData: opaque, totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
                }
                XCTAssertEqual(cellular, !initiallyAllowed)
                if initiallyAllowed {
                    XCTAssertNil(resume, "Opaque old true flags must not override the new false request policy")
                    XCTAssertEqual(request.url, freshURL)
                } else {
                    XCTAssertEqual(resume, opaque, "Relaxing policy need not discard a safely restricted prefix")
                    XCTAssertEqual(request.url, oldURL)
                }
                try! bytes.write(to: file)
                return .init(file: file, response: self.response(request.url!, code: initiallyAllowed ? 200 : 206, etag: "a"),
                    error: nil, resumeData: nil, totalWritten: 4, resumedOffset: initiallyAllowed ? 0 : 2,
                    elapsed: 1, secondsSinceProgress: 0)
            })
            defer { driver.shutdown() }
            let context = identity("a", scope: UUID())
            func download(_ url: URL, cellular: Bool) async throws -> CacheResumableDownloads.Completion {
                try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                    staging: root, multipath: false, cellular: cellular, valid: { true }, canRetain: { _ in true },
                    progress: { _, _ in }, beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
            }
            do { _ = try await download(oldURL, cellular: initiallyAllowed); XCTFail("Seed a resumable transport failure") }
            catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
            XCTAssertTrue(driver.hasPartial(for: "a"))
            let result = try await download(freshURL, cellular: !initiallyAllowed)
            XCTAssertEqual(calls, 2, "One admitted transfer, no hidden request or playback command")
            XCTAssertEqual(try Data(contentsOf: result.file), bytes)
            XCTAssertEqual(driver.reservedPartialBytes, 0)
        }
    }

    @MainActor func testCancellationPreservesAuthorizedPartialButRevocationFencesLateResumeData() async throws {
        for revokeFirst in [false, true] {
            let entered = expectation(description: "Attempt holds cancellation outcome")
            let gate = PartialAttemptGate()
            let url = URL(string: "https://fixture.invalid/grant")!
            let driver = CacheResumableDownloads(perform: { _, _, _, _, _ in
                entered.fulfill(); await gate.wait()
                return .init(file: nil, response: self.response(url, etag: "a"), error: URLError(.cancelled),
                    resumeData: Data([7]), totalWritten: 2, resumedOffset: 0, elapsed: 1, secondsSinceProgress: 0)
            })
            defer { gate.release(); driver.shutdown() }
            let context = identity("a", scope: UUID())
            let job = Task {
                try await driver.download(originalURL: url, expires: Date().addingTimeInterval(3600), identity: context,
                    staging: FileManager.default.temporaryDirectory, multipath: false, cellular: false,
                    valid: { true }, canRetain: { _ in true }, progress: { _, _ in },
                    beforeAttempt: { _ in }, metricsForAttempt: { { _, _ in } })
            }
            await fulfillment(of: [entered], timeout: 3)
            job.cancel()
            if revokeFirst { driver.revoke() }
            gate.release()
            do { _ = try await job.value; XCTFail("Cancellation must remain cancellation") }
            catch is CancellationError {} catch { XCTFail("Unexpected cancellation category") }
            XCTAssertEqual(driver.hasPartial(for: "a"), !revokeFirst,
                           "Task cancellation alone preserves eligible data; account revocation rejects a late result")
            driver.revoke()
            XCTAssertEqual(driver.reservedPartialBytes, 0)
        }
    }
}
@MainActor private final class PartialAttemptGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
