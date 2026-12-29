#if canImport(UIKit)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Observes physical contact without ever recognizing an additional gesture.
/// UIKit delivers touches to recognizers before it resolves a ScrollView's
/// delayed button press. This is purely visual: only the native SwiftUI
/// Button/NavigationLink can activate the actual action.
struct WordmarkTouchObserver: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onContact: (Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> WordmarkPassiveTouchRecognizer {
        let recognizer = WordmarkPassiveTouchRecognizer(target: nil, action: nil)
        recognizer.onContact = onContact
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: WordmarkPassiveTouchRecognizer, context: Context) {
        recognizer.onContact = onContact
        if recognizer.isEnabled != isEnabled {
            recognizer.isEnabled = isEnabled
        }
    }

    func handleUIGestureRecognizerAction(_ recognizer: WordmarkPassiveTouchRecognizer, context: Context) {
        // Intentionally never receives an activation: this recognizer fails
        // at the end of every sequence and only reports contact below.
    }
}

final class WordmarkPassiveTouchRecognizer: UIGestureRecognizer {
    var onContact: ((Bool) -> Void)?
    private var trackedTouch: UITouch?
    private var tracking = WordmarkContactTracking()

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, touches.count == 1, let touch = touches.first else {
            finish()
            state = .failed
            return
        }
        trackedTouch = touch
        tracking.begin(at: touch.location(in: nil))
        if tracking.isDown { onContact?(true) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        let wasDown = tracking.isDown
        tracking.move(to: touch.location(in: nil))
        if wasDown && !tracking.isDown {
            onContact?(false)
            trackedTouch = nil
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish()
        // Never set .recognized/.began: it cannot consume a tap or scroll.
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
        let wasDown = tracking.isDown
        trackedTouch = nil
        tracking.end()
        if wasDown { onContact?(false) }
    }
}
#endif
