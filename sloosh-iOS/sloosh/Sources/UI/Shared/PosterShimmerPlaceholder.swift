import SwiftUI
import Combine

/// Controls how asynchronously loaded images materialize over their placeholder.
public enum ImageRevealStyle: Equatable, Sendable {
    /// Smooth GPU opacity crossfade + subtle scale settle (logos, avatars, icons).
    case fade
    /// Gemini-inspired squircle vignette bloom + 45-degree halftone crystallization into full-bleed artwork.
    case vignetteMaterialize(cornerRadius: CGFloat = 12)
}

/// Flagship Gemini-inspired Metal halftone dot-matrix light-wave loading surface for posters.
/// - Single GPU `.colorEffect` pass (no extra CAMetalLayer/offscreen drawables).
/// - Throttled to 45 fps and auto-paused on Reduce Motion, Low Power Mode, or inactive scenes.
/// - Exact full card footprint with velvety perimeter vignette matching real poster dimensions 1:1.
public struct PosterShimmerPlaceholder: View {
    public var cornerRadius: CGFloat
    public var seed: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var fallbackPhase: Double = Double.random(in: 0..<(2.0 * Double.pi))

    static let referenceDate = Date()

    public init(cornerRadius: CGFloat = 12, seed: String? = nil) {
        self.cornerRadius = cornerRadius
        self.seed = seed
    }

    private var isPaused: Bool {
        PosterPlaceholderPolicy.isAnimationPaused(
            reduceMotion: reduceMotion,
            isSceneActive: scenePhase == .active,
            isLowPowerMode: lowPowerMode
        )
    }

    private var phase: Float {
        if let seed, !seed.isEmpty {
            return Float(PosterPlaceholderPolicy.phaseOffset(forSeed: seed))
        }
        return Float(fallbackPhase)
    }

    public var body: some View {
        let darkFlag: Float = colorScheme == .dark ? 1.0 : 0.0
        let cardPhase = phase
        let shaderCornerRadius = Float(max(0, cornerRadius))

        TimelineView(.animation(minimumInterval: PosterPlaceholderPolicy.frameIntervalSeconds, paused: isPaused)) { timeline in
            let elapsed: Float = isPaused
                ? Float(PosterPlaceholderPolicy.staticRestingTime)
                : Float(timeline.date.timeIntervalSince(Self.referenceDate))

            Group {
                if cornerRadius > 0 {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white)
                } else {
                    Rectangle()
                        .fill(Color.white)
                }
            }
            .visualEffect { content, proxy in
                content.colorEffect(
                    ShaderLibrary.posterHalftoneWave(
                        .float(elapsed),
                        .float2(proxy.size),
                        .float(darkFlag),
                        .float(cardPhase),
                        .float(shaderCornerRadius)
                    )
                )
            }
        }
        .onReceive(NetworkMonitor.shared.$isLowPowerMode.dropFirst().removeDuplicates()) { isLowPower in
            lowPowerMode = isLowPower
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Identical Gemini 2D halftone dot-wave modifier masked to any text skeleton pill or UI shape.
/// Shares `PosterShimmerPlaceholder.referenceDate` and `seed` phase; passing `yOffset: 0.86`
/// lets caption bars below a poster card continue the exact same luminous wave seamlessly.
struct PosterCaptionShimmerModifier: ViewModifier {
    var seed: String?
    var yOffset: Float = 0.0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var fallbackPhase: Double = Double.random(in: 0..<(2.0 * Double.pi))

    private var isPaused: Bool {
        PosterPlaceholderPolicy.isAnimationPaused(
            reduceMotion: reduceMotion,
            isSceneActive: scenePhase == .active,
            isLowPowerMode: lowPowerMode
        )
    }

    private var phase: Float {
        if let seed, !seed.isEmpty {
            return Float(PosterPlaceholderPolicy.phaseOffset(forSeed: seed))
        }
        return Float(fallbackPhase)
    }

    func body(content: Content) -> some View {
        let darkFlag: Float = colorScheme == .dark ? 1.0 : 0.0
        let cardPhase = phase
        let offset = yOffset

        TimelineView(.animation(minimumInterval: PosterPlaceholderPolicy.frameIntervalSeconds, paused: isPaused)) { timeline in
            let elapsed: Float = isPaused
                ? Float(PosterPlaceholderPolicy.staticRestingTime)
                : Float(timeline.date.timeIntervalSince(PosterShimmerPlaceholder.referenceDate))

            content.visualEffect { inner, proxy in
                inner.colorEffect(
                    ShaderLibrary.posterCaptionWave(
                        .float(elapsed),
                        .float2(proxy.size),
                        .float(darkFlag),
                        .float(cardPhase),
                        .float(offset)
                    )
                )
            }
        }
        .onReceive(NetworkMonitor.shared.$isLowPowerMode.dropFirst().removeDuplicates()) { isLowPower in
            lowPowerMode = isLowPower
        }
    }
}

public extension View {
    func posterCaptionShimmer(seed: String? = nil, yOffset: Float = 0.0) -> some View {
        self.modifier(PosterCaptionShimmerModifier(seed: seed, yOffset: yOffset))
    }
}

/// Animatable single-pass Metal reveal: expands a soft squircle vignette + 45-degree halftone
/// crystallization frontier from the heart of the card outward into crisp full-bleed artwork,
/// then detaches cleanly (`isActive == false`) for zero steady-state GPU cost.
struct PosterVignetteRevealModifier: ViewModifier, Animatable {
    var progress: Double
    var cornerRadius: CGFloat
    var isActive: Bool

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let clamped = Float(min(1.0, max(0.0, progress)))
        let radius = Float(max(0.0, cornerRadius))
        let active = isActive
        content.visualEffect { inner, proxy in
            inner.colorEffect(
                ShaderLibrary.posterVignetteReveal(
                    .float(clamped),
                    .float2(proxy.size),
                    .float(radius)
                ),
                isEnabled: active
            )
        }
    }
}

/// Keeps the halftone placeholder vivid behind the blooming vignette iris until the poster
/// reaches the outer perimeter, then softly dissolves the placeholder away with zero dark dip.
struct PosterPlaceholderExitModifier: ViewModifier, Animatable {
    var revealProgress: Double
    var isVignetteMode: Bool

    var animatableData: Double {
        get { revealProgress }
        set { revealProgress = newValue }
    }

    func body(content: Content) -> some View {
        let opacity: Double
        if isVignetteMode {
            let t = min(1.0, max(0.0, (revealProgress - 0.52) / 0.42))
            let smooth = t * t * (3.0 - 2.0 * t)
            opacity = 1.0 - smooth
        } else {
            opacity = 1.0 - min(1.0, max(0.0, revealProgress))
        }
        return content.opacity(opacity)
    }
}
