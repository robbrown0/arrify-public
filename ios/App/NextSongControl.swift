import SwiftUI
import UIKit

/// Native touch cancellation keeps a recognized hold from becoming a Next tap
/// on release. The same control is used in the phone/tablet and expanded bars.
struct NextSongControl: View {
    @Bindable var playback: PlaybackCoordinator
    var pointSize: CGFloat = 19
    @State private var origin = UUID()
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        HeldNextButton(pointSize: pointSize, enabled: !playback.skipPending, active: playback.fastForwarding,
            onTap: { Task { await playback.send("next") } },
            onBegin: { playback.beginFastForward(origin: origin) },
            onEnd: { playback.endFastForward(origin: origin) })
            .frame(width: 44, height: 44)
            .overlay { if playback.skipPending { ProgressView().tint(.green).allowsHitTesting(false) } }
            .onDisappear { playback.endFastForward(origin: origin) }
            .onChange(of: scenePhase) { if scenePhase != .active { playback.endFastForward(origin: origin) } }
    }
}

struct HeldNextButton: UIViewRepresentable {
    let pointSize: CGFloat
    let enabled: Bool
    let active: Bool
    let onTap: @MainActor () -> Void
    let onBegin: @MainActor () -> Bool
    let onEnd: @MainActor () -> Void
    func makeUIView(context: Context) -> NextHoldButton { NextHoldButton() }
    func updateUIView(_ button: NextHoldButton, context: Context) {
        button.onTap = onTap; button.onBegin = onBegin; button.onEnd = onEnd
        button.isEnabled = enabled
        button.tintColor = active ? .systemGreen : .white
        button.setImage(UIImage(systemName: active ? "forward.fill" : "forward.end.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize)), for: .normal)
        button.imageView?.alpha = enabled ? 1 : 0
        button.accessibilityLabel = enabled ? "Next song" : "Skipping"
        button.accessibilityValue = active ? "Fast-forwarding" : nil
        button.accessibilityHint = "Tap for the next song. Touch and hold to fast-forward."
        button.accessibilityIdentifier = "nextSong"
    }
    static func dismantleUIView(_ button: NextHoldButton, coordinator: ()) { button.endHold() }
}

@MainActor final class NextHoldButton: UIButton {
    var onTap: (@MainActor () -> Void)?
    var onBegin: (@MainActor () -> Bool)?
    var onEnd: (@MainActor () -> Void)?
    private var consumedPress = false
    private var holding = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        gesture.minimumPressDuration = 0.4; gesture.allowableMovement = 20; gesture.cancelsTouchesInView = true
        addGestureRecognizer(gesture)
        addTarget(self, action: #selector(tapped), for: .primaryActionTriggered)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        consumedPress = false
        return super.beginTracking(touch, with: event)
    }
    @objc private func tapped() { guard !consumedPress else { return }; onTap?() }
    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began: beginHold()
        case .ended, .cancelled, .failed: endHold()
        case .changed:
            if !bounds.insetBy(dx: -20, dy: -20).contains(gesture.location(in: self)) { endHold() }
        default: break
        }
    }
    func beginHold() {
        consumedPress = true
        guard isEnabled, !holding else { return }
        holding = onBegin?() == true
    }
    func endHold() {
        guard holding else { return }
        holding = false; onEnd?()
    }
    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        onTap?(); return true
    }
    override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { endHold() } }
}
