import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
import CoreFoundation
#endif

enum SnowfallTests {
    static func run(_ check: (Bool, String) -> Void) throws {
        let w = 390.0, h = 844.0
        let count = SnowfallParticleField.count(width: w, height: h)
        check(count == 26 && SnowfallParticleField.maxParticles == 32,
              "Typical phone gets 26 tiny particles; all devices capped at 32")
        check(SnowfallParticleField.count(width: 4096, height: 4096) == 32 &&
              SnowfallParticleField.count(width: Double.infinity, height: h) == 0 &&
              SnowfallParticleField.count(width: 0, height: 0) == 0,
              "Particle budget stays bounded for larger or invalid geometry")
        check(SnowfallPolicy.frameIntervalSeconds == 1.0 / 24.0, "Snow redraw capped at a gentle 24 Hz")
        check(SnowfallParticleField.sample(index: 0, width: w, height: h, time: 1, intensity: 0, dark: true) == nil &&
              SnowfallParticleField.sample(index: -1, width: w, height: h, time: 1, intensity: 1, dark: true) == nil &&
              SnowfallParticleField.sample(index: 0, width: w, height: h, time: .nan, intensity: 1, dark: true) == nil,
              "Zero intensity, invalid index and invalid timestamps produce no particle")

        var seenCrystals = Set<Int>(), seenDust = Set<Int>()
        var frameMaxDrawArea = 0.0
        var adjacentMotionChecks = 0
        var lowerViewportChecks = 0
        for frame in 0..<600 {
            let time = Double(frame) / 24
            var drawArea = 0.0
            for index in 0..<count {
                guard let sample = SnowfallParticleField.sample(index: index, width: w, height: h, time: time, intensity: 1, dark: true) else { continue }
                if sample.kind == .crystal {
                    seenCrystals.insert(index)
                    check(sample.diameter >= 5.2 && sample.diameter <= 7 && sample.opacity <= 0.32,
                          "Rare foreground crystals stay tiny and low contrast")
                } else {
                    seenDust.insert(index)
                    check(sample.diameter >= 2.6 && sample.diameter <= 5 && sample.opacity <= 0.43,
                          "Fine dust stays small and soft")
                }
                check(sample == SnowfallParticleField.sample(index: index, width: w, height: h, time: time, intensity: 1, dark: true),
                      "Particle field is deterministic across redraws")
                drawArea += sample.diameter * sample.diameter
                if sample.y / h >= 0.85 {
                    lowerViewportChecks += 1
                    check(sample.opacity < 0.12, "Lower-screen snow stays whisper faint over controls")
                }
                if let light = SnowfallParticleField.sample(index: index, width: w, height: h, time: time, intensity: 1, dark: false) {
                    check(light.x == sample.x && light.y == sample.y && light.opacity <= sample.opacity,
                          "Theme changes tint/contrast without moving particles")
                }
                if let next = SnowfallParticleField.sample(index: index, width: w, height: h, time: time + 1 / 24, intensity: 1, dark: true),
                   abs(next.y - sample.y) < 30, abs(next.x - sample.x) < 30 {
                    adjacentMotionChecks += 1
                    check(next.y >= sample.y && next.y - sample.y < 1 && abs(next.x - sample.x) < 0.2,
                          "Slow fall and drift advance by less than one point per frame")
                }
            }
            frameMaxDrawArea = max(frameMaxDrawArea, drawArea)
        }
        check(seenCrystals.count == 4 && seenDust.count >= 18, "Mostly soft dust with just four possible crystals on a phone")
        check(frameMaxDrawArea < 600 && adjacentMotionChecks > 100 && lowerViewportChecks > 100,
              "Particle ink draw rectangles total less than 600 square points a frame, with smooth motion and low contrast")
        print("Snowfield bounded sprite area: \(Int(frameMaxDrawArea.rounded())) pt² peak at 390×844, 600 sampled frames")

        let overlay = try String(contentsOfFile: "sloosh/Sources/UI/Shared/SnowfallOverlayView.swift", encoding: .utf8)
        check(overlay.contains("Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: true)") &&
              overlay.contains("context.resolve(Image(decorative: sprites.dust") &&
              overlay.contains("context.resolve(Image(decorative: sprites.crystal") &&
              overlay.contains("SnowfallParticleField.count(") &&
              overlay.contains("particleContext.draw("),
              "Actual overlay uses one asynchronous bounded sprite canvas")
        check(overlay.contains("if let sprites = colorScheme == .dark ? SnowfallSpriteImages.dark : SnowfallSpriteImages.light") &&
              overlay.contains("Rare allocation fallback") && overlay.contains("ShaderLibrary.winterSnowfall("),
              "The old shader is an allocation fallback, not the normal renderer")
        check(overlay.contains("paused: isPaused") && overlay.contains(".allowsHitTesting(false)") &&
              overlay.contains(".accessibilityHidden(true)"),
              "Existing pause and noninteractive accessibility behavior remains")
        let root = try String(contentsOfFile: "sloosh/Sources/UI/Home/ContentView.swift", encoding: .utf8)
        check(!root.contains("SnowfallScrollReaction") && !root.contains("SnowfallMotionSource") &&
              !root.contains("snowfallMotion") && overlay.contains("SnowfallPolicy.shouldRender") &&
              !FileManager.default.fileExists(atPath: "sloosh/Sources/UI/Shared/SnowfallScrollObserver.swift"),
              "All scroll observation, gesture work and root motion state removed")
        let sprites = try String(contentsOfFile: "sloosh/Sources/UI/Shared/SnowfallSpriteImages.swift", encoding: .utf8)
        check(sprites.contains("static let dark = make(") && sprites.contains("static let light = make(") &&
              sprites.contains("static let side = 40"),
              "Only four tiny immutable bitmaps are initialized once, not generated per frame")

        #if canImport(CoreGraphics)
        guard let dark = SnowfallSpriteImages.dark, let light = SnowfallSpriteImages.light else {
            fatalError("Snowfall sprite allocation failed on Apple host")
        }
        check(dark.dust.width == 40 && dark.dust.height == 40 &&
              dark.crystal.width == 40 && light.crystal.height == 40, "Both appearance sprites rasterize to the tiny cache size")
        func alphaStats(_ image: CGImage) -> (center: UInt8, corner: UInt8, nonzero: Int) {
            guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
                  image.bytesPerRow == 160, image.bitsPerPixel == 32 else {
                fatalError("Unexpected sprite bitmap format")
            }
            func alpha(x: Int, y: Int) -> UInt8 { bytes[y * image.bytesPerRow + x * 4 + 3] }
            var count = 0
            for y in 0..<40 {
                for x in 0..<40 where alpha(x: x, y: y) > 8 { count += 1 }
            }
            return (alpha(x: 20, y: 20), alpha(x: 0, y: 0), count)
        }
        let dust = alphaStats(dark.dust)
        let crystal = alphaStats(dark.crystal)
        check(dust.center > 150 && dust.corner == 0 && dust.nonzero < 1200, "Dust is a soft transparent radial sprite")
        check(crystal.center > 120 && crystal.corner == 0 && crystal.nonzero < 950, "Crystal is airy branching ink, not a solid disc")
        #else
        print("Sprite raster verification requires Apple CoreGraphics; field and renderer contracts verified on this host")
        #endif
    }
}
