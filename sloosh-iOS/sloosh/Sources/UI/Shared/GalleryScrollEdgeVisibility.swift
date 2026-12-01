import Foundation

/// Visibility permission only; the native soft scroll-edge effect still draws the blur.
/// The measured content padding is deliberately NOT a scroll-distance threshold.
enum GalleryScrollEdgeVisibility {
    static func allowsTopEffect(contentOffsetY: CGFloat, topContentInset: CGFloat) -> Bool {
        guard contentOffsetY.isFinite, topContentInset.isFinite else { return false }
        // Ignore sub-point resting-layout noise. Negative travel is pull-to-refresh.
        return contentOffsetY + topContentInset > 1
    }
}
