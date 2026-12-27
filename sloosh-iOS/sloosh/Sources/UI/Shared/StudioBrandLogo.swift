import SwiftUI
import UIKit

/// The same trusted, theme-aware artwork on every company/network surface.
/// Only an alpha-backed monochrome mark is templated if it would otherwise
/// disappear against the local appearance; colored and mixed marks stay original.
struct StudioBrandArtwork<Fallback: View>: View {
    let brand: StudioBrand
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    private let fallback: () -> Fallback
    private let detailAppearance: Bool
    private let detailCaption: String?
    private let detailCaptionHeight: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    init(brand: StudioBrand, maxWidth: CGFloat, maxHeight: CGFloat,
         detailAppearance: Bool = false, detailCaption: String? = nil, detailCaptionHeight: CGFloat = 24,
         @ViewBuilder fallback: @escaping () -> Fallback) {
        self.brand = brand
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.detailAppearance = detailAppearance
        self.detailCaption = detailCaption
        self.detailCaptionHeight = detailCaptionHeight
        self.fallback = fallback
    }

    var body: some View {
        AsyncCachedImage(
            url: brand.logoURL(for: colorScheme == .dark ? .dark : .light),
            fallbackUrl: brand.fallbackLogoURL,
            maxPixelSize: 540,
            revealsSmoothly: false
        ) {
            fallback()
        } content: { image in
            if detailAppearance {
                detailContent(image)
            } else {
                let ink = sampledRGBA(image).map { StudioLogoContrast.classify(premultipliedRGBA: $0) } ?? .mixed
                let needsContrast = (ink == .dark && colorScheme == .dark) || (ink == .light && colorScheme == .light)
                Image(uiImage: image)
                    .renderingMode(needsContrast ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.primary)
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
            }
        } fallback: {
            fallback()
        }
    }

    @ViewBuilder
    private func detailContent(_ image: UIImage) -> some View {
        if let rgba = sampledRGBA(image),
           let ink = StudioLogoContrast.detailInk(premultipliedRGBA: rgba) {
            let needsContrast = (ink == .dark && colorScheme == .dark) || (ink == .light && colorScheme == .light)
            // Bake neutral contrast into actual pixels. A NavigationLink and the
            // cinematic background must not be able to override a template tint.
            let rendered = needsContrast
                ? image.withTintColor(colorScheme == .dark ? UIColor.white : UIColor.black, renderingMode: .alwaysOriginal)
                : image
            VStack(spacing: 3) {
                Image(uiImage: rendered)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                    .frame(height: maxHeight)
                if let detailCaption {
                    Text(detailCaption)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .frame(height: detailCaptionHeight)
                }
            }
        } else {
            // A successful HTTP/PNG decode can still contain no visible ink.
            fallback()
        }
    }

    private func sampledRGBA(_ image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        let size = 64
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        return sampled ? rgba : nil
    }
}

/// A stable, text-backed wordmark slot for tappable brand surfaces. Its measured
/// size is independent of image loading, aspect ratio, and the fallback state.
struct StudioBrandWordmark: View {
    let brand: StudioBrand
    let title: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        StudioBrandArtwork(brand: brand, maxWidth: width, maxHeight: height) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.82)
                .allowsTightening(true)
        }
        .frame(width: width, height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}

/// Compact credits tile: a brand mark and its readable attribution. Missing or
/// invisible art is a centered name, not a vacant glass capsule. Fixed row
/// height keeps every link tappable and prevents reflow as artwork loads.
struct StudioBrandDetailLabel: View {
    let brand: StudioBrand
    let title: String
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var logoHeight: CGFloat = 28
    @ScaledMetric(relativeTo: .caption2) private var captionHeight: CGFloat = 26

    var body: some View {
        let artworkHeight = min(logoHeight, 48)
        let textHeight = min(captionHeight, 64)
        StudioBrandArtwork(brand: brand, maxWidth: 112, maxHeight: artworkHeight,
                           detailAppearance: true, detailCaption: title, detailCaptionHeight: textHeight) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity)
        .frame(height: max(44, artworkHeight + textHeight + 3))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}

/// A much smaller wordmark adjoining "Другие релизы", with the original name
/// as a visible fallback. No new glass layer on the cinematic details screen.
struct StudioBrandRelatedLabel: View {
    let brand: StudioBrand
    let title: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StudioBrandArtwork(brand: brand, maxWidth: 92, maxHeight: 21, detailAppearance: true) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .lineLimit(2)
                .minimumScaleFactor(0.82)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}
