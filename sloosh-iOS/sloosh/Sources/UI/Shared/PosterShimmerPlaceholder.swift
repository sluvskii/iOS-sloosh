import SwiftUI
import Combine

/// Controls how asynchronously loaded images materialize over their placeholder.
public enum ImageRevealStyle: Equatable, Sendable {
    /// Smooth GPU opacity crossfade + subtle scale settle (logos, avatars, icons).
    case fade
    /// Gemini-inspired squircle vignette bloom + halftone crystallization into full-bleed artwork.
    case vignetteMaterialize(cornerRadius: CGFloat = 12)
}

// A screen with many skeleton shapes shares one timeline and power-mode subscription.
private struct PosterWaveTime: EnvironmentKey {
    static let defaultValue: Float? = nil
}

private extension EnvironmentValues {
    var posterWaveTime: Float? {
        get { self[PosterWaveTime.self] }
        set { self[PosterWaveTime.self] = newValue }
    }
}

private struct PosterWaveClock<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    let content: (Float) -> Content

    var body: some View {
        let paused = PosterPlaceholderPolicy.isAnimationPaused(
            reduceMotion: reduceMotion, isSceneActive: scenePhase == .active, isLowPowerMode: lowPowerMode
        )
        TimelineView(.animation(minimumInterval: PosterPlaceholderPolicy.frameIntervalSeconds, paused: paused)) { timeline in
            let time = paused ? PosterPlaceholderPolicy.staticRestingTime
                : timeline.date.timeIntervalSince(PosterShimmerPlaceholder.referenceDate)
            content(Float(time))
        }
        .onReceive(NetworkMonitor.shared.$isLowPowerMode.removeDuplicates()) { lowPowerMode = $0 }
    }
}

extension View {
    func posterWaveGroup() -> some View {
        PosterWaveClock { time in self.environment(\.posterWaveTime, time) }
    }
}

/// Each shape has its own bounds and phase. An infinite radius denotes a capsule or circle.
public struct PosterShimmerPlaceholder: View {
    public var cornerRadius: CGFloat
    public var seed: String?
    private let surfaceStyle: PosterWaveSurface
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    static let referenceDate = Date()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.posterWaveTime) private var sharedTime
    @State private var fallbackPhase = Float.random(in: 0..<(2 * Float.pi))

    public init(cornerRadius: CGFloat = 12, seed: String? = nil, surface: PosterWaveSurface = .standard) {
        self.surfaceStyle = surface
        self.cornerRadius = cornerRadius
        self.seed = seed
    }

    public var body: some View {
        Group {
            if let sharedTime {
                surface(time: sharedTime)
            } else {
                PosterWaveClock { time in surface(time: time) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func surface(time: Float) -> some View {
        let dark: Float = colorScheme == .dark ? 1 : 0
        let fill = surfaceStyle.baseOpacity(dark: colorScheme == .dark, reduceTransparency: reduceTransparency)
        let phase = seed.map { Float(PosterPlaceholderPolicy.phaseOffset(forSeed: $0)) } ?? fallbackPhase
        let radius = cornerRadius.isFinite ? Float(max(0, cornerRadius)) : Float.greatestFiniteMagnitude
        // Metal clamps the radius to half the short edge and feathers the silhouette.
        return Rectangle().fill(.white).visualEffect { content, proxy in
            content.colorEffect(ShaderLibrary.posterHalftoneWave(
                .float(time), .float2(proxy.size), .float(dark), .float(phase), .float(radius),
                .float(fill)
            ))
        }
    }
}

/// Preserve white caption contrast without painting a hard card under the wave.
struct PosterLoadingCaptionShade: View {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .light {
            let radius = Float(cornerRadius)
            LinearGradient(colors: [.clear, .black.opacity(0.76)], startPoint: .center, endPoint: .bottom)
                .visualEffect { content, proxy in
                    content.colorEffect(ShaderLibrary.posterCaptionFade(.float2(proxy.size), .float(radius)))
                }
                .allowsHitTesting(false)
        }
    }
}

/// Animatable single-pass Metal reveal: expands a soft squircle vignette + halftone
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
