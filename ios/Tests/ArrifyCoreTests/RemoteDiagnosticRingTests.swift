import Foundation
import XCTest
@testable import ArrifyCore

final class RemoteDiagnosticRingTests: XCTestCase {
    private let now = 2_000_000.0
    func testStageMetadataPreservesLegacyReaderCompatibilityAndBounds() throws {
        struct LegacyEntry: Decodable { let event: RemoteDiagnosticRing.Event; let timestamp: Double; let latencyBucket: Int? }
        let entries = (0..<100).map { i in
            RemoteDiagnosticRing.Entry(event: .requestFailed, timestamp: now - Double(i),
                process: .remoteExtension, stage: .responseDecode, failure: .decoding, action: .register)
        }
        let data = RemoteDiagnosticRing.encode(entries, now: now)
        let current = RemoteDiagnosticRing.decode(data, now: now)
        XCTAssertEqual(current.count, 64)
        XCTAssertEqual(current.first?.stage, .responseDecode)
        XCTAssertEqual(current.first?.action, .register)
        XCTAssertEqual(try JSONDecoder().decode([LegacyEntry].self, from: data).count, 64)
        XCTAssertLessThanOrEqual(data.count, RemoteDiagnosticRing.maximumBytes)
        let legacy = Data(#"[{"event":"requestFailed","timestamp":2000000}]"#.utf8)
        XCTAssertEqual(RemoteDiagnosticRing.decode(legacy, now: now).count, 1)
        XCTAssertNil(RemoteDiagnosticRing.decode(legacy, now: now).first?.stage)
    }
    func testFailureClassificationDoesNotGuessSystemFailureFromErrorCodeZero() {
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(NSError(domain: "private", code: 0)), .other)
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(CancellationError()), .cancelled)
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(URLError(.cancelled)), .cancelled)
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(URLError(.timedOut)), .timeout)
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(APIError.invalidResponse), .invalidData)
        XCTAssertEqual(RemoteDiagnosticRing.Failure.classify(APIError.rejected(status: 403, code: "private", message: "secret")), .authorization)
    }
    func testStageFieldsRejectArbitraryTextAndAppBreadcrumbsStayPrivate() {
        for key in ["stage", "process", "failure", "action"] {
            let raw = Data("[{\"event\":\"requestFailed\",\"timestamp\":2000000,\"\(key)\":\"https://private.invalid/token\"}]".utf8)
            XCTAssertTrue(RemoteDiagnosticRing.decode(raw, now: now).isEmpty)
        }
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-controls-setup-failed remote-stage=systemStart failure-kind=systemInternal url=https://private.invalid token=secret"),
                       "remote-controls-setup-failed remote-stage=systemStart failure-kind=systemInternal")
        XCTAssertEqual(PlaybackDiagnosticSanitizer.event("remote-controls-setup-failed remote-stage=private-title failure-kind=private-secret"),
                       "remote-controls-setup-failed")
    }
    func testLatencyBucketsAndInvalidDurations() {
        let values: [Double] = [0, 0.249, 0.25, 0.999, 1, 2.999, 3, 9.999, 10, 1000]
        XCTAssertEqual(values.map { RemoteDiagnosticRing.Entry(event: .commandConfirmed, timestamp: now, latencySeconds: $0).latencyBucket }, [0,0,1,1,2,2,3,3,4,4])
        for value in [-1, Double.nan, Double.infinity] {
            XCTAssertNil(RemoteDiagnosticRing.Entry(event: .commandFailed, timestamp: now, latencySeconds: value).latencyBucket)
        }
    }
    func testBoundedRetentionAndInvalidTimestamps() {
        var values = (0..<100).map { RemoteDiagnosticRing.Entry(event: .tokenChanged, timestamp: now - Double(100 - $0)) }
        values += [now - 7*86400 - 1, now + 301, Double.nan, Double.infinity, -1].map { .init(event: .commandFailed, timestamp: $0) }
        let data = RemoteDiagnosticRing.encode(values, now: now)
        let decoded = RemoteDiagnosticRing.decode(data, now: now)
        XCTAssertEqual(decoded.count, 64)
        XCTAssertEqual(decoded.first?.timestamp, now - 64)
        XCTAssertEqual(decoded.last?.timestamp, now - 1)
        XCTAssertLessThanOrEqual(data.count, RemoteDiagnosticRing.maximumBytes)
        XCTAssertTrue(RemoteDiagnosticRing.decode(Data(repeating: 32, count: RemoteDiagnosticRing.maximumBytes + 1), now: now).isEmpty)
        XCTAssertTrue(RemoteDiagnosticRing.decode(data, now: now + 8*86400).isEmpty)
    }
    func testPersistedExtraFieldsAreRemovedAndUnknownEventsFailClosed() throws {
        let raw = Data("""
        [{"event":"commandFailed","timestamp":2000000,"latencyBucket":2,"token":"SECRET","url":"https://secret.example"},
         {"event":"commandFailed","timestamp":2000000,"latencyBucket":99}]
        """.utf8)
        let safe = RemoteDiagnosticRing.encode(RemoteDiagnosticRing.decode(raw, now: now), now: now)
        XCTAssertEqual(RemoteDiagnosticRing.decode(safe, now: now).count, 1)
        let text = try XCTUnwrap(String(data: safe, encoding: .utf8))
        XCTAssertFalse(text.contains("SECRET")); XCTAssertFalse(text.contains("secret.example")); XCTAssertFalse(text.contains("token"))
        XCTAssertTrue(RemoteDiagnosticRing.decode(Data("[{\"event\":\"private title\",\"timestamp\":2000000}]".utf8), now: now).isEmpty)
    }
}
