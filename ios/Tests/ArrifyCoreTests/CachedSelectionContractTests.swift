import XCTest
@testable import ArrifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class CachedSelectionContractTests: XCTestCase {
    func testLegacyServerNeverReceivesAnUnreceiptedCachedPlay() async throws {
        let transport = CachedSelectionContractTransport()
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "test", password: "test", deviceName: "test")
        await transport.setSupport(false)
        var command = PlaybackCommand(action: "play", deviceId: "aabbccddeeff0011")
        command.cachedTransitionId = UUID().uuidString.lowercased(); command.cachedPrefixIds = [8,7,8]
        do { _ = try await api.command(command); XCTFail("Legacy server cannot accept a cached selection") }
        catch APIError.unsupportedServer {}
        let posts = await transport.playPosts
        XCTAssertEqual(posts, 0, "Unknown fields must never turn an immutable cached Play into a legacy mutation")
    }

    func testNegotiatedSelectionSendsExactFrozenPayloadAndDecodesReceipt() async throws {
        let transport = CachedSelectionContractTransport()
        let api = APIClient(transport: transport, store: MemoryStore())
        try await api.login(endpoint: "https://fixture.invalid", username: "test", password: "test", deviceName: "test")
        var command = PlaybackCommand(action: "play", deviceId: "aabbccddeeff0011")
        command.cachedTransitionId = "abcdef00-1234-5678-abcd-123456789abc"
        command.cachedPrefixIds = [8,7,8]; command.ids = [8,7,8]
        command.ownerEpoch = 1; command.expectedRevision = 2; command.expectedCurrent = 2
        command.expectedIntent = 2; command.expectedPlayId = 2
        let first = try await api.command(command), second = try await api.command(command)
        XCTAssertEqual(first.cachedPlaybackReceipt?.id, command.cachedTransitionId)
        XCTAssertEqual(first.cachedPlaybackReceipt?.prefixIds, [8,7,8])
        XCTAssertEqual(second.cachedPlaybackReceipt?.queueRevision, first.queueRevision)
        let payloads = await transport.payloads
        XCTAssertEqual(payloads.count, 2)
        let firstJSON = try JSONSerialization.jsonObject(with: payloads[0]) as? NSDictionary
        let secondJSON = try JSONSerialization.jsonObject(with: payloads[1]) as? NSDictionary
        XCTAssertEqual(firstJSON, secondJSON)
    }
}

private actor CachedSelectionContractTransport: HTTPTransport {
    let fallback = FakeTransport()
    var support = true
    private(set) var playPosts = 0
    private(set) var payloads: [Data] = []
    func setSupport(_ value: Bool) { support = value }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        if request.url?.path.hasSuffix("/capabilities") == true {
            let reply = try await fallback.send(request)
            var value = try JSONSerialization.jsonObject(with: reply.data) as! [String: Any]
            if support { value["features"] = (value["features"] as? [String] ?? []) + ["cached_playback_v1"] }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: value))
        }
        if request.url?.path.hasSuffix("/native/playback") == true, request.httpMethod == "POST" {
            playPosts += 1; payloads.append(request.httpBody!)
            return HTTPResult(status: 200, data: Data(#"{"partial":false,"current_track_id":8,"position_seconds":0,"server_time":3,"queue_revision":3,"owner_device_id":"aabbccddeeff0011","owner_epoch":1,"intent":3,"playing":true,"observed":"buffering","seek_target_seconds":0,"seek_intent":3,"play_id":3,"upcoming_track_ids":[7,8],"cached_playback_receipt":{"id":"abcdef00-1234-5678-abcd-123456789abc","prefix_ids":[8,7,8],"owner_epoch":1,"queue_revision":3,"current_track_id":8,"intent":3,"play_id":3}}"#.utf8))
        }
        return try await fallback.send(request)
    }
}
