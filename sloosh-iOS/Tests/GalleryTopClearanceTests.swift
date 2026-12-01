import Foundation

@main
enum GalleryTopClearanceTests {
    static func expect(
        _ name: String,
        bar: CGFloat,
        anchor: CGFloat,
        offset: CGFloat,
        inset: CGFloat,
        expected: CGFloat
    ) {
        let result = GalleryTopClearance.required(
            navigationBarBottom: bar,
            anchorMinY: anchor,
            contentOffsetY: offset,
            adjustedTopInset: inset
        )
        precondition(abs(result - expected) < 0.001, "\(name): expected \(expected), got \(result)")
    }

    static func main() {
        // Missing propagation in a nested pager: automatic top inset is zero.
        expect("underlapping at rest", bar: 103, anchor: 0, offset: 0, inset: 0, expected: 103)
        expect("status area already reserved", bar: 103, anchor: 59, offset: 0, inset: 0, expected: 44)
        // UIKit already reserves all/part of the bar: do NOT duplicate the space.
        expect("native safe area", bar: 103, anchor: 103, offset: -103, inset: 103, expected: 0)
        expect("partial safe area", bar: 103, anchor: 59, offset: -59, inset: 59, expected: 44)
        expect("viewport below bar", bar: 103, anchor: 103, offset: 0, inset: 0, expected: 0)
        expect("already extra spacing", bar: 103, anchor: 119, offset: 0, inset: 0, expected: 0)

        // Scrolling and overscroll move the reference anchor, not the required padding.
        for distance in stride(from: -160, through: 2000, by: 8) {
            let y = CGFloat(distance)
            expect("underlap scroll \(distance)", bar: 103, anchor: -y, offset: y, inset: 0, expected: 103)
            expect("native scroll \(distance)", bar: 103, anchor: 103 - y, offset: y - 103, inset: 103, expected: 0)
            expect("partial scroll \(distance)", bar: 103, anchor: 59 - y, offset: y - 59, inset: 59, expected: 44)
        }

        expect("landscape", bar: 44, anchor: 0, offset: 0, inset: 0, expected: 44)
        expect("larger bar", bar: 127, anchor: 59, offset: 0, inset: 0, expected: 68)
        expect("window offset", bar: 303, anchor: 200, offset: 0, inset: 0, expected: 103)
        expect("fractional geometry", bar: 102.5, anchor: -17.25, offset: 17.25, inset: 0, expected: 102.5)
        expect("no bar overlap", bar: 0, anchor: 0, offset: 0, inset: 0, expected: 0)
        expect("invalid geometry", bar: .infinity, anchor: 0, offset: 0, inset: 0, expected: 0)
        expect("invalid offset", bar: 103, anchor: 0, offset: .nan, inset: 0, expected: 0)
        print("GalleryTopClearanceTests passed (826 geometry cases; not UIKit rendering tests)")
    }
}
