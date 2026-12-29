import XCTest
import SwiftUI
import ArrifyCore
import UIKit
@testable import Arrify

final class PlayerCompatibilityLayoutTests: XCTestCase {
    @MainActor func testSongsRowPreservesOneNativeMenuAcrossRepeatedWidthChanges() async throws {
        let host = UIHostingController(rootView: songFixture())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 900))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var originalMenu: UIView?
        let widths: [CGFloat] = [320, 932, 390, 844]
        for width in Array(repeating: widths, count: 3).flatMap({ $0 }) {
            window.frame.size.width = width
            host.view.frame = window.bounds
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            let menus = descendants(window).filter { $0.accessibilityLabel == "Rotation actions" }
            XCTAssertEqual(menus.count, 1, "Sizing alternatives must not create another native menu/presentation subtree")
            let menu = try XCTUnwrap(menus.first)
            if let originalMenu { XCTAssertTrue(menu === originalMenu, "Rotation must preserve the existing native control") }
            originalMenu = menu
            let information = try XCTUnwrap(window.viewWithTag(801))
            let popularity = try XCTUnwrap(window.viewWithTag(802))
            let frames = [information, popularity, menu].map { $0.convert($0.bounds, to: host.view) }
            for frame in frames {
                XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertGreaterThanOrEqual(frame.minX, -1)
                XCTAssertLessThanOrEqual(frame.maxX, width + 1)
            }
            XCTAssertGreaterThanOrEqual(menu.bounds.height, 44)
            XCTAssertFalse(frames[0].intersects(frames[1]))
            XCTAssertFalse(frames[0].intersects(frames[2]))
            XCTAssertFalse(frames[1].intersects(frames[2]))
        }
    }

    @MainActor func testSongsRowAccessibilityAndRightToLeftKeepActionsReachable() async throws {
        let widths: [CGFloat] = [320, 600]
        for accessibility in [false, true] {
            for width in widths {
                let host = UIHostingController(rootView: songFixture(accessibility: accessibility, rightToLeft: true))
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 1000))
                window.rootViewController = host; window.makeKeyAndVisible()
                host.view.frame = window.bounds; host.view.setNeedsLayout(); host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(40))
                defer { window.isHidden = true }
                let information = try XCTUnwrap(window.viewWithTag(801))
                let popularity = try XCTUnwrap(window.viewWithTag(802))
                let menu = try XCTUnwrap(descendants(window).first { $0.accessibilityLabel == "Rotation actions" })
                let frames = [information, popularity, menu].map { $0.convert($0.bounds, to: host.view) }
                for frame in frames {
                    XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
                    XCTAssertGreaterThan(frame.width, 0)
                    XCTAssertGreaterThanOrEqual(frame.minX, -1)
                    XCTAssertLessThanOrEqual(frame.maxX, width + 1)
                }
                if accessibility {
                    XCTAssertLessThanOrEqual(frames[0].maxY, frames[1].minY)
                    XCTAssertLessThanOrEqual(frames[1].maxY, frames[2].minY)
                } else {
                    XCTAssertLessThanOrEqual(frames[2].maxX, frames[1].minX)
                    if width >= 188 + 88 + 96 {
                        XCTAssertLessThanOrEqual(frames[1].maxX, frames[0].minX)
                    } else {
                        XCTAssertLessThanOrEqual(frames[0].maxY, min(frames[1].minY, frames[2].minY))
                    }
                }
                XCTAssertGreaterThanOrEqual(menu.bounds.width, 44)
                XCTAssertGreaterThanOrEqual(menu.bounds.height, 44)
            }
        }
    }

    private func songFixture(accessibility: Bool = false, rightToLeft: Bool = false) -> some View {
        SongRowLayout(minimumInformationWidth: 188, accessibility: accessibility) {
            CompatibilityLabel(tag: 801, text: "A long song title and artist that wrap when the row narrows", fontSize: 22, height: nil)
            CompatibilityLabel(tag: 802, text: "Popularity", fontSize: 14, height: 44).frame(width: 88)
            StableSongMenu(label: "Rotation actions", actions: { [] }).frame(width: 96, height: 44)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
    }
    @MainActor private func descendants(_ root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap { descendants($0) }
    }

    @MainActor func testUnknownMusicLengthKeepsSeekSliderNeutralWithoutSeekingOrCompleting() {
        var dragging = true, draft = 410.0
        var commands: [Double] = []
        for duration in [196.0, 410.0, 0.0, Double.nan, Double.infinity] {
            dragging = true
            let timeline = PlaybackTimeline(position: 410, duration: duration)
            let slider = PlaybackPositionSlider(timeline: timeline, ownsOutput: true,
                seeking: Binding(get: { dragging }, set: { dragging = $0 }),
                seekPosition: Binding(get: { draft }, set: { draft = $0 }), seek: { commands.append($0) })
            XCTAssertEqual(timeline.position, 410, "Elapsed audio continues independently of the slider")
            XCTAssertNil(timeline.remaining)
            XCTAssertFalse(slider.enabled)
            XCTAssertEqual(slider.value.wrappedValue, slider.range.lowerBound,
                           "The actual binding used by Slider must not show a completed track")
            slider.editingChanged(false)
            XCTAssertFalse(dragging)
            XCTAssertTrue(commands.isEmpty, "Losing a duration mid-drag must not send a bogus seek")
        }
    }

    @MainActor func testKnownMusicLengthPreservesSeekBindingAndRemoteRestriction() {
        var dragging = false, draft = 0.0
        var commands: [Double] = []
        let timeline = PlaybackTimeline(position: 100, duration: 200)
        let slider = PlaybackPositionSlider(timeline: timeline, ownsOutput: true,
            seeking: Binding(get: { dragging }, set: { dragging = $0 }),
            seekPosition: Binding(get: { draft }, set: { draft = $0 }), seek: { commands.append($0) })
        XCTAssertTrue(slider.enabled)
        XCTAssertEqual(slider.value.wrappedValue, 100)
        XCTAssertEqual(slider.range, 0...200)
        slider.editingChanged(true)
        slider.value.wrappedValue = 150
        XCTAssertEqual(slider.value.wrappedValue, 150)
        slider.editingChanged(false)
        XCTAssertEqual(commands, [150])
        let remote = PlaybackPositionSlider(timeline: timeline, ownsOutput: false,
            seeking: .constant(false), seekPosition: .constant(0), seek: { commands.append($0) })
        XCTAssertFalse(remote.enabled)
        XCTAssertEqual(remote.value.wrappedValue, 100)
        remote.editingChanged(false)
        XCTAssertEqual(commands, [150])
    }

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
