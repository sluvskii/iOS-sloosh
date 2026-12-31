#if canImport(CoreGraphics)
import Foundation
import CoreGraphics
import CoreFoundation

/// Four tiny immutable raster images total (two shapes x two appearances).
/// Swift's static storage initializes each set once, independently of the
/// animation timeline. No sprite generation or full-size filters per frame.
struct SnowfallSpriteImages: @unchecked Sendable {
    let dust: CGImage
    let crystal: CGImage

    static let dark = make(red: 0.96, green: 0.98, blue: 1)
    static let light = make(red: 0.44, green: 0.55, blue: 0.70)
    static let side = 40

    private static func make(red: CGFloat, green: CGFloat, blue: CGFloat) -> SnowfallSpriteImages? {
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        func bitmap() -> CGContext? {
            CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: space, bitmapInfo: bitmapInfo)
        }

        guard let dust = bitmap(), let crystal = bitmap() else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side))
        dust.clear(canvas)
        crystal.clear(canvas)

        let center = CGPoint(x: 20, y: 20)
        // The small distant flecks are soft luminous powder, not hard gray
        // circles. Render this radial gradient only during sprite creation.
        let stops = [0.0, 0.36, 0.72, 1.0] as [CGFloat]
        let alphas: [CGFloat] = [0.92, 0.62, 0.11, 0.0]
        let colors = alphas.map { alpha in
            CGColor(red: red, green: green, blue: blue, alpha: alpha)
        }
        guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops) else { return nil }
        dust.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                endCenter: center, endRadius: 18.5, options: [])

        // An airy single-fork six-point crystal. It is intentionally much
        // smaller and dimmer than the previous dense, rigid foreground.
        crystal.setAllowsAntialiasing(true)
        crystal.setShouldAntialias(true)
        crystal.setLineCap(.round)
        crystal.setLineJoin(.round)
        crystal.setStrokeColor(red: red, green: green, blue: blue, alpha: 0.87)
        crystal.setLineWidth(2.4)
        let path = CGMutablePath()
        let radius: CGFloat = 17
        for arm in 0..<6 {
            let angle = Double(arm) * .pi / 3
            let dx = CGFloat(sin(angle)), dy = CGFloat(cos(angle))
            let px = dy, py = -dx
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + dx * radius, y: center.y + dy * radius))
            for sign in [CGFloat(-1), CGFloat(1)] {
                path.move(to: CGPoint(x: center.x + dx * radius * 0.47,
                                      y: center.y + dy * radius * 0.47))
                path.addLine(to: CGPoint(x: center.x + dx * radius * 0.73 + px * radius * 0.27 * sign,
                                         y: center.y + dy * radius * 0.73 + py * radius * 0.27 * sign))
            }
        }
        crystal.addPath(path)
        crystal.strokePath()

        guard let dustImage = dust.makeImage(), let crystalImage = crystal.makeImage() else { return nil }
        return SnowfallSpriteImages(dust: dustImage, crystal: crystalImage)
    }
}
#endif
