import Foundation
import XCTest
@testable import ArrifyCore

final class PlaylistEditingTests: XCTestCase {
    func testOwnerAndRevisionDecodeWithoutRequiringNewFieldsFromOlderServers() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let old = #"{"id":"4","kind":"playlists","name":"My list","subtitle":"","section":"personal","track_count":2}"#
        XCTAssertNil(try decoder.decode(LibraryEntry.self, from: Data(old.utf8)).editable)
        let current = #"{"id":"4","kind":"playlists","name":"My list","subtitle":"","section":"personal","track_count":2,"editable":true,"edit_revision":"b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1","visibility":"private"}"#
        let value = try decoder.decode(LibraryEntry.self, from: Data(current.utf8))
        XCTAssertEqual(value.editable, true); XCTAssertEqual(value.editRevision?.count, 32)
        XCTAssertEqual(value.visibility, "private")
    }
    func testMovesSendIdentityAnchorsRatherThanReplacingAnUnloadedPlaylist() throws {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(PlaylistEditRequest(id: 4, revision: "revision", edit: .moveAfter(track: 2, anchor: 100)))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["id"] as? Int, 4)
        XCTAssertEqual(body["move_track_id"] as? Int, 2)
        XCTAssertEqual(body["after_track_id"] as? Int, 100)
        XCTAssertEqual(body["expected_edit_revision"] as? String, "revision")
        XCTAssertNil(body["track_ids"]); XCTAssertNil(body["before_track_id"]); XCTAssertNil(body["move_to_end"])
    }
    func testEndAndDeleteAreExplicitAndDoNotEncodeUnrelatedMutations() throws {
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let end = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(PlaylistEditRequest(id: 4, revision: "revision", edit: .moveToEnd(2)))) as? [String: Any])
        XCTAssertEqual(end["move_to_end"] as? Bool, true); XCTAssertNil(end["before_track_id"])
        let deleted = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(PlaylistEditRequest(id: 4, revision: "revision", edit: .delete))) as? [String: Any])
        XCTAssertEqual(Set(deleted.keys), ["id", "expected_edit_revision", "delete"])
        XCTAssertEqual(deleted["delete"] as? Bool, true)
    }
}
