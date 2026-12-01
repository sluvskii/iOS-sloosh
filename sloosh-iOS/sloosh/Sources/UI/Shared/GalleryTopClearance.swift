import Foundation

/// The reference anchor precedes the added content padding. Normalize its position
/// to the scroll view's resting top so scrolling/bouncing never changes the result.
/// Coordinates of the bar and anchor must be in the same window coordinate space.
enum GalleryTopClearance {
    static func required(
        navigationBarBottom: CGFloat,
        anchorMinY: CGFloat,
        contentOffsetY: CGFloat,
        adjustedTopInset: CGFloat
    ) -> CGFloat {
        guard navigationBarBottom.isFinite, anchorMinY.isFinite,
              contentOffsetY.isFinite, adjustedTopInset.isFinite else { return 0 }
        let restingAnchorY = anchorMinY + contentOffsetY + adjustedTopInset
        return max(0, navigationBarBottom - restingAnchorY)
    }
}
