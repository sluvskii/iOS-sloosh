import Foundation

/// A drag previews locally. Only a completed horizontal drag on the same
/// item may seek. UIKit owns the mapping from finger movement to slider value.
struct PlayerScrubSession {
    private weak var item: AnyObject?
    private let duration: Double
    private let originX: CGFloat
    private(set) var preview: Double?

    init?(item: AnyObject?, duration: Double, originX: CGFloat) {
        guard let item, duration.isFinite, duration > 0, originX.isFinite else { return nil }
        self.item = item
        self.duration = duration
        self.originX = originX
    }

    mutating func move(x: CGFloat, fraction: Double) {
        guard x.isFinite, fraction.isFinite, preview != nil || abs(x - originX) >= 3 else { return }
        preview = min(1, max(0, fraction)) * duration
    }

    mutating func finish(commit: Bool, item: AnyObject?, duration: Double) -> Double? {
        defer { self.item = nil }
        guard commit, let item, item === self.item, let preview,
              duration.isFinite, duration > 0 else { return nil }
        return min(preview, duration)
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
