import Foundation
import XCTest
@testable import ArrifyCore

final class RemoteDiagnosticRingTests: XCTestCase {
    private let now = 2_000_000.0
    func testFailureDetailsRetainSystemCodesWithoutDescriptionsAddressesOrIdentifiers() throws {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 1,
                                 userInfo: [NSLocalizedDescriptionKey: "PRIVATE_UNDERLYING"])
        let error = NSError(domain: NSURLErrorDomain, code: -1009,
                            userInfo: [NSUnderlyingErrorKey: underlying, NSURLErrorFailingURLErrorKey: URL(string: "https://PRIVATE.example/token")!,
                                       NSLocalizedDescriptionKey: "PRIVATE_TOKEN"])
        let detail = RemoteDiagnosticRing.ErrorDetail(error, endpoint: "https://user:PRIVATE@192.168.2.6:9999/token")
        let entry = RemoteDiagnosticRing.Entry(event: .requestFailed, timestamp: now, process: .remoteExtension,
                                               stage: .challenge, failure: .network, action: .challenge, detail: detail)
        let encoded = RemoteDiagnosticRing.encode([entry], now: now)
        let decoded = try XCTUnwrap(RemoteDiagnosticRing.decode(encoded, now: now).first?.detail)
        XCTAssertEqual(decoded.domain, .url); XCTAssertEqual(decoded.code, -1009)
        XCTAssertEqual(decoded.underlyingDomain, .posix); XCTAssertEqual(decoded.underlyingCode, 1)
        XCTAssertEqual(decoded.endpointKind, .privateAddress); XCTAssertEqual(decoded.scheme, .https)
        let text = String(decoding: encoded, as: UTF8.self)
        for privateValue in ["PRIVATE", "192.168", "9999", "user:", "token", "example"] { XCTAssertFalse(text.contains(privateValue)) }
        let unknown = RemoteDiagnosticRing.ErrorDetail(NSError(domain: "PRIVATE_DOMAIN", code: 87654321))
        XCTAssertNil(unknown.domain); XCTAssertNil(unknown.code)
    }
    func testHttpRejectionDetailsAreClosedAndDnsNamesDoNotClaimPublicReachability() throws {
        let detail = RemoteDiagnosticRing.ErrorDetail(APIError.rejected(status: 403, code: "local_network_required", message: "PRIVATE_MESSAGE"),
                                                      endpoint: "https://PRIVATE.example")
        XCTAssertEqual(detail.httpStatus, 403); XCTAssertEqual(detail.rejection, .localNetworkRequired)
        XCTAssertEqual(detail.endpointKind, .dnsName)
        let unknown = RemoteDiagnosticRing.ErrorDetail(APIError.rejected(status: 403, code: "PRIVATE_CODE", message: "PRIVATE_MESSAGE"))
        XCTAssertNil(unknown.rejection); XCTAssertEqual(unknown.httpStatus, 403)
        for (endpoint, expected) in [("http://box.local", RemoteDiagnosticRing.ErrorDetail.EndpointKind.localName),
                                     ("http://[fd00::1]", .privateAddress), ("https://[::1]", .loopback),
                                     ("https://127.0.0.1", .loopback), ("https://203.0.113.8", .address)] {
            XCTAssertEqual(RemoteDiagnosticRing.ErrorDetail(URLError(.cannotConnectToHost), endpoint: endpoint).endpointKind, expected)
        }
    }
    func testMalformedFailureDetailsAreRejectedAndOldEntriesStillDecode() throws {
        for detail in [#"{"domain":"private","code":1}"#, #"{"domain":"url","code":99999999999}"#,
                       #"{"domain":"url"}"#, #"{"httpStatus":999}"#, #"{"rejection":"PRIVATE_CODE"}"#] {
            let raw = Data("[{\"event\":\"requestFailed\",\"timestamp\":2000000,\"detail\":\(detail)}]".utf8)
            XCTAssertTrue(RemoteDiagnosticRing.decode(raw, now: now).isEmpty)
        }
        let legacy = Data(#"[{"event":"requestFailed","timestamp":2000000}]"#.utf8)
        XCTAssertEqual(RemoteDiagnosticRing.decode(legacy, now: now).count, 1)
        XCTAssertNil(RemoteDiagnosticRing.decode(legacy, now: now).first?.detail)
        let entries = (0..<100).map { _ in RemoteDiagnosticRing.Entry(event: .requestFailed, timestamp: now,
            detail: .init(URLError(.notConnectedToInternet), endpoint: "https://PRIVATE.local")) }
        let encoded = RemoteDiagnosticRing.encode(entries, now: now)
        XCTAssertLessThanOrEqual(encoded.count, RemoteDiagnosticRing.maximumBytes)
        XCTAssertLessThanOrEqual(RemoteDiagnosticRing.decode(encoded, now: now).count, RemoteDiagnosticRing.maximumEvents)
        XCTAssertTrue(RemoteDiagnosticRing.decode(encoded, now: now + 8 * 86400).isEmpty)
    }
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
