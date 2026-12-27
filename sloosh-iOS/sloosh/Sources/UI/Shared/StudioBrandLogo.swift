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
    @Environment(\.colorScheme) private var colorScheme

    init(brand: StudioBrand, maxWidth: CGFloat, maxHeight: CGFloat, @ViewBuilder fallback: @escaping () -> Fallback) {
        self.brand = brand
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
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
            let ink = logoInk(image)
            let needsContrast = (ink == .dark && colorScheme == .dark) || (ink == .light && colorScheme == .light)
            Image(uiImage: image)
                .renderingMode(needsContrast ? .template : .original)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(maxWidth: maxWidth, maxHeight: maxHeight)
        } fallback: {
            fallback()
        }
    }

    private func logoInk(_ image: UIImage) -> StudioLogoContrast.Ink {
        guard let cgImage = image.cgImage else { return .mixed }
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
        guard sampled else { return .mixed }
        return StudioLogoContrast.classify(premultipliedRGBA: rgba)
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

/// Shared link used by the details metadata and its related-releases section.
/// The glass, content shape and hit target stay outside the async image.
struct StudioBrandCapsuleLabel: View {
    let brand: StudioBrand
    let title: String
    @ScaledMetric(relativeTo: .subheadline) private var logoWidth: CGFloat = 124
    @ScaledMetric(relativeTo: .subheadline) private var logoHeight: CGFloat = 32

    var body: some View {
        StudioBrandWordmark(brand: brand, title: title, width: min(logoWidth, 172), height: min(logoHeight, 64))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: Capsule())
    }
}
