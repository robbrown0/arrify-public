import XCTest
import UIKit
import LinkPresentation
import ArrifyCore
@testable import Arrify

@MainActor final class SongSharingPresentationTests: XCTestCase {
    func testNativeShareProvidesOneURLAndSeparateArtAndTextMetadata() throws {
        let raw = "{\"url\":\"https://music.example/s/\(String(repeating: "a", count: 32))/\(String(repeating: "B", count: 43))\",\"title\":\"Enough to Leave\",\"artist\":\"Billy Strings\"}"
        let share = try JSONDecoder().decode(SongShare.self, from: Data(raw.utf8))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { _ in UIColor.green.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 20, height: 20)) }
        let source = SongShareItemSource(share: share, cover: image)
        let controller = UIActivityViewController(activityItems: [source], applicationActivities: nil)
        XCTAssertEqual(source.activityViewControllerPlaceholderItem(controller) as? URL, share.url)
        XCTAssertEqual(source.activityViewController(controller, itemForActivityType: .message) as? URL, share.url)
        let metadata = try XCTUnwrap(source.activityViewControllerLinkMetadata(controller))
        XCTAssertEqual(metadata.title, "Enough to Leave — Billy Strings")
        XCTAssertEqual(metadata.url, share.url); XCTAssertEqual(metadata.originalURL, share.url)
        XCTAssertNotNil(metadata.imageProvider); XCTAssertNotNil(metadata.iconProvider)
        XCTAssertTrue(metadata.imageProvider?.registeredTypeIdentifiers.contains("public.jpeg") == true)
        XCTAssertTrue(metadata.iconProvider?.registeredTypeIdentifiers.contains("public.png") == true)
    }
}
