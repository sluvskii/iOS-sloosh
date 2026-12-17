import SwiftUI

/// Settings preview and loading cards share the real caption's sizing policy.
struct CatalogCaptionSkeleton: View {
    let isOverlay: Bool
    let useLogos: Bool
    let showsMetadata: Bool
    @ScaledMetric(relativeTo: .caption) private var scale: CGFloat = 1

    var shimmerSeed: String? = nil

    @ViewBuilder
    private func bar(radius: CGFloat, opacity: Double) -> some View {
        if let shimmerSeed {
            PosterShimmerPlaceholder(cornerRadius: radius, seed: shimmerSeed)
        } else {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.secondary.opacity(opacity))
        }
    }

    var body: some View {
        let layout = CatalogCaptionLayout(isOverlay: isOverlay, showsMetadata: showsMetadata, scale: scale)
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: layout.spacing) {
                bar(radius: 5, opacity: 0.25)
                    .frame(width: geometry.size.width * (useLogos && !showsMetadata ? 0.9 : 0.72), height: layout.titleAreaHeight)
                if showsMetadata {
                    bar(radius: 4, opacity: 0.15)
                        .frame(width: geometry.size.width * 0.5, height: layout.metadataHeight)
                }
            }
        }
        .frame(height: layout.totalHeight)
        .accessibilityHidden(true)
    }
}
