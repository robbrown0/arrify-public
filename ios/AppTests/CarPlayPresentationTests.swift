import XCTest
import ArrifyCore
@preconcurrency import AVFoundation
@testable import Arrify

final class CarPlayPresentationTests: XCTestCase {
    @MainActor func testCredentialRestorationCanRetryAfterProtectedStorageBecomesAvailable() async throws {
        let store=RetryCarPlayCredentials(), transport=UITestTransport()
        let seed=APIClient(transport:transport,store:store)
        try await seed.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let model=AppModel(api:APIClient(transport:transport,store:store))
        await model.restore()
        XCTAssertFalse(model.signedIn); XCTAssertNotNil(model.error)
        await model.restore()
        XCTAssertTrue(model.signedIn); XCTAssertNil(model.error)
        let loads=await store.loads; XCTAssertEqual(loads,2)
        await model.logout()
    }
    @MainActor func testCarPlayCanPrepareSavedBookStateWithoutProviderNetworkReads() async throws {
        let transport=CarPlayReadTransport()
        let api=APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let music=PlaybackCoordinator(api:api,audioSession:UITestAudioSession())
        let books=AudiobookStore(api:api,music:music,audioSession:UITestAudioSession())
        defer { books.clear(); music.stop() }
        await transport.reset()
        async let first=books.restoreLocalState()
        async let second=books.restoreLocalState()
        let ready=await (first,second)
        XCTAssertTrue(ready.0); XCTAssertTrue(ready.1)
        let requests=await transport.requests
        XCTAssertEqual(requests,0,"Local progress and skip settings must not wait for a provider request")
        XCTAssertFalse(books.playing); XCTAssertFalse(books.preparing)
    }
    @MainActor func testPhoneAndCarPlayRestoreCoalesceAndLogoutFencesLateCompletion() async throws {
        let store=HeldCarPlayCredentials(), transport=UITestTransport()
        let seed=APIClient(transport:transport,store:store)
        try await seed.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let model=AppModel(api:APIClient(transport:transport,store:store))
        let phone=Task { await model.restore() }
        for _ in 0..<100 { if await store.waiting { break }; try await Task.sleep(for:.milliseconds(10)) }
        let waiting=await store.waiting; XCTAssertTrue(waiting)
        let car=Task { await model.restore() }
        await Task.yield()
        await model.logout()
        await store.release()
        await phone.value; await car.value
        let loads=await store.loads
        XCTAssertEqual(loads,1,"Phone and CarPlay must not independently restore the account")
        XCTAssertFalse(model.signedIn)
        XCTAssertFalse(model.restoring)
        XCTAssertNil(model.error,"A stale restore must not overwrite the signed-out presentation")
        XCTAssertNil(model.playback.state)
        XCTAssertEqual(model.playback.player.rate,0)
    }
    func testVehicleLimitsKeepEveryOccurrenceReachableAndBothDirectionsAvailable() throws {
        // Duplicate track IDs are distinct collection occurrences; page indices
        // must preserve all of them, including a final partial API window.
        for limit in [3,5,12,24,50,100] {
            for actions in [0,2] {
                guard let count=CarPlayListPage.capacity(limit:limit,actions:actions) else {
                    XCTAssertLessThan(limit,actions+3); continue
                }
                for total in [0,1,40,50,51,103] {
                    var reached:[Int]=[], offset=0
                    while offset<total {
                        let end=min(total,offset+count)
                        let previous=offset>0 ? 1:0, next=end<total ? 1:0
                        XCTAssertLessThanOrEqual(end-offset+actions+previous+next,limit)
                        reached += Array(offset..<end)
                        if offset>0 { XCTAssertEqual(max(0,offset-count)+count,offset) }
                        offset=end
                    }
                    XCTAssertEqual(reached,Array(0..<total))
                }
            }
        }
        XCTAssertNil(CarPlayListPage.capacity(limit:0))
        XCTAssertNil(CarPlayListPage.capacity(limit:2))
        XCTAssertNil(CarPlayListPage.capacity(limit:4,actions:2))
        XCTAssertNil(CarPlayListPage.capacity(limit:Int.min))
        XCTAssertNil(CarPlayListPage.capacity(limit:10,actions:-1))
    }

    @MainActor func testCarPlayPresentationSharesTheExistingIdlePlayersWithoutStartingAudio() throws {
        let model=AppModel(api:APIClient(transport:UITestTransport(),store:UITestStore()))
        let player=model.playback.player, bookPlayer=try XCTUnwrap(model.books.systemSession.session.players.first)
        let scene=CarPlaySceneDelegate(model:model)
        let tabs=CarPlaySceneDelegate.makeTabs()
        XCTAssertEqual(tabs.map(\.title),["Stations","Audiobooks","Playlists","Liked Songs"])
        XCTAssertTrue(model.playback.player === player)
        XCTAssertTrue(model.books.systemSession.session.players.first === bookPlayer)
        XCTAssertEqual(player.rate,0); XCTAssertEqual(bookPlayer.rate,0)
        XCTAssertNil(player.currentItem); XCTAssertNil(bookPlayer.currentItem)
        XCTAssertNotNil(scene)
        model.books.clear(); model.playback.stop()
    }

    @MainActor func testConnectionFailureDoesNotClaimPreparingOrHealthyControls() async {
        let api=APIClient(transport:UITestTransport(),store:UITestStore())
        let activity=RemotePlaybackActivity(api:api)
        let old=activity.automatic
        defer { activity.automatic=old }
        activity.automatic=true; activity.active=true
        activity.error="Fixture failure"
        XCTAssertTrue(activity.status.contains("needs attention"))
        XCTAssertFalse(activity.status.contains("Preparing"))
        XCTAssertFalse(activity.status.contains("are active"))
        activity.error=nil
        XCTAssertEqual(activity.status,"Lock Screen controls are active.")
        activity.error="Old remote failure"
        await activity.networkChanged(wifi:true)
        await activity.update(state:nil,track:nil,destination:"",ownsOutput:true)
        XCTAssertNil(activity.error,"A remote-controller error must not follow local playback ownership")
        XCTAssertTrue(activity.status.contains("This device owns playback"))
        activity.automatic=false
        XCTAssertEqual(activity.status,"Off")
    }
}

private actor HeldCarPlayCredentials: CredentialStore {
    private var value: Credential?
    private var gate: CheckedContinuation<Void,Never>?
    private(set) var loads=0
    var waiting: Bool { gate != nil }
    func load() async -> Credential? {
        loads += 1
        let saved=value
        await withCheckedContinuation { gate=$0 }
        return saved
    }
    func save(_ credential: Credential) { value=credential }
    func clear() { value=nil }
    func release() { gate?.resume(); gate=nil }
}

private actor CarPlayReadTransport: HTTPTransport {
    private let base=UITestTransport()
    private(set) var requests=0
    func reset() { requests=0 }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        requests += 1
        return try await base.send(request)
    }
}

private actor RetryCarPlayCredentials: CredentialStore {
    private var value: Credential?
    private(set) var loads=0
    func load() throws -> Credential? {
        loads += 1
        if loads==1 { throw CocoaError(.fileReadNoPermission) }
        return value
    }
    func save(_ credential: Credential) { value=credential }
    func clear() { value=nil }
}
