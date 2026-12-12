import XCTest
@testable import ArrifyCore

final class SiriContentReferenceTests: XCTestCase {
    let scope = String(repeating: "a", count: 64)
    func testStoredIdentifiersSurviveRenameButCannotCrossAccounts() throws {
        let first = try XCTUnwrap(SiriContentReference(scope: scope, kind: .song, contentId: "17", title: "Private title"))
        let renamed = try XCTUnwrap(SiriContentReference(scope: scope, kind: .song, contentId: "17", title: "Renamed"))
        XCTAssertEqual(first.id, renamed.id)
        let restored = try XCTUnwrap(SiriContentReference(identifier: first.id, expectedScope: scope))
        XCTAssertEqual(restored.contentId, "17"); XCTAssertEqual(restored.kind, .song)
        XCTAssertNil(SiriContentReference(identifier: first.id, expectedScope: String(repeating: "b", count: 64)))
        XCTAssertFalse(first.id.contains("Private"))
    }
    func testMalformedIdentifiersAndNoncanonicalTrackIdsCannotBecomePlaybackRequests() {
        for value in ["-1", "0", "01", "https://example.invalid", "9007199254740992", "17\n"] {
            XCTAssertNil(SiriContentReference(scope: scope, kind: .song, contentId: value, title: "Song"))
        }
        for value in ["", "arrify-v1.%%%", "arrify-v1." + String(repeating: "a", count: 2000)] {
            XCTAssertNil(SiriContentReference(identifier: value, expectedScope: scope))
        }
        XCTAssertNil(SiriContentReference(scope: scope, kind: .audiobook, contentId: "../book", title: "Book"))
    }
    func testSameNamedKindsRemainDistinctAndCanBeExplicitlyDisambiguated() throws {
        let candidates = try [SiriContentKind.song, .album, .playlist].map {
            try XCTUnwrap(SiriContentReference(scope: scope, kind: $0, contentId: "17", title: "Anomalý", subtitle: "Artist"))
        }
        XCTAssertEqual(SiriContentSearch("Anomaly").rank(candidates).count, 3)
        XCTAssertEqual(SiriContentSearch("album Anomaly").rank(candidates).map(\.kind), [.album])
        XCTAssertEqual(SiriContentSearch("Anomaly").rank(candidates + candidates).count, 3)
        XCTAssertEqual(SiriContentSearch("book Anomaly").kind, .audiobook)
    }
}
