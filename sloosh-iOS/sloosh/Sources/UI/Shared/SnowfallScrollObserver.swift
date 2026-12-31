import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A stable reference intentionally does not publish drag samples. The snow's
/// own 30 Hz TimelineView reads the current displacement; tabs, lists and
/// their navigation state never invalidate for snow motion.
@MainActor
final class SnowfallMotionSource {
    private var motion = SnowfallScrollMotion()

    func receive(_ delta: CGPoint) {
        motion.receive(delta: delta, at: ProcessInfo.processInfo.systemUptime)
    }

    func displacement() -> CGPoint {
        motion.displacement(at: ProcessInfo.processInfo.systemUptime)
    }

    func reset() { motion.reset() }
}

struct SnowfallScrollReaction: ViewModifier {
    let motion: SnowfallMotionSource
    let isSuppressedByVideo: Bool
    @AppStorage(SnowfallPolicy.settingsKey) private var enabled = SnowfallPolicy.defaultEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var observing: Bool {
        !SnowfallPolicy.isAnimationPaused(
            isEnabled: enabled,
            reduceMotion: reduceMotion,
            isSceneActive: scenePhase == .active,
            isLowPowerMode: lowPowerMode,
            isSuppressedByVideo: isSuppressedByVideo
        )
    }

    func body(content: Content) -> some View {
        content
            .gesture(SnowfallScrollObserver(isEnabled: observing, onScroll: { [motion] in motion.receive($0) }))
            .onChange(of: observing) { _, isObserving in
                if !isObserving { motion.reset() }
            }
            .onDisappear { motion.reset() }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
    }
}

/// Purely observational, with the same never-recognizes contract as the
/// existing wordmark observer. A movement affects snow only when UIKit's
/// native pan recognizer on a scroll-view ancestor is actually scrolling.
private struct SnowfallScrollObserver: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onScroll: @MainActor (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> SnowfallPassiveScrollRecognizer {
        let recognizer = SnowfallPassiveScrollRecognizer(target: nil, action: nil)
        recognizer.onScroll = onScroll
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: SnowfallPassiveScrollRecognizer, context: Context) {
        recognizer.onScroll = onScroll
        if recognizer.isEnabled != isEnabled { recognizer.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: SnowfallPassiveScrollRecognizer, context: Context) {}
}

private final class SnowfallPassiveScrollRecognizer: UIGestureRecognizer {
    var onScroll: (@MainActor (CGPoint) -> Void)?
    private var trackedTouch: UITouch?
    private var lastLocation: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, touches.count == 1, let touch = touches.first else {
            finish()
            state = .failed
            return
        }
        trackedTouch = touch
        lastLocation = touch.location(in: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch), let lastLocation else { return }
        let current = touch.location(in: nil)
        self.lastLocation = current

        // Nested horizontal shelves are respected: the ancestor whose native
        // pan is active establishes whether this is truly a scroll.
        var ancestor = touch.view
        while let view = ancestor {
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
                let phase = scroll.panGestureRecognizer.state
                if phase == .began || phase == .changed {
                    onScroll?(CGPoint(x: current.x - lastLocation.x, y: current.y - lastLocation.y))
                    return
                }
            }
            ancestor = view.superview
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish()
        state = .failed
    }

    override func reset() {
        finish()
        super.reset()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func shouldRequireFailure(of otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    private func finish() {
        trackedTouch = nil
        lastLocation = nil
    }
}
