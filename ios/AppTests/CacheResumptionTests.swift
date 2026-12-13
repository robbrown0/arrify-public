import XCTest
import Foundation
import Network
@testable import Arrify

final class CacheResumptionTests: XCTestCase {
    func testRealInterruptedDownloadResumesRemainingRangeAndProducesIdenticalFile() async throws {
        try await exerciseResume(changedValidator: false)
    }

    func testRealChangedValidatorReplacesPrefixRatherThanMixingRepresentations() async throws {
        try await exerciseResume(changedValidator: true)
    }
    func testRealResourceTimeoutRetainsProgressAndResumesRemainingRange() async throws {
        try await exerciseResume(changedValidator: false, resourceTimeout: true)
    }

    func testRealPriority503AfterResumeCompletesWithOpaqueRetryOrBoundedFreshFallback() async throws {
        try await exerciseResume(changedValidator: false, priorityDeferral: true)
    }

    private func exerciseResume(changedValidator: Bool, resourceTimeout: Bool = false, priorityDeferral: Bool = false) async throws {
        let server = try RangeDownloadFixture()
        defer { server.stop() }
        let ready = expectation(description: "Loopback server is listening")
        server.onReady { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(server.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/fixture"))
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let pool = CacheDownloadPool(resourceTimeout: resourceTimeout ? 1 : 180)
        defer { pool.shutdown() }
        let partialWritten = resourceTimeout ? nil : expectation(description: "Actual response bytes reached the downloader")
        let once = DownloadExpectationOnce()
        let first = CacheDownloadAttempt(pool: pool, staging: staging, progress: { written, _ in
            if written >= 128 * 1024, once.claim() { partialWritten?.fulfill() }
        }, metrics: { _, _ in })
        let request: URLRequest = {
            var value = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            value.setValue("prefetch", forHTTPHeaderField: "X-Arrify-Work")
            return value
        }()
        let initial = Task { await first.run(request: request, resumeData: nil, multipath: false, cellular: false) }
        defer { initial.cancel(); first.stop(preservingPartial: false) }
        if let partialWritten {
            await fulfillment(of: [partialWritten], timeout: 10)
            first.stop(preservingPartial: true)
        }
        let interrupted = await initial.value
        XCTAssertNotNil(interrupted.error)
        if resourceTimeout { XCTAssertEqual((interrupted.error as? URLError)?.code, .timedOut) }
        XCTAssertGreaterThan(interrupted.totalWritten, 0)
        XCTAssertLessThan(interrupted.totalWritten, Int64(server.payloadSize))
        let resume = try XCTUnwrap(interrupted.resumeData, "A supported ranged/validated GET must preserve actual partial data")
        if changedValidator { server.replaceRepresentation() }
        let continuationPool = resourceTimeout ? CacheDownloadPool() : pool
        defer { if resourceTimeout { continuationPool.shutdown() } }
        let next = CacheDownloadAttempt(pool: continuationPool, staging: staging, progress: { _, _ in }, metrics: { _, _ in })
        if priorityDeferral {
            server.deferSecondRequest()
            let deferred = await next.run(request: request, resumeData: resume, multipath: false, cellular: false)
            let response = try XCTUnwrap(deferred.response)
            XCTAssertEqual(response.statusCode, 503)
            XCTAssertEqual(CachePlaybackPriorityDeferral(response: response)?.seconds, 1)
            if let file = deferred.file { try FileManager.default.removeItem(at: file) }
            // Foundation may consume its temporary prefix while processing the
            //503. Never inspect/edit opaque data; permit one fresh fallback.
            let retry = CacheDownloadAttempt(pool: continuationPool, staging: staging, progress: { _, _ in }, metrics: { _, _ in })
            var result = await retry.run(request: request, resumeData: resume, multipath: false, cellular: false)
            if result.error != nil || ![200, 206].contains(result.response?.statusCode ?? 0) {
                if let file = result.file { try FileManager.default.removeItem(at: file) }
                let fresh = CacheDownloadAttempt(pool: continuationPool, staging: staging, progress: { _, _ in }, metrics: { _, _ in })
                result = await fresh.run(request: request, resumeData: nil, multipath: false, cellular: false)
            }
            XCTAssertNil(result.error)
            XCTAssertTrue([200, 206].contains(result.response?.statusCode ?? 0))
            let file = try XCTUnwrap(result.file)
            XCTAssertEqual(try Data(contentsOf: file), server.expectedPayload)
            let ranges = server.requestedOffsets
            XCTAssertTrue((3...4).contains(ranges.count), "One priority response and at most one fresh fallback keep actual requests bounded")
            XCTAssertGreaterThan(try XCTUnwrap(ranges.dropFirst().first), 0, "The priority503 must have interrupted an actual resumed GET")
            XCTAssertEqual(server.requestedWorkHints, Array(repeating: "prefetch", count: ranges.count))
            try FileManager.default.removeItem(at: file)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty,
                          "Completed error bodies and the final media file must not leak in staging")
            return
        }
        let result = await next.run(request: request, resumeData: resume, multipath: false, cellular: false)
        XCTAssertNil(result.error)
        let file = try XCTUnwrap(result.file)
        XCTAssertEqual(try Data(contentsOf: file), server.expectedPayload)
        let ranges = server.requestedOffsets
        XCTAssertEqual(ranges.first, 0)
        XCTAssertEqual(ranges.count, 2, "One interrupted request and one continuation suffice")
        XCTAssertEqual(server.requestedWorkHints, ["prefetch", "prefetch"],
                       "Foundation's actual original and opaque-resumed requests must retain supporting-work demotion")
        XCTAssertGreaterThan(try XCTUnwrap(ranges.last), 0, "Continuation must request a remaining range, not restart blindly")
        if changedValidator {
            XCTAssertEqual(result.response?.statusCode, 200, "If-Range mismatch replaces the old representation")
        } else {
            XCTAssertEqual(result.response?.statusCode, 206)
            XCTAssertGreaterThan(result.resumedOffset, 0)
            XCTAssertLessThan(server.secondResponseBytes, server.payloadSize, "Resumption transfers fewer bytes than a second full copy")
        }
    }
}

private final class DownloadExpectationOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
}

/// A real socket fixture exercises Foundation's opaque resume handling. It is
/// deliberately separate from production origin/authorization policy.
final class RangeDownloadFixture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cache-resumption-http-fixture")
    private let listener: NWListener
    private let lock = NSLock()
    private var listeningPort: UInt16?
    private var readyCallback: (@Sendable () -> Void)?
    private var connections: [NWConnection] = []
    private var offsets: [Int] = []
    private var workHints: [String] = []
    private var secondBytes = 0
    private var totalBytesSent = 0
    private let chunkDelayMilliseconds: Int
    private var priorityDeferral = false
    private var payload: Data
    private var validator = "\"fixture-one\""
    private var modified = "Fri, 04 Dec 2026 12:00:00 GMT"
    var port: UInt16? { lock.withLock { listeningPort } }
    var requestedOffsets: [Int] { lock.withLock { offsets } }
    var requestedWorkHints: [String] { lock.withLock { workHints } }
    var secondResponseBytes: Int { lock.withLock { secondBytes } }
    var responseBytesSent: Int { lock.withLock { totalBytesSent } }
    var payloadSize: Int { queue.sync { payload.count } }
    var expectedPayload: Data { queue.sync { payload } }
    init(byteCount: Int = 2 * 1024 * 1024, chunkDelayMilliseconds: Int = 20) throws {
        self.payload = Data(repeating: 0x39, count: byteCount)
        self.chunkDelayMilliseconds = chunkDelayMilliseconds
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            let callback = self.lock.withLock { self.listeningPort = self.listener.port?.rawValue; return self.readyCallback }
            callback?()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection, bytes: Data())
        }
        listener.start(queue: queue)
    }
    func onReady(_ callback: @escaping @Sendable () -> Void) {
        let ready = lock.withLock { readyCallback = callback; return listeningPort != nil }
        if ready { callback() }
    }
    func deferSecondRequest() { queue.sync { priorityDeferral = true } }
    func replaceRepresentation() { queue.sync {
        payload = Data(repeating: 0xA6, count: payload.count)
        validator = "\"fixture-two\""; modified = "Sat, 05 Dec 2026 12:00:00 GMT"
    } }
    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() }; connections = [] }
    }
    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, finished, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let request = bytes + data
            guard request.count <= 32 * 1024 else { connection.cancel(); return }
            if request.range(of: Data("\r\n\r\n".utf8)) != nil { self.respond(connection, request: request) }
            else if !finished { self.receive(connection, bytes: request) }
            else { connection.cancel() }
        }
    }
    private func respond(_ connection: NWConnection, request: Data) {
        let lines = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1).map(String.init)
            if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        let requested = headers["range"].flatMap { Int($0.replacingOccurrences(of: "bytes=", with: "").split(separator: "-").first ?? "") } ?? 0
        let count = lock.withLock {
            offsets.append(requested); workHints.append(headers["x-arrify-work"] ?? "missing")
            return offsets.count
        }
        if priorityDeferral, count == 2 {
            let body = Data("{\"error\":{\"code\":\"playback_priority\"}}".utf8)
            let response = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nX-Arrify-Deferred: playback-priority\r\nRetry-After: 1\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let resume = requested > 0 && (headers["if-range"] == validator || headers["if-range"] == modified)
        let offset = resume ? min(requested, payload.count) : 0
        let body = payload.subdata(in: offset..<payload.count)
        let range = resume ? "Content-Range: bytes \(offset)-\(payload.count - 1)/\(payload.count)\r\n" : ""
        let response = "HTTP/1.1 \(resume ? "206 Partial Content" : "200 OK")\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\nETag: \(validator)\r\nLast-Modified: \(modified)\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\(range)\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.send(connection, body: body, offset: 0, second: count == 2)
        })
    }
    private func send(_ connection: NWConnection, body: Data, offset: Int, second: Bool) {
        guard offset < body.count else { connection.cancel(); return }
        let end = min(body.count, offset + 32 * 1024)
        connection.send(content: body.subdata(in: offset..<end), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.lock.withLock {
                self.totalBytesSent += end - offset
                if second { self.secondBytes += end - offset }
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(self.chunkDelayMilliseconds)) {
                self.send(connection, body: body, offset: end, second: second)
            }
        })
    }
}
