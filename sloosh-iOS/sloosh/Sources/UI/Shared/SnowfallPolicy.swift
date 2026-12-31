import Foundation

// MARK: - Winter Snowfall Policy (Pure Foundation, CI-Testable)

public enum SnowfallPolicy {
    public static let settingsKey = "winterSnowEnabled"
    public static let defaultEnabled = true
    public static let frameIntervalSeconds: TimeInterval = 1.0 / 24.0

    /// Returns whether the snowfall overlay should be visible at all.
    /// Automatically hides during fullscreen video playback, on the Clips video feed,
    /// when disabled in Settings, or when Reduce Motion is active.
    public static func shouldRender(
        isEnabled: Bool,
        reduceMotion: Bool,
        isSuppressedByVideo: Bool
    ) -> Bool {
        isEnabled && !reduceMotion && !isSuppressedByVideo
    }

    /// Returns whether the Metal shader timeline should pause redrawing.
    /// Pauses cleanly on inactive scenes, Low Power Mode, Reduce Motion, or video playback.
    public static func isAnimationPaused(
        isEnabled: Bool,
        reduceMotion: Bool,
        isSceneActive: Bool,
        isLowPowerMode: Bool,
        isSuppressedByVideo: Bool
    ) -> Bool {
        !isEnabled || reduceMotion || !isSceneActive || isLowPowerMode || isSuppressedByVideo
    }
}

/// Monotonic animation clock that freezes cleanly when paused and resumes without catch-up jumps.
public struct SnowfallClock: Equatable, Sendable {
    private var accumulated: TimeInterval = 0
    private var runningSince: Date?

    public init() {}

    public func time(at date: Date) -> TimeInterval {
        accumulated + (runningSince.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    public mutating func setRunning(_ running: Bool, at date: Date) {
        if running {
            if runningSince == nil {
                runningSince = date
            }
        } else if runningSince != nil {
            accumulated = time(at: date)
            runningSince = nil
        }
    }
}

/// A tiny deterministic particle field. The only per-frame work is bounded
/// point math and small bitmap draws; there is no per-screen-pixel simulation.
struct SnowfallParticleField {
    static let maxParticles = 32
    static let maxDiameter: Double = 7.0

    enum Kind: Equatable, Sendable { case dust, crystal }

    struct Sample: Equatable, Sendable {
        let x: Double
        let y: Double
        let diameter: Double
        let opacity: Double
        let kind: Kind
    }

    private struct Seed: Sendable {
        let x: Double
        let y: Double
        let speed: Double
        let drift: Double
        let phase: Double
        let diameter: Double
        let opacity: Double
        let kind: Kind
    }

    // Created once, not once per frame. Only one in seven particles is a
    // delicate crystal; the rest retain the original atmosphere of fine snow.
    private static let seeds: [Seed] = (0..<maxParticles).map { index in
        var state = UInt64(index + 1) &* 0x9E3779B97F4A7C15
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 40) & 0xFFFFFF) / 16777216.0
        }

        let kind: Kind = index % 7 == 0 ? .crystal : .dust
        let x = next(), y = next(), speed = next(), drift = next(), phase = next()
        let scale = next(), brightness = next()
        // Spread the few crystals across the initial vertical field rather
        // than clumping all of them near one label or poster.
        let verticalPosition = kind == .crystal ? (Double(index / 7) + 0.25 + y * 0.5) / 5.0 : y
        return Seed(
            x: x,
            y: verticalPosition,
            speed: kind == .crystal ? 16 + speed * 7 : 9 + speed * 14,
            drift: 0.6 + drift * 2.4,
            phase: phase * 2 * .pi,
            diameter: kind == .crystal ? 5.2 + scale * 1.8 : 2.6 + scale * 2.4,
            opacity: kind == .crystal ? 0.20 + brightness * 0.12 : 0.19 + brightness * 0.24,
            kind: kind
        )
    }

    static func count(width: Double, height: Double) -> Int {
        guard width.isFinite, height.isFinite, width > 1, height > 1 else { return 0 }
        // ~26 particles in a typical 390 x 844 portrait, no more than 32
        // on larger devices. Tiny windows receive fewer particles.
        let area = min(width, 10_000) * min(height, 10_000)
        return Int(min(Double(maxParticles), max(1, area / 12_500)))
    }

    static func sample(index: Int, width: Double, height: Double,
                       time: TimeInterval, intensity: Double, dark: Bool) -> Sample? {
        guard index >= 0, index < seeds.count, width.isFinite, height.isFinite,
              width > 1, height > 1, time.isFinite, intensity.isFinite, intensity > 0 else { return nil }

        let seed = seeds[index]
        let margin = 12.0
        let horizontalSpan = width + margin * 2
        let verticalSpan = height + margin * 2
        let xUnit = seed.x + time * seed.drift / horizontalSpan
        let yUnit = seed.y + time * seed.speed / verticalSpan
        // The slow drift and fall wrap outside the viewport. No visible
        // pop, jitter, per-particle timer, clock restart or random generation.
        let x = (xUnit - floor(xUnit)) * horizontalSpan - margin
            + sin(time * 0.30 + seed.phase) * 2.5
        let y = (yUnit - floor(yUnit)) * verticalSpan - margin

        let radius = seed.diameter * 0.5
        guard x > -radius, x < width + radius, y > -radius, y < height + radius else { return nil }
        let top = min(1.0, max(0.0, y / 30))
        let lower = min(1.0, max(0.0, (y / height - 0.34) / 0.66))
        let fade = 1.0 - 0.84 * lower * lower * (3 - 2 * lower)
        let appearance = dark ? 1.0 : 0.84
        let opacity = seed.opacity * top * fade * appearance * min(1, intensity)
        guard opacity > 0.012 else { return nil }
        return Sample(x: x, y: y, diameter: seed.diameter, opacity: opacity, kind: seed.kind)
    }
}
