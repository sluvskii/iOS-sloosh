import SwiftUI

enum BottomMenuDensity: Equatable, Sendable {
    case full
    case compact
    case minimal

    var horizontalPadding: CGFloat {
        switch self {
        case .full: 9.5
        case .compact: 8
        case .minimal: 7
        }
    }

    // Same first-fitting policy as the previous row-level ViewThatFits.
    static func bestFit(full: CGFloat, compact: CGFloat, availableWidth: CGFloat?) -> Self {
        guard let availableWidth, availableWidth.isFinite else { return .full }
        if full <= availableWidth { return .full }
        if compact <= availableWidth { return .compact }
        return .minimal
    }
}

struct BottomMenuBadges: Sendable {
    let full: String?
    let compact: String?
    let minimal: String?

    subscript(density: BottomMenuDensity) -> String? {
        switch density {
        case .full: full
        case .compact: compact
        case .minimal: minimal
        }
    }

    // The existing labels use fixed-size text, a 15pt icon, and a 38pt
    // minimum for icon-only labels. Compact always shares its badge with
    // either minimal (most controls) or full (backup/switching source).
    // Only the horizontal padding differs, so no font/width estimation is needed.
    func compactWidth(fullWidth: CGFloat, minimalWidth: CGFloat) -> CGFloat {
        let width: CGFloat
        if compact == minimal {
            width = minimalWidth + (compact == nil ? 0 : 2 * (
                BottomMenuDensity.compact.horizontalPadding - BottomMenuDensity.minimal.horizontalPadding
            ))
        } else {
            width = fullWidth - 2 * (
                BottomMenuDensity.full.horizontalPadding - BottomMenuDensity.compact.horizontalPadding
            )
        }
        return max(minimalWidth, min(fullWidth, width))
    }
}

struct BottomMenuBadgesKey: LayoutValueKey {
    static let defaultValue = BottomMenuBadges(full: nil, compact: nil, minimal: nil)
}

// A zero-spacing horizontal layout that proposes a single shared label
// density to the existing native Menu views, without rebuilding those views.
// The measured sizes come from the real controls, not another menu row.
struct BottomMenuDensityLayout: Layout {
    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    private struct Fit {
        let size: CGSize
        let proposal: ProposedViewSize
    }

    private func measure(_ subview: LayoutSubview, width: CGFloat?) -> Fit {
        let proposal = ProposedViewSize(width: width, height: 44)
        return Fit(size: subview.sizeThatFits(proposal), proposal: proposal)
    }

    private func totalWidth(_ fits: [Fit]) -> CGFloat {
        fits.reduce(0) { $0 + $1.size.width }
    }

    private func plan(for proposal: ProposedViewSize, subviews: Subviews) -> [Fit] {
        let full = subviews.map { measure($0, width: nil) }
        let fullWidth = totalWidth(full)
        if BottomMenuDensity.bestFit(full: fullWidth, compact: .infinity,
                                     availableWidth: proposal.width) == .full {
            return full
        }

        // A zero horizontal proposal selects the last, intrinsically sized
        // label in ViewThatFits; it does not replace the Menu presenter.
        let minimal = subviews.map { measure($0, width: 0) }
        let compact = zip(subviews, zip(full, minimal)).map { subview, fits in
            let target = subview[BottomMenuBadgesKey.self].compactWidth(
                fullWidth: fits.0.size.width,
                minimalWidth: fits.1.size.width
            )
            // A subpixel tolerance compensates for floating-point rounding,
            // not enough to fit a wider density's padding.
            return measure(subview, width: target + 0.001)
        }

        return BottomMenuDensity.bestFit(full: fullWidth, compact: totalWidth(compact),
                                         availableWidth: proposal.width) == .compact ? compact : minimal
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: totalWidth(plan(for: proposal, subviews: subviews)), height: 44)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let fits = plan(for: proposal, subviews: subviews)
        var x = bounds.minX
        for (subview, fit) in zip(subviews, fits) {
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: fit.proposal)
            x += fit.size.width
        }
    }
}
