import Foundation

/// Keep the duration and item stable while UIKit owns the slider value.
struct PlayerScrubSession {
    private weak var item: AnyObject?
    private let duration: Double
    private let initialFraction: Float
    private let originX: CGFloat?
    private var didDrag = false

    init?(item: AnyObject?, duration: Double, initialFraction: Float, touchX: CGFloat?) {
        guard let item, duration.isFinite, duration > 0, initialFraction.isFinite else { return nil }
        self.item = item
        self.duration = duration
        self.initialFraction = initialFraction
        self.originX = touchX
    }

    mutating func preview(fraction: Float, touchX: CGFloat?) -> Double? {
        guard item != nil else { return nil }
        if let originX, let touchX {
            didDrag = didDrag || abs(touchX - originX) >= 3
        } else {
            // UIKit may send a native value without a corresponding UITouch.
            didDrag = true
        }
        guard didDrag else { return nil }
        return Self.time(fraction: fraction, duration: duration)
    }

    // A nil fraction means cancellation. Consume the session on every exit.
    mutating func finish(fraction: Float?, touchX: CGFloat?, item: AnyObject?, duration: Double) -> Double? {
        defer { self.item = nil }
        guard let item, item === self.item, duration.isFinite, duration > 0,
              let fraction, fraction != initialFraction,
              let target = preview(fraction: fraction, touchX: touchX) else { return nil }
        return min(target, duration)
    }

    static func time(fraction: Float, duration: Double) -> Double? {
        guard fraction.isFinite, duration.isFinite, duration > 0 else { return nil }
        return Double(min(1, max(0, fraction))) * duration
    }

    static func fraction(time: Double, duration: Double) -> Float {
        guard time.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return Float(min(1, max(0, time / duration)))
    }
}

enum PlayerTimeSafety {
    static func wholeSeconds(_ seconds: Double) -> Int? {
        guard seconds >= 0 else { return nil }
        return Int(exactly: seconds.rounded(.down))
    }
}
