import Foundation

@main
enum GalleryScrollEdgeVisibilityTests {
    static func main() {
        var cases = 0
        func check(_ label: String, offset: CGFloat, inset: CGFloat, expected: Bool) {
            let result = GalleryScrollEdgeVisibility.allowsTopEffect(
                contentOffsetY: offset,
                topContentInset: inset
            )
            precondition(result == expected, "\(label): expected \(expected), got \(result)")
            cases += 1
        }

        // The native top can be -inset rather than zero. Rest/pull-down must be clear
        // for every inset, irrespective of the page's measured content padding.
        let insets: [CGFloat] = [0, 20, 59, 103, 127]
        let distances: [CGFloat] = [-180, -20, -1, 0, 0.25, 1, 1.01, 2, 12, 200, 1200]
        for inset in insets {
            for distance in distances {
                check("normalized travel \(distance) / inset \(inset)",
                      offset: distance - inset, inset: inset, expected: distance > 1)
            }
        }
        // Scroll down, return to top, refresh bounce, then scroll again.
        let refreshCycle: [CGFloat] = [0, 2, 300, 12, 1, 0, -90, 0, 2]
        for distance in refreshCycle {
            check("return/refresh cycle", offset: distance - 103, inset: 103, expected: distance > 1)
        }
        check("invalid offset", offset: .nan, inset: 0, expected: false)
        check("invalid inset", offset: 0, inset: .infinity, expected: false)
        check("invalid negative offset", offset: -.infinity, inset: 0, expected: false)
        print("GalleryScrollEdgeVisibilityTests passed (\(cases) policy cases; not UIKit rendering tests)")
    }
}
