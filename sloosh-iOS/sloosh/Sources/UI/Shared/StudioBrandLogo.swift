import SwiftUI
import UIKit

/// Shared title-or-logo behavior for studios and networks. Uses the movie
/// wordmark typography and loading wave; successful art replaces the title.
struct StudioBrandArtwork: View {
    let brand: StudioBrand
    let title: String
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    var centersInk = true
    @Environment(\.colorScheme) private var colorScheme

    init(brand: StudioBrand, title: String, maxWidth: CGFloat, maxHeight: CGFloat, centersInk: Bool = true) {
        self.brand = brand
        self.title = title
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.centersInk = centersInk
    }

    var body: some View {
        AsyncCachedImage(
            url: brand.logoURL(for: colorScheme == .dark ? .dark : .light),
            fallbackUrl: brand.fallbackLogoURL,
            maxPixelSize: 540,
            revealsSmoothly: false
        ) {
            presentation(.loading)
                .detailLogoLoading(true)
        } content: { image in
            if let rendered = StudioLogoDisplayCache.prepared(image, darkBackground: colorScheme == .dark,
                                                               protection: .forBrand(brand)) {
                presentation(.loaded, image: rendered)
            } else {
                // A successfully decoded transparent/unreadable image is not artwork.
                presentation(.unavailable)
            }
        } fallback: {
            presentation(.unavailable)
        }
    }

    private func presentation(_ phase: StudioBrandLogoPhase, image: UIImage? = nil) -> some View {
        StudioBrandLogoPresentation(title: title, phase: phase, maxWidth: maxWidth,
                                    height: maxHeight, centersInk: centersInk) {
            if let image {
                Image(uiImage: image)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            }
        }
    }
}

/// Weak-key cache so scrolling or repeated SwiftUI body evaluation doesn't
/// repeatedly rasterize artwork, and it does not pin the shared image cache.
@MainActor
private enum StudioLogoDisplayCache {
    private enum Value {
        case original
        case transformed(UIImage)
        case unavailable
    }

    private struct VariantKey: Hashable {
        let darkBackground: Bool
        let protection: StudioLogoRaster.Protection
    }

    private final class Entry: NSObject {
        var variants: [VariantKey: Value] = [:]
    }

    private static let entries = NSMapTable<UIImage, Entry>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    static func prepared(_ image: UIImage, darkBackground: Bool, protection: StudioLogoRaster.Protection) -> UIImage? {
        let variant = VariantKey(darkBackground: darkBackground, protection: protection)
        let entry: Entry
        if let existing = entries.object(forKey: image) {
            entry = existing
        } else {
            entry = Entry()
            entries.setObject(entry, forKey: image)
        }

        let value: Value
        if let existing = entry.variants[variant] {
            value = existing
        } else if let cgImage = image.cgImage,
                  let result = StudioLogoRaster.prepare(cgImage, darkBackground: darkBackground, protection: protection) {
            if result.treatment == .original {
                value = .original
            } else {
                value = .transformed(UIImage(cgImage: result.image, scale: image.scale, orientation: image.imageOrientation))
            }
            entry.variants[variant] = value
        } else {
            value = .unavailable
            entry.variants[variant] = value
        }
        switch value {
        case .original: return image
        case .transformed(let prepared): return prepared
        case .unavailable: return nil
        }
    }
}

/// Stable tile/section dimensions; title and actual logo are mutually exclusive.
struct StudioBrandWordmark: View {
    let brand: StudioBrand
    let title: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        StudioBrandArtwork(brand: brand, title: title, maxWidth: width, maxHeight: height)
            .frame(width: width, height: height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
    }
}

/// Compact logo or fallback wordmark, no extra caption or glass background.
/// The metadata link maintains a stable, at least 44pt tap target.
struct StudioBrandDetailLabel: View {
    let brand: StudioBrand
    let title: String
    @ScaledMetric(relativeTo: .subheadline) private var logoHeight: CGFloat = 32

    var body: some View {
        let artworkHeight = min(logoHeight, 48)
        StudioBrandArtwork(brand: brand, title: title, maxWidth: 112, maxHeight: artworkHeight)
            .frame(maxWidth: .infinity)
            .frame(height: max(44, artworkHeight))
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
    }
}

/// Small inline logo alongside "Другие релизы", showing the same title
/// fallback when there is no usable brand artwork.
struct StudioBrandRelatedLabel: View {
    let brand: StudioBrand
    let title: String

    var body: some View {
        StudioBrandArtwork(brand: brand, title: title, maxWidth: 92, maxHeight: 21)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
    }
}
