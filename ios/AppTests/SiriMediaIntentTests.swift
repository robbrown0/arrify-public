import XCTest
import ArrifyCore
@preconcurrency import CarPlay
@preconcurrency import Intents
@testable import Arrify

final class SiriMediaIntentTests: XCTestCase {
    func testSystemIntentMapsArtistAlbumAndOptionalPlaybackValuesWithoutLosingTheRequest() {
        let artist = INPlayMediaIntent(playShuffled: true, playbackSpeed: 1, mediaSearch: INMediaSearch(mediaType: .artist, artistName: "U2"))
        let request = SiriMediaIntentHandler.Request(artist)
        XCTAssertEqual(request.query, "artist U2"); XCTAssertTrue(request.shuffled); XCTAssertTrue(request.supported)
        let album = INPlayMediaIntent(mediaSearch: INMediaSearch(mediaType: .album, artistName: "U2", albumName: "The Joshua Tree"))
        XCTAssertEqual(SiriMediaIntentHandler.Request(album).query, "album The Joshua Tree U2")
        let generic = SiriMediaIntentHandler.Request(INPlayMediaIntent(resumePlayback: true))
        XCTAssertTrue(generic.resumeCurrent); XCTAssertTrue(generic.query.isEmpty)
        let unsupported = INPlayMediaIntent(mediaSearch: INMediaSearch(genreNames: ["Rock"]))
        XCTAssertFalse(SiriMediaIntentHandler.Request(unsupported).supported)
    }
    private func reference(_ id: Int, kind: SiriContentKind = .song) -> SiriContentReference {
        SiriContentReference(scope: String(repeating: "a", count: 64), kind: kind, contentId: String(id), title: "Song \(id)", subtitle: "Artist")!
    }
    func testResolvingVoiceSearchIsReadOnlyAndAmbiguousMatchesNeverAutoPlay() async throws {
        let first = reference(1), second = reference(2), state = MediaIntentFixture()
        await state.setMatches([first, second])
        let handler = SiriMediaIntentHandler(search: { await state.search($0) }, resolve: { await state.resolve($0) }, play: { await state.play($0) })
        let candidates = try await handler.candidates(for: .init(query: "Song"))
        XCTAssertEqual(candidates, [first, second])
        let before = await state.played; XCTAssertTrue(before.isEmpty)
        do { try await handler.perform(.init(query: "Song")); XCTFail("An ambiguous result needs Siri disambiguation") } catch {}
        let after = await state.played; XCTAssertTrue(after.isEmpty)
    }
    func testSiriSelectionResolvesAgainAndRejectsUnknownOrOtherAccountIdentifiers() async throws {
        let first = reference(1), state = MediaIntentFixture()
        await state.setMatches([first])
        let handler = SiriMediaIntentHandler(search: { await state.search($0) }, resolve: { await state.resolve($0) }, play: { await state.play($0) })
        try await handler.perform(.init(identifiers: [first.id]))
        let played = await state.played; XCTAssertEqual(played, [first.id])
        let other = SiriContentReference(scope: String(repeating: "b", count: 64), kind: .song, contentId: "1", title: "Song 1")!
        do { try await handler.perform(.init(identifiers: [other.id])); XCTFail("Another account's Siri selection must fail") } catch {}
        let after = await state.played; XCTAssertEqual(after, [first.id])
    }
    func testGenericResumeDoesNotSearchAndShuffleIsCarriedToTheExistingPlayer() async throws {
        let playlist = reference(20, kind: .playlist), state = MediaIntentFixture()
        await state.setMatches([playlist])
        let handler = SiriMediaIntentHandler(search: { await state.search($0) }, resolve: { await state.resolve($0) }, play: { await state.play($0) })
        try await handler.perform(.init(audiobook: true))
        let searches = await state.searches; XCTAssertTrue(searches.isEmpty)
        try await handler.perform(.init(identifiers: [playlist.id], shuffled: true))
        let shuffled = await state.shuffled, played = await state.played
        XCTAssertTrue(shuffled); XCTAssertEqual(played.first, "resume-book")
    }
    func testUnsupportedQueueOrPlaybackOptionsCannotAffectPlayback() async throws {
        let state = MediaIntentFixture()
        let handler = SiriMediaIntentHandler(search: { await state.search($0) }, resolve: { await state.resolve($0) }, play: { await state.play($0) })
        do { try await handler.perform(.init(query: "Song", supported: false)); XCTFail("Unsupported options must fail before playback") } catch {}
        do { try await handler.perform(.init(shuffled: true)); XCTFail("Unnamed shuffle must not silently resume an unchanged queue") } catch {}
        let searches = await state.searches, played = await state.played
        XCTAssertTrue(searches.isEmpty); XCTAssertTrue(played.isEmpty)
    }
    @MainActor func testCarPlaySearchKeepsTheSystemAssistantOutOfBrowsingTabs() throws {
        let tabs=CarPlaySceneDelegate.makeTabs()
        XCTAssertTrue(tabs.dropLast().allSatisfy { $0.assistantCellConfiguration == nil })
        let search=try XCTUnwrap(tabs.last)
        XCTAssertNil(search.tabTitle); XCTAssertNotNil(search.tabImage)
        XCTAssertEqual(search.tabSystemItem,.search)
        XCTAssertEqual(search.assistantCellConfiguration?.assistantAction,.playMedia)
        XCTAssertEqual(search.assistantCellConfiguration?.visibility,.always)
        XCTAssertEqual(search.assistantCellConfiguration?.position,.top)
        let supported = Bundle.main.object(forInfoDictionaryKey: "INIntentsSupported") as? [String]
        XCTAssertEqual(supported, ["INPlayMediaIntent"])
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "INSupportedMediaCategories") as? [String], ["INMediaCategoryMusic", "INMediaCategoryAudiobooks"])
    }
}

private actor MediaIntentFixture {
    private var matches: [SiriContentReference] = []
    private(set) var played: [String] = []
    private(set) var searches: [String] = []
    private(set) var shuffled = false
    func setMatches(_ values: [SiriContentReference]) { matches = values }
    func search(_ query: String) -> [SiriContentReference] { searches.append(query); return matches }
    func resolve(_ id: String) -> SiriContentReference? { matches.first { $0.id == id } }
    func play(_ selection: SiriMediaIntentHandler.Selection) {
        switch selection {
        case .content(let content, let shuffle): played.append(content.id); shuffled = shuffle
        case .resumeMusic: played.append("resume-music")
        case .resumeCurrent: played.append("resume-current")
        case .resumeAudiobook: played.append("resume-book")
        }
    }
}
