import Foundation

/// Relative to the playhead at the start of the pan, even if playback
/// continues or the finger grabbed the bar far from the playhead.
struct PlayerScrubSession {
    private weak var item: AnyObject?
    private let duration: Double
    private let startTime: Double
    private let width: CGFloat
    private var didDrag = false

    init?(item: AnyObject?, duration: Double, startTime: Double, width: CGFloat) {
        guard let item, duration.isFinite, duration > 0, startTime.isFinite,
              width.isFinite, width > 0 else { return nil }
        self.item = item
        self.duration = duration
        self.startTime = min(duration, max(0, startTime))
        self.width = width
    }

    mutating func move(translation: CGFloat) -> Double? {
        guard item != nil, translation.isFinite, didDrag || abs(translation) >= 3 else { return nil }
        didDrag = true
        return min(duration, max(0, startTime + Double(translation / width) * duration))
    }

    // A quick swipe may end without a .changed event. Always sample the
    // final translation. A cancelled gesture has no final translation.
    mutating func finish(translation: CGFloat?, item: AnyObject?, duration: Double) -> Double? {
        defer { self.item = nil }
        guard let translation, let item, item === self.item, duration.isFinite, duration > 0,
              let target = move(translation: translation) else { return nil }
        return min(target, duration)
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
