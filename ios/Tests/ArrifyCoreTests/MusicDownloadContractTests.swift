import Foundation
import XCTest
@testable import ArrifyCore

final class MusicDownloadContractTests: XCTestCase {
    func testDownloadURLRequiresExactTrackPurposeAndEnrolledOrigin() throws {
        let endpoint = try Endpoint("https://music.example:9443")
        let path = "/api/v1/native/music-downloads/audio/17?download_grant=claims.signature"
        let url = try endpoint.musicDownloadURL(path, trackId: 17)
        XCTAssertEqual(url.host, "music.example"); XCTAssertEqual(url.port, 9443)
        for invalid in ["https://other.example" + path, "//other.example" + path, path + "&download_grant=duplicate",
                        path + "&profile=original", path + "#fragment", path.replacingOccurrences(of: "/17?", with: "/18?"),
                        path.replacingOccurrences(of: "/17?", with: "/%31%37?"), "/api/v1/stream/17?download_grant=claims.signature"] {
            XCTAssertThrowsError(try endpoint.musicDownloadURL(invalid, trackId: 17))
        }
    }
    func testDurableSongMetadataExcludesTransferCapabilities() throws {
        let data = Data(#"{"track_id":17,"track":{"id":17,"title":"Song","artist":"Artist","album":"Album"},"source_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size_bytes":1234,"mime_type":"audio/mpeg","url":"/api/v1/native/music-downloads/audio/17?download_grant=private.signature","url_expires":1900000000}"#.utf8)
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let asset = try decoder.decode(MusicDownloadAsset.self, from: data)
        XCTAssertTrue(asset.song.valid); XCTAssertEqual(asset.song.fileExtension, "mp3")
        let durable = try JSONEncoder().encode(asset.song)
        let text = try XCTUnwrap(String(data: durable, encoding: .utf8))
        XCTAssertFalse(text.contains("grant")); XCTAssertFalse(text.contains("signature")); XCTAssertFalse(text.contains("url"))
        XCTAssertEqual(try JSONDecoder().decode(DownloadedSong.self, from: durable), asset.song)
    }
    func testManifestRejectsIncompleteMisidentifiedAndExpiredPages() throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let raw = #"{"item":{"id":"album","kind":"albums","name":"Album","subtitle":"Artist","section":"","track_count":1},"revision":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","total":1,"items":[{"track_id":17,"track":{"id":17,"title":"Song","artist":"Artist","album":"Album"},"source_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size_bytes":1234,"mime_type":"audio/mpeg","url":"/api/v1/native/music-downloads/audio/17?download_grant=claims.signature","url_expires":1900001000}],"next_offset":null}"#
        let now = Date(timeIntervalSince1970: 1900000000)
        try decoder.decode(MusicDownloadPage.self, from: Data(raw.utf8)).validate(offset: 0, now: now)
        for invalid in [raw.replacingOccurrences(of: "\"track_id\":17", with: "\"track_id\":18"),
                        raw.replacingOccurrences(of: "\"size_bytes\":1234", with: "\"size_bytes\":0"),
                        raw.replacingOccurrences(of: "\"next_offset\":null", with: "\"next_offset\":1"),
                        raw.replacingOccurrences(of: "1900001000", with: "1899999999"),
                        raw.replacingOccurrences(of: "\"total\":1", with: "\"total\":2")] {
            let value = try decoder.decode(MusicDownloadPage.self, from: Data(invalid.utf8))
            XCTAssertThrowsError(try value.validate(offset: 0, now: now))
        }
    }
}
