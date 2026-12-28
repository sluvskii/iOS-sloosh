import SwiftUI

enum StudioBrandLogoPhase: Equatable {
    case loading, loaded, unavailable
}

/// A single wordmark slot, exactly like the film title-or-logo presentation.
/// Only a visibly usable decoded logo can replace the fallback name.
struct StudioBrandLogoPresentation<Artwork: View>: View {
    let title: String
    let phase: StudioBrandLogoPhase
    let maxWidth: CGFloat
    let height: CGFloat
    var centersInk = true
    private let artwork: () -> Artwork

    init(title: String, phase: StudioBrandLogoPhase, maxWidth: CGFloat, height: CGFloat,
         centersInk: Bool = true, @ViewBuilder artwork: @escaping () -> Artwork) {
        self.title = title
        self.phase = phase
        self.maxWidth = maxWidth
        self.height = height
        self.centersInk = centersInk
        self.artwork = artwork
    }

    var body: some View {
        Group {
            if phase == .loaded {
                artwork()
            } else {
                CatalogFallbackLogoTitle(title: title, isOverlay: false, centersInk: centersInk)
                    .opacity(phase == .loading ? 0.85 : 1)
            }
        }
        .frame(maxWidth: maxWidth, maxHeight: height, alignment: centersInk ? .center : .leading)
        .frame(height: height)
        .wordmarkPressInk(enabled: phase != .loading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}
