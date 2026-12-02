import XCTest
import SwiftUI
import UIKit
@testable import Arrify

final class PlayerCompatibilityLayoutTests: XCTestCase {
    @MainActor func testPlayerGroupsReflowAcrossWindowResizeWithoutReplacingNativeChildren() async {
        let host = UIHostingController(rootView: fixture(stacked: false, large: false))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 900))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var previous: UIView?
        for width in [1194.0, 600, 320, 834] {
            window.frame.size.width = width
            host.view.frame = window.bounds
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
            guard let title = window.viewWithTag(701), let transport = window.viewWithTag(702), let output = window.viewWithTag(703) else {
                XCTFail("Every control group must remain mounted"); return
            }
            if let previous { XCTAssertTrue(output === previous, "Resizing must preserve native control identity") }
            previous = output
            let frames = [title, transport, output].map { $0.convert($0.bounds, to: host.view) }
            for frame in frames {
                XCTAssertGreaterThanOrEqual(frame.minX, -1)
                XCTAssertLessThanOrEqual(frame.maxX, width + 1)
                XCTAssertGreaterThan(frame.width, 0)
            }
            if width < 700 {
                XCTAssertLessThanOrEqual(frames[0].maxY, frames[1].minY)
                XCTAssertLessThanOrEqual(frames[1].maxY, frames[2].minY)
            } else {
                XCTAssertLessThanOrEqual(frames[0].maxX, frames[1].minX)
                XCTAssertLessThanOrEqual(frames[1].maxX, frames[2].minX)
            }
        }
    }

    @MainActor func testAccessibilityTextUsesFullWidthAndKeepsControlTargets() async {
        let host = UIHostingController(rootView: fixture(stacked: true, large: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1100))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // A detached test window does not schedule a hosting-view layout reliably.
        host.view.frame = window.bounds
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(80))
        guard let title = window.viewWithTag(701), let transport = window.viewWithTag(702), let output = window.viewWithTag(703) else {
            XCTFail("Missing accessible player groups"); return
        }
        let text = title.convert(title.bounds, to: host.view)
        let buttons = transport.convert(transport.bounds, to: host.view)
        let volume = output.convert(output.bounds, to: host.view)
        XCTAssertGreaterThan(text.height, 44, "Long large text must wrap instead of being squeezed beside controls")
        XCTAssertLessThanOrEqual(text.maxY, buttons.minY)
        XCTAssertLessThanOrEqual(buttons.maxY, volume.minY)
        XCTAssertGreaterThanOrEqual(buttons.height, 44)
        XCTAssertGreaterThanOrEqual(volume.height, 44)
    }

    private func fixture(stacked: Bool, large: Bool) -> some View {
        TabletPlayerLayout(stacked: stacked) {
            CompatibilityLabel(tag: 701, text: "A Very Long Song Title That Wraps Onto Multiple Lines During Window Resizing", fontSize: large ? 36 : 20, height: nil)
            CompatibilityLabel(tag: 702, text: "Transport", fontSize: 18, height: 56)
            CompatibilityLabel(tag: 703, text: "Native output controls", fontSize: 18, height: 44)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct CompatibilityLabel: UIViewRepresentable {
    let tag: Int
    let text: String
    let fontSize: CGFloat
    let height: CGFloat?
    func makeUIView(context: Context) -> UILabel {
        let label = UILabel(); label.tag = tag; label.numberOfLines = 0
        label.text = text; label.font = .systemFont(ofSize: fontSize)
        return label
    }
    func updateUIView(_ view: UILabel, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        return CGSize(width: width, height: height ?? uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }
}
