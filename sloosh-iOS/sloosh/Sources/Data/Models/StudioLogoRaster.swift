import Foundation
import CoreGraphics

/// A brand logo is pixels, not a SwiftUI template/symbol. This keeps glass,
/// NavigationLink tint and compositing from changing the logo's actual ink.
/// The same renderer is used by search, details, picker and catalog toolbar.
enum StudioLogoRaster {
    enum Treatment: Equatable { case original, neutralTint, neutralAccentTint }
    struct Prepared {
        let image: CGImage
        let treatment: Treatment
    }

    private static let rgbaInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    private static var colorSpace: CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    static func prepare(_ image: CGImage, darkBackground: Bool) -> Prepared? {
        guard let sample = pixels(image, width: 64, height: 64),
              let ink = StudioLogoContrast.detailInk(premultipliedRGBA: sample) else {
            return nil // Decodable is not the same as visible.
        }
        let needsTint = (ink == .dark && darkBackground) || (ink == .light && !darkBackground)
        if needsTint {
            guard let tinted = tinted(image, darkBackground: darkBackground, neutralLayerOnly: false) else { return nil }
            return Prepared(image: tinted, treatment: .neutralTint)
        }

        if ink == .mixed {
            let transparent = stride(from: 3, to: sample.count, by: 4).filter { sample[$0] < 16 }.count
            let hasAlpha = transparent >= max(1, sample.count / 4 / 64)

            // Only substantial opposing neutral ink (e.g. black lettering
            // next to a colored platform wordmark) is eligible; the colored
            // pixels, minor decorative accents, and opaque plates are not.
            if hasAlpha, hasDominantNeutralLayer(sample, darkBackground: darkBackground),
               let adapted = tinted(image, darkBackground: darkBackground, neutralLayerOnly: true) {
                return Prepared(image: adapted, treatment: .neutralAccentTint)
            }

            // Keep a discernible brand color unchanged; if the mark is
            // effectively invisible, show the readable wordmark instead.
            if lowContrastFraction(sample, darkBackground: darkBackground, threshold: 2.4) >= 0.6 {
                guard hasAlpha else { return nil }
                if lowContrastFraction(sample, darkBackground: darkBackground, threshold: 1.55) >= 0.85 {
                    return nil
                }
            }
        }
        return Prepared(image: image, treatment: .original)
    }

    private static func tinted(_ image: CGImage, darkBackground: Bool, neutralLayerOnly: Bool) -> CGImage? {
        guard var rgba = pixels(image, width: image.width, height: image.height) else { return nil }
        for i in stride(from: 0, to: rgba.count, by: 4) {
            if neutralLayerOnly && !matchingNeutral(rgba, at: i, darkBackground: darkBackground) { continue }
            let value: UInt8 = darkBackground ? rgba[i + 3] : 0
            rgba[i] = value
            rgba[i + 1] = value
            rgba[i + 2] = value
        }
        return makeImage(rgba, width: image.width, height: image.height)
    }

    private static func rgb(_ rgba: [UInt8], at i: Int) -> (low: Int, high: Int)? {
        let alpha = Int(rgba[i + 3])
        guard alpha > 0 else { return nil }
        let r = min(255, Int(rgba[i]) * 255 / alpha)
        let g = min(255, Int(rgba[i + 1]) * 255 / alpha)
        let b = min(255, Int(rgba[i + 2]) * 255 / alpha)
        return (min(r, min(g, b)), max(r, max(g, b)))
    }

    private static func matchingNeutral(_ rgba: [UInt8], at i: Int, darkBackground: Bool) -> Bool {
        guard let range = rgb(rgba, at: i), range.high - range.low <= 12 else { return false }
        return darkBackground ? range.high <= 65 : range.low >= 190
    }

    /// The neutral layer must occupy at least 35% of meaningful ink and be
    /// the majority of the low-contrast ink. Mixed black/white marks with a
    /// significant opposite ink are excluded to avoid destroying their shape.
    static func hasDominantNeutralLayer(_ rgba: [UInt8], darkBackground: Bool) -> Bool {
        guard rgba.count.isMultiple(of: 4) else { return false }
        var total = 0
        var matching = 0
        var opposite = 0
        var colored = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            guard rgba[i + 3] >= 128, let range = rgb(rgba, at: i) else { continue }
            total += 1
            if range.high - range.low > 12 { colored += 1 }
            else if matchingNeutral(rgba, at: i, darkBackground: darkBackground) { matching += 1 }
            else if matchingNeutral(rgba, at: i, darkBackground: !darkBackground) { opposite += 1 }
        }
        guard total > 0, colored > 0, matching * 100 >= total * 35, opposite * 10 < total else {
            return false
        }
        let matchingFraction = Double(matching) / Double(total)
        let lowFraction = lowContrastFraction(rgba, darkBackground: darkBackground, threshold: 2.4)
        return lowFraction > 0 && matchingFraction > lowFraction / 2
    }

    static func pixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                          bitmapInfo: rgbaInfo.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return sampled ? rgba : nil
    }

    static func makeImage(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4,
              let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: rgbaInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Judge actual color contrast, not grayscale intensity (Netflix red, for
    /// example, is visible against dark glass despite a low raw median).
    static func lowContrastFraction(_ rgba: [UInt8], darkBackground: Bool, threshold: Double) -> Double {
        guard rgba.count.isMultiple(of: 4) else { return 0 }
        let background = darkBackground ? 32.0 / 255.0 : 242.0 / 255.0
        let backgroundLuminance = linear(background)
        var total = 0
        var low = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let alpha = Double(rgba[i + 3]) / 255
            guard alpha >= 0.5 else { continue }
            // Premultiplied source composited onto the assumed neutral glass.
            let r = min(1, Double(rgba[i]) / 255 + background * (1 - alpha))
            let g = min(1, Double(rgba[i + 1]) / 255 + background * (1 - alpha))
            let b = min(1, Double(rgba[i + 2]) / 255 + background * (1 - alpha))
            let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            let ratio = (max(luminance, backgroundLuminance) + 0.05)
                / (min(luminance, backgroundLuminance) + 0.05)
            total += 1
            if ratio < threshold { low += 1 }
        }
        return total > 0 ? Double(low) / Double(total) : 0
    }

    private static func linear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

}
