import XCTest
@testable import ArrifyCore

final class RemoteAudiobookCommandTests: XCTestCase {
    private func command(_ action: String = "seek", value: Double? = 30, expires: Double = 108) -> RemoteAudiobookCommand {
        RemoteAudiobookCommand(id:"command",sessionId:"lease-digest",bookId:"book",epoch:7,
                              expires:expires,action:action,value:value)
    }
    func testDelayedCommandCannotTargetAnotherBookSessionOrOwner() {
        let command = command()
        XCTAssertTrue(command.isCurrent(session:"lease-digest",book:"book",epoch:7,now:100))
        XCTAssertFalse(command.isCurrent(session:"replacement",book:"book",epoch:7,now:100))
        XCTAssertFalse(command.isCurrent(session:"lease-digest",book:"other",epoch:7,now:100))
        XCTAssertFalse(command.isCurrent(session:"lease-digest",book:"book",epoch:8,now:100))
        XCTAssertFalse(command.isCurrent(session:"lease-digest",book:"book",epoch:7,now:109))
    }
    func testNonfinitePositionUnsupportedMusicCommandsAndInvalidRatesFailClosed() {
        for bad in [command(value:.nan), command(value:.infinity), command(value:nil),
                    command("next",value:nil), command("previous",value:nil), command("takeover",value:nil),
                    command("rate",value:0.1), command("rate",value:3.1), command(expires:.infinity),
                    command(expires:200)] {
            XCTAssertFalse(bad.isCurrent(session:"lease-digest",book:"book",epoch:7,now:100))
        }
    }
    func testSkipCommandsCarryNoOverrideOfConfiguredOwnerInterval() {
        for action in ["back","forward","pause","resume"] {
            XCTAssertTrue(command(action,value:nil).isCurrent(session:"lease-digest",book:"book",epoch:7,now:100))
            XCTAssertFalse(command(action,value:999).isCurrent(session:"lease-digest",book:"book",epoch:7,now:100))
        }
        XCTAssertTrue(command("rate",value:1.5).isCurrent(session:"lease-digest",book:"book",epoch:7,now:100))
    }
    func testOwnerWireResponseDecodesWithoutSharingMediaLease() throws {
        let json = #"{"command":{"id":"once","session_id":"digest","book_id":"book","epoch":4,"expires":108,"action":"pause","value":null}}"#
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(RemoteAudiobookPoll.self,from:Data(json.utf8))
        XCTAssertEqual(result.command?.sessionId,"digest")
        XCTAssertEqual(result.command?.bookId,"book")
        XCTAssertNil(try decoder.decode(RemoteAudiobookPoll.self,from:Data(#"{"ok":true}"#.utf8)).command)
    }
}
