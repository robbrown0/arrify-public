import Foundation
import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class SongSharingTests: XCTestCase {
    private let server = String(repeating: "a", count: 32)
    private let token = String(repeating: "B", count: 43)
    func testUniversalAndAppLinksCarryTheSamePreviewIdentity() throws {
        let web = try XCTUnwrap(SongShareLink(url: URL(string: "https://music.example/s/\(server)/\(token)")!))
        let app = try XCTUnwrap(SongShareLink(url: URL(string: "arrify://song/\(server)/\(token)")!))
        XCTAssertEqual(web, app); XCTAssertEqual(web.serverId, server); XCTAssertEqual(web.token, token)
    }
    func testMalformedAndCredentialBearingLinksAreNotPlaybackRequests() {
        let path = "/s/\(server)/\(token)"
        for value in ["http://music.example" + path, "https://user:password@music.example" + path,
                      "https://music.example" + path + "?access_token=secret", "https://music.example" + path + "#fragment",
                      "https://music.example" + path + "/artwork", "https://music.example" + path + "/",
                      "https://music.example" + path.replacingOccurrences(of: token, with: "%42" + String(token.dropFirst())),
                      "arrify://song/\(server)/short", "arrify://player/\(server)/\(token)"] {
            XCTAssertNil(URL(string: value).flatMap(SongShareLink.init(url:)), value)
        }
    }
    func testSharePreviewComposesSongAndArtistWithoutSharingExtraTextItems() throws {
        let json = "{\"url\":\"https://music.example/s/\(server)/\(token)\",\"title\":\"Enough to Leave\",\"artist\":\"Billy Strings\"}"
        let share = try JSONDecoder().decode(SongShare.self, from: Data(json.utf8))
        XCTAssertEqual(share.previewTitle, "Enough to Leave — Billy Strings")
        XCTAssertNotNil(SongShareLink(url: share.url))
    }
    func testSharedSongResolvesOnlyThroughRecipientsEnrolledAuthenticatedServer() async throws {
        let transport = SongShareTransport(), api = APIClient(transport: SongShareTransport(), store: MemoryStore())
        let recipient = APIClient(transport: transport, store: MemoryStore())
        try await recipient.login(endpoint: "https://music.example", username: "friend", password: "fixture", deviceName: "Test")
        let share = try await recipient.createSongShare(trackId: 17)
        let link = try XCTUnwrap(SongShareLink(url: share.url))
        let song = try await recipient.resolveSongShare(link)
        XCTAssertEqual(song.id, 17)
        let resolved = await transport.resolutionRequest
        XCTAssertEqual(resolved?.url?.host, "music.example")
        XCTAssertEqual(resolved?.value(forHTTPHeaderField: "Authorization"), "Bearer recipient-access")
        let wrong = try XCTUnwrap(SongShareLink(url: URL(string: "arrify://song/\(String(repeating: "f", count: 32))/\(token)")!))
        let count = await transport.resolutions
        do { _ = try await recipient.resolveSongShare(wrong); XCTFail("A different server must not receive a playback request") } catch {}
        let after = await transport.resolutions; XCTAssertEqual(after, count)
        do { _ = try await api.resolveSongShare(link); XCTFail("Signed-out clients cannot resolve private media") } catch {}
        await transport.returnUntrustedShare()
        do { _ = try await recipient.createSongShare(trackId: 17); XCTFail("A share response must stay on the public enrolled server") } catch {}
    }
}

private actor SongShareTransport: HTTPTransport {
    private let server = String(repeating: "a", count: 32)
    private let token = String(repeating: "B", count: 43)
    private var untrusted = false
    private(set) var resolutionRequest: URLRequest?
    private(set) var resolutions = 0
    func returnUntrustedShare() { untrusted = true }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        let value: [String: Any]
        if path.hasSuffix("capabilities") {
            value = ["server_id":server,"features":["rotating_refresh","native_media_manifest_v1","native_catalog_v1","native_playback_v1"]]
        } else if path.hasSuffix("sessions") {
            value = ["access_token":"recipient-access","refresh_token":"recipient-refresh","expires_in":900,"refresh_expires_in":3600,"session_id":"recipient"]
        } else if path.hasSuffix("song-shares/resolve") {
            resolutionRequest = request; resolutions += 1
            value = ["track":["id":17,"title":"Song","artist":"Artist","album":"Album"]]
        } else if path.hasSuffix("song-shares") {
            value = ["url":"https://\(untrusted ? "untrusted.invalid" : "music.example")/s/\(server)/\(token)","title":"Song","artist":"Artist"]
        } else { throw URLError(.badURL) }
        return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:value))
    }
}
