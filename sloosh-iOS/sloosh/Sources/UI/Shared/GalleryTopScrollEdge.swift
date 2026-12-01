import SwiftUI

/// Keep the native top effect absent at the resting top of each vertical page.
/// No change to card spacing, native paging, the bottom edge, or blur rendering.
private struct GalleryTopScrollEdge: ViewModifier {
    @State private var allowsTopEffect = false

    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectHidden(!allowsTopEffect, for: .top)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                GalleryScrollEdgeVisibility.allowsTopEffect(
                    contentOffsetY: geometry.contentOffset.y,
                    topContentInset: geometry.contentInsets.top
                )
            } action: { _, allowed in
                // Only invalidate on crossing the resting-top boundary, not every frame.
                // No custom opacity animation or delayed blur handover.
                allowsTopEffect = allowed
            }
    }
}

extension View {
    func galleryTopScrollEdge() -> some View {
        modifier(GalleryTopScrollEdge())
    }
}
