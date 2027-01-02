import XCTest
import ArrifyCore
import CryptoKit
@preconcurrency import AVFoundation
@preconcurrency import CarPlay
import UIKit
@testable import Arrify

final class CarPlayPresentationTests: XCTestCase {
    @MainActor func testDownloadedMusicListsUseSavedMetadataWithoutServerReadsAndClearWithAccount() async throws {
        let transport=CarPlayReadTransport()
        let api=APIClient(transport:transport,store:UITestStore())
        try await api.login(endpoint:"https://fixture.invalid",username:"fixture",password:"fixture",deviceName:"Test")
        let base=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        let scopeValue=await api.musicCacheScope(), scope=try XCTUnwrap(scopeValue)
        let root=base.appending(path:SHA256.hash(data:Data(scope.utf8)).map { String(format:"%02x",$0) }.joined())
        let files=MusicDownloadFiles(root:root,authority:MusicDownloadAuthority())
        _ = try await files.load()
        let source=LibrarySource(kind:"playlists",id:"saved-fixture")
        let songs=try (1...3).map { id in
            let track=try JSONDecoder().decode(Track.self,from:JSONSerialization.data(withJSONObject:
                ["id":id,"title":"Saved song \(id)","artist":"Artist","album":"Album","releaseYear":1985]))
            return DownloadedSong(track:track,sourceRevision:String(repeating:"a",count:64),sizeBytes:3,mimeType:"audio/mpeg")
        }
        let saved=MusicDownloadCollection(id:MusicDownloads.key(source),source:source,
            item:LibraryEntry(id:source.id,kind:source.kind,name:"Saved playlist",trackCount:3),revision:"fixture",songs:songs,userPaused:true)
        try await files.save(saved)
        // An incomplete playlist exposes only fully published songs locally.
        for song in [songs[0],songs[2]] {
            let staging=root.appending(path:"staging/"+UUID().uuidString+".tmp")
            try Data("abc".utf8).write(to:staging)
            _ = try await files.publish(staging,song:song)
        }
        let downloads=MusicDownloads(api:api,root:base,configuration:{ _ in .ephemeral })
        await downloads.configure()
        let model=AppModel(api:api,musicDownloads:downloads)
        defer { model.books.clear(); model.playback.stop(); downloads.clear(); try? FileManager.default.removeItem(at:base) }
        let scene=CarPlaySceneDelegate(model:model)
        let list=CPListTemplate(title:"Downloads",sections:[])
        await transport.reset()
        scene.downloadedCollections(in:list)
        XCTAssertEqual((list.sections.first?.items as? [CPListItem])?.compactMap(\.text),["Saved playlist"])
        XCTAssertEqual((list.sections.first?.items.first as? CPListItem)?.detailText,"2 downloaded songs")
        XCTAssertTrue(scene.downloadedTrackPage(saved.id,in:list))
        let rows=try XCTUnwrap(list.sections.first?.items as? [CPListItem])
        XCTAssertEqual(rows.compactMap(\.text),["Play","Shuffle","Saved song 1 (1985)","Saved song 3 (1985)"])
        let requests=await transport.requests
        XCTAssertEqual(requests,0,"Reading downloaded rows must not request or probe the catalog")
        downloads.clear()
        scene.downloadedCollections(in:list)
        XCTAssertTrue(list.sections.isEmpty)
        XCTAssertFalse(scene.downloadedTrackPage(saved.id,in:list))
    }

    @MainActor func testSearchSupersededQueryCompletesOnceAndCannotReplaceNewResults() async throws {
        let fixture=HeldCarPlaySearch()
        let search=CarPlaySearchResults(search:fixture.search,valid:{ true },debounce:{})
        var first:[[CPListItem]]=[], second:[[CPListItem]]=[]
        search.update("old") { first.append($0) }
        await waitForQuery("old",in:fixture)
        search.update("new") { second.append($0) }
        XCTAssertEqual(first.count,1); XCTAssertTrue(first[0].isEmpty)
        await waitForQuery("new",in:fixture)
        let selected=try reference("new",id:2)
        fixture.finish("new",with:[selected])
        await waitForResults(search)
        let item=try XCTUnwrap(search.items.first)
        XCTAssertEqual(search.selection(for:item),selected)
        fixture.finish("old",with:[try reference("old",id:1)])
        await Task.yield()
        XCTAssertEqual(first.count,1); XCTAssertEqual(second.count,1)
        XCTAssertEqual(search.items.first?.text,"new")
        XCTAssertEqual(search.selection(for:item),selected)
    }
    @MainActor func testClearingSearchSettlesCallbackAndRejectsLateResults() async throws {
        let fixture=HeldCarPlaySearch()
        let search=CarPlaySearchResults(search:fixture.search,valid:{ true },debounce:{})
        var completed=0, cleared=0
        search.update("held") { _ in completed+=1 }
        await waitForQuery("held",in:fixture)
        search.update("") { rows in cleared+=1; XCTAssertTrue(rows.isEmpty) }
        XCTAssertEqual(completed,1); XCTAssertEqual(cleared,1)
        fixture.finish("held",with:[try reference("held")])
        await Task.yield()
        XCTAssertTrue(search.items.isEmpty); XCTAssertFalse(search.isPending)
        XCTAssertEqual(completed,1)
    }
    @MainActor func testSearchAccountChangeAndDisconnectDiscardPendingResults() async throws {
        let fixture=HeldCarPlaySearch()
        var valid=true, callbacks=0
        let search=CarPlaySearchResults(search:fixture.search,valid:{ valid },debounce:{})
        search.update("account") { rows in callbacks+=1; XCTAssertTrue(rows.isEmpty) }
        await waitForQuery("account",in:fixture)
        valid=false
        fixture.finish("account",with:[try reference("account")])
        await waitForResults(search)
        XCTAssertEqual(callbacks,1); XCTAssertTrue(search.items.isEmpty)
        valid=true
        search.update("disconnect") { rows in callbacks+=1; XCTAssertTrue(rows.isEmpty) }
        await waitForQuery("disconnect",in:fixture)
        search.cancel()
        XCTAssertEqual(callbacks,2)
        fixture.finish("disconnect",with:[try reference("disconnect")])
        await Task.yield()
        XCTAssertEqual(callbacks,2); XCTAssertTrue(search.items.isEmpty)
    }
    @MainActor func testSearchDoesNotQueryForBlankOrOneCharacterInput() {
        var reads=0, completions=0
        let search=CarPlaySearchResults(search:{ _ in reads+=1; return [] },valid:{ true },debounce:{})
        for text in [""," "," a "] {
            search.update(text) { rows in completions+=1; XCTAssertTrue(rows.isEmpty) }
        }
        XCTAssertEqual(reads,0); XCTAssertEqual(completions,3)
        XCTAssertFalse(search.isPending)
    }
    @MainActor func testSearchFailureIsExplicitAndCannotBeSelected() async {
        let search=CarPlaySearchResults(search:{ _ in throw URLError(.notConnectedToInternet) },valid:{ true },debounce:{})
        search.update("offline") { _ in }
        await waitForResults(search)
        XCTAssertEqual(search.items.count,1)
        if let row=search.items.first {
            XCTAssertFalse(row.isEnabled); XCTAssertEqual(row.text,"Couldn’t search")
            XCTAssertNil(search.selection(for:row))
        }
    }
    @MainActor func testSearchResultTokensAreBoundedAndExpireOnTheNextQuery() async throws {
        let values=try (1...20).map { try reference("Song \($0)",id:$0) }
        let search=CarPlaySearchResults(search:{ _ in values },valid:{ true },debounce:{})
        search.update("song") { _ in }
        await waitForResults(search)
        XCTAssertEqual(search.items.count,min(6,CPListTemplate.maximumItemCount))
        let original=try XCTUnwrap(search.items.first)
        let copied=CPListItem(text:original.text,detailText:original.detailText); copied.userInfo=original.userInfo
        XCTAssertEqual(search.selection(for:copied),values.first)
        search.update("songs") { _ in }
        await waitForResults(search)
        XCTAssertNil(search.selection(for:original)); XCTAssertNil(search.selection(for:copied))
        XCTAssertEqual(search.selection(for:try XCTUnwrap(search.items.first)),values.first)
    }
    @MainActor func testSearchCompletionReentrancyPreservesTheNewestRequest() async throws {
        let fixture=HeldCarPlaySearch()
        let search=CarPlaySearchResults(search:fixture.search,valid:{ true },debounce:{})
        var replaced=0, newest=0
        search.update("first") { _ in
            search.update("newest") { _ in newest+=1 }
        }
        await waitForQuery("first",in:fixture)
        search.update("replaced") { _ in replaced+=1 }
        await waitForQuery("newest",in:fixture)
        fixture.finish("newest",with:[try reference("newest")])
        await waitForResults(search)
        fixture.finish("first",with:[])
        await Task.yield()
        XCTAssertEqual(replaced,1); XCTAssertEqual(newest,1)
        XCTAssertFalse(fixture.queries.contains("replaced"))
        XCTAssertEqual(search.items.first?.text,"newest")
    }
    @MainActor private func reference(_ title: String, id: Int = 1) throws -> SiriContentReference {
        try XCTUnwrap(SiriContentReference(scope:String(repeating:"a",count:64),kind:.song,contentId:String(id),title:title))
    }
    @MainActor private func waitForQuery(_ query: String, in fixture: HeldCarPlaySearch) async {
        for _ in 0..<300 where fixture.pending[query] == nil { try? await Task.sleep(for:.milliseconds(10)) }
        XCTAssertNotNil(fixture.pending[query])
    }
    @MainActor private func waitForResults(_ search: CarPlaySearchResults) async {
        for _ in 0..<300 where search.isPending { try? await Task.sleep(for:.milliseconds(10)) }
        XCTAssertFalse(search.isPending)
    }
    @MainActor func testContinueListeningUsesCanonicalMembershipAndRetainsOnlyDirtyOfflineProgress() throws {
        func book(_ id: String, position: Double = 20, finished: Bool = false) throws -> Audiobook {
            let value:[String:Any]=["id":id,"libraryId":"books","title":id,"author":"Author",
                "narrator":"","series":"","description":"","cover":"","duration":120,
                "progress":["currentTime":position,"lastUpdate":1,"isFinished":finished]]
            return try JSONDecoder().decode(Audiobook.self,from:JSONSerialization.data(withJSONObject:value))
        }
        let stale=try book("acknowledged"), offline=try book("dirty-offline")
        let finished=try book("dirty-finished",position:120,finished:true)
        let unread=try book("dirty-unread",position:0)
        let local=[stale,offline,finished,unread]
        let dirty:Set<String>=[offline.id,finished.id,unread.id]
        XCTAssertEqual(CarPlaySceneDelegate.continueListening(authoritative:[],local:local,
            hasPendingProgress:dirty.contains).map(\.id),[offline.id],
            "A successful empty server list cannot resurrect acknowledged, finished, or unread books")
        XCTAssertTrue(CarPlaySceneDelegate.continueListening(authoritative:[],local:[stale],
            hasPendingProgress:{ _ in false }).isEmpty)
        XCTAssertEqual(CarPlaySceneDelegate.continueListening(authoritative:nil,local:local,
            hasPendingProgress:dirty.contains).map(\.id),[stale.id,offline.id],
            "A failed network read must retain the usable local fallback")
        let remote=try book("server-current")
        XCTAssertEqual(CarPlaySceneDelegate.continueListening(authoritative:[remote,offline],local:local,
            hasPendingProgress:dirty.contains).map(\.id),[remote.id,offline.id],
            "Dirty progress supplements canonical membership without duplicate cards")
    }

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
        XCTAssertEqual(tabs.map(\.tabTitle),["Channels","Audiobooks","Library",nil])
        XCTAssertEqual(tabs[1].title,"Home")
        XCTAssertTrue(model.playback.player === player)
        XCTAssertTrue(model.books.systemSession.session.players.first === bookPlayer)
        XCTAssertEqual(player.rate,0); XCTAssertEqual(bookPlayer.rate,0)
        XCTAssertNil(player.currentItem); XCTAssertNil(bookPlayer.currentItem)
        XCTAssertNotNil(scene)
        model.books.clear(); model.playback.stop()
    }

    func testArtworkPagesRespectTileAndVehicleLimitsWithoutLosingOccurrences() {
        for limit in [3,4,12,50,Int.max] {
            for tiles in [1,2,4,Int.max] {
                guard let capacity=CarPlayListPage.tileCapacity(limit:limit,imagesPerRow:tiles) else { XCTFail("Expected usable page"); continue }
                XCTAssertLessThanOrEqual(capacity,24)
                let perRow=min(4,tiles)
                for total in [1,4,25,50,103] {
                    var found:[Int]=[]
                    for offset in stride(from:0,to:total,by:capacity) {
                        let count=min(capacity,total-offset)
                        let rows=(count+perRow-1)/perRow
                        XCTAssertLessThanOrEqual(rows+2,limit)
                        found += Array(offset..<(offset+count))
                    }
                    XCTAssertEqual(found,Array(0..<total))
                }
            }
        }
        XCTAssertNil(CarPlayListPage.tileCapacity(limit:2,imagesPerRow:4))
        XCTAssertNil(CarPlayListPage.tileCapacity(limit:12,imagesPerRow:0))
    }

    @MainActor func testCarPlayTilesComeOnlyFromConnectedServerEntriesAndUseItsArtwork() throws {
        let model=AppModel(api:APIClient(transport:UITestTransport(),store:UITestStore()))
        defer { model.books.clear(); model.playback.stop() }
        let scene=CarPlaySceneDelegate(model:model)
        XCTAssertTrue(scene.collectionEntries([]).isEmpty)
        let legacy=LibraryEntry(id:"demo-station",kind:"channels",name:"Demo station",artwork:"/api/v1/stations/artwork/demo-station")
        let custom=LibraryEntry(id:"my-channel",kind:"channels",name:"Custom station",artwork:"/api/v1/stations/artwork/my-channel",carplayArtwork:"/api/v1/stations/carplay-artwork/my-channel?v=revision")
        let entries=scene.collectionEntries([legacy,custom])
        XCTAssertEqual(entries.map(\.title),["Demo station","Custom station"])
        XCTAssertEqual(entries.map(\.path),[legacy.artwork,custom.carplayArtwork])
        let built=scene.artworkRows(entries,heading:"Channels",style:.tiles)
        XCTAssertEqual(built.bindings.count,2,"No bundled channel membership may be synthesized")
        XCTAssertEqual(built.bindings.map(\.fallbackPath),[legacy.artwork,custom.artwork])
        let replacement=scene.collectionEntries([LibraryEntry(id:"another",kind:"channels",name:"Other server")])
        XCTAssertEqual(replacement.map(\.title),["Other server"])
        XCTAssertNil(replacement.first?.path)
    }

    @MainActor func testServerArtworkFallbackAndStaleAccountFences() async {
        let image=CarPlayArtwork.placeholder(symbol:"music.note",maximum:CGSize(width:64,height:64),scale:1)
        var fetched:[String]=[]
        let result=await CarPlayArtwork.load(path:"preferred",fallback:"original",valid:{ true },fetch:{ path in
            fetched.append(path); return path == "original" ? image:nil
        })
        XCTAssertTrue(result === image)
        XCTAssertEqual(fetched,["preferred","original"])
        fetched=[]
        let preferred=await CarPlayArtwork.load(path:"preferred",fallback:"original",valid:{ true },fetch:{ path in
            fetched.append(path); return image
        })
        XCTAssertTrue(preferred === image); XCTAssertEqual(fetched,["preferred"])
        fetched=[]
        let missing=await CarPlayArtwork.load(path:"same",fallback:"same",valid:{ true },fetch:{ path in fetched.append(path); return nil })
        XCTAssertNil(missing); XCTAssertEqual(fetched,["same"],"Identical paths must not be fetched twice")
        for lateResult in [image,nil] as [UIImage?] {
            fetched=[]; var current=true
            let stale=await CarPlayArtwork.load(path:"old-account",fallback:"old-fallback",valid:{ current },fetch:{ path in
                fetched.append(path); current=false; return lateResult
            })
            XCTAssertNil(stale,"An account/page change must discard a late result")
            XCTAssertEqual(fetched,["old-account"],"Revoked context must not fetch fallback")
        }
        fetched=[]
        let unauthorized=await CarPlayArtwork.load(path:"preferred",fallback:"original",valid:{ false },fetch:{ path in fetched.append(path); return image })
        XCTAssertNil(unauthorized); XCTAssertTrue(fetched.isEmpty)
    }

    @MainActor func testCancelledArtworkReadCannotPublishOrStartFallback() async {
        let entered=expectation(description:"Artwork request is suspended")
        var gate:CheckedContinuation<UIImage?,Never>?
        var fetched:[String]=[]
        let task=Task { @MainActor in
            await CarPlayArtwork.load(path:"preferred",fallback:"original",valid:{ true },fetch:{ path in
                fetched.append(path)
                // On timeout, a task that has not entered yet must not create
                // a new suspended continuation after the cleanup below.
                guard !Task.isCancelled else { return nil }
                return await withCheckedContinuation { gate=$0; entered.fulfill() }
            })
        }
        await fulfillment(of:[entered],timeout:2)
        task.cancel(); gate?.resume(returning:nil); gate=nil
        let result=await task.value
        XCTAssertNil(result); XCTAssertEqual(fetched,["preferred"])
    }

    @MainActor func testCancellationDuringAccountValidationDoesNotStartArtworkFetch() async {
        let entered=expectation(description:"Account validation is suspended")
        var gate:CheckedContinuation<Bool,Never>?
        var fetched:[String]=[]
        let task=Task { @MainActor in
            await CarPlayArtwork.load(path:"preferred",fallback:"original",valid:{
                guard !Task.isCancelled else { return false }
                return await withCheckedContinuation { gate=$0; entered.fulfill() }
            },fetch:{ path in fetched.append(path); return nil })
        }
        await fulfillment(of:[entered],timeout:2)
        task.cancel(); gate?.resume(returning:true); gate=nil
        let result=await task.value
        XCTAssertNil(result)
        XCTAssertTrue(fetched.isEmpty,"Cancellation during suspended validation must prevent the network fetch")
    }

    @MainActor func testArtworkUsesCarScalePreservesPortraitAndBoundsMemory() throws {
        let source=UIGraphicsImageRenderer(size:CGSize(width:300,height:500)).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x:0,y:0,width:300,height:500))
        }
        let fitted=CarPlayArtwork.fitted(source,maximum:CGSize(width:120,height:120),scale:3)
        XCTAssertEqual(fitted.size.width/fitted.size.height,0.6,accuracy:0.001)
        XCTAssertEqual(fitted.size.height,120,accuracy:0.001)
        XCTAssertEqual(fitted.scale,3)
        XCTAssertEqual(fitted.renderingMode,.alwaysOriginal)
        let huge=CarPlayArtwork.fitted(source,maximum:CGSize(width:10000,height:10000),scale:3)
        XCTAssertLessThanOrEqual(try XCTUnwrap(huge.cgImage).height,768)
        XCTAssertEqual(CarPlayArtwork.pixels(maximum:CGSize(width:120,height:120),scale:3),360)
        XCTAssertEqual(CarPlayArtwork.pixels(maximum:CGSize(width:10000,height:10000),scale:3),768)
        XCTAssertEqual(CarPlayArtwork.pixels(maximum:.zero,scale:CGFloat.nan),384)
    }

    @MainActor func testNativeArtworkRowsKeepTitlesIndicesAndCompleteDisconnectedSelections() async throws {
        guard #available(iOS 26.0,*) else { throw XCTSkip("Modern CarPlay image elements require iOS26") }
        let model=AppModel(api:APIClient(transport:UITestTransport(),store:UITestStore()))
        defer { model.books.clear(); model.playback.stop() }
        let scene=CarPlaySceneDelegate(model:model)
        var selected=false
        let entries=(0..<7).map { index in
            CarPlaySceneDelegate.ArtEntry(title:"Channel \(index)",subtitle:"Subtitle \(index)",path:nil,symbol:"music.note") { _ in selected=true }
        }
        let result=scene.artworkRows(entries,heading:"Channels",style:.tiles)
        let rows=try result.rows.map { try XCTUnwrap($0 as? CPListImageRowItem) }
        XCTAssertEqual(rows.first?.text,"Channels")
        XCTAssertTrue(rows.dropFirst().allSatisfy { $0.text == nil })
        XCTAssertTrue(rows.allSatisfy { $0.allowsMultipleLines && $0.elements.count<=min(4,CPMaximumNumberOfGridImages) })
        let titles=rows.flatMap(\.elements).compactMap { ($0 as? CPListImageRowItemImageGridElement)?.title }
        XCTAssertEqual(titles,entries.map(\.title))
        XCTAssertEqual(result.bindings.count,entries.count)
        let completed=expectation(description:"Disconnected selection completes without playback")
        rows[0].listImageRowHandler?(rows[0],0,{ completed.fulfill() })
        await fulfillment(of:[completed],timeout:2)
        XCTAssertFalse(selected)
        let badIndex=expectation(description:"Invalid native selection index completes")
        rows[0].listImageRowHandler?(rows[0],999,{ badIndex.fulfill() })
        await fulfillment(of:[badIndex],timeout:2)
        XCTAssertFalse(selected)
        XCTAssertEqual(model.playback.player.rate,0)
    }

    @MainActor func testBookArtworkElementsKeepTitleAuthorAndAspect() throws {
        guard #available(iOS 26.0,*) else { throw XCTSkip("Modern CarPlay image elements require iOS26") }
        let model=AppModel(api:APIClient(transport:UITestTransport(),store:UITestStore()))
        defer { model.books.clear(); model.playback.stop() }
        let scene=CarPlaySceneDelegate(model:model)
        let entries=[CarPlaySceneDelegate.ArtEntry(title:"A long audiobook title",subtitle:"The author",path:nil,symbol:"book.closed") { _ in }]
        let result=scene.artworkRows(entries,heading:"Continue Listening",style:.books)
        let row=try XCTUnwrap(result.rows.first as? CPListImageRowItem)
        let book=try XCTUnwrap(row.elements.first as? CPListImageRowItemRowElement)
        XCTAssertEqual(book.title,"A long audiobook title"); XCTAssertEqual(book.subtitle,"The author")
        XCTAssertTrue(row.allowsMultipleLines)
        XCTAssertNotNil(book.image.cgImage)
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

@MainActor private final class HeldCarPlaySearch {
    var queries:[String]=[]
    var pending:[String:CheckedContinuation<[SiriContentReference],any Error>]=[:]
    func search(_ query: String) async throws -> [SiriContentReference] {
        queries.append(query)
        return try await withCheckedThrowingContinuation { pending[query]=$0 }
    }
    func finish(_ query: String, with values: [SiriContentReference]) { pending.removeValue(forKey:query)?.resume(returning:values) }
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
