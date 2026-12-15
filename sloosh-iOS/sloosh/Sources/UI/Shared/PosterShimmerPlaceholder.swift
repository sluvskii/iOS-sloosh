import SwiftUI
import Combine

/// Flagship Gemini-inspired Metal halftone dot-matrix light-wave loading surface for posters.
/// - Single GPU `.colorEffect` pass (no extra CAMetalLayer/offscreen drawables).
/// - Throttled to 30 fps and auto-paused on Reduce Motion, Low Power Mode, or inactive scenes.
/// - Deterministic phase offset per card so grids feel organic without scroll jitter.
public struct PosterShimmerPlaceholder: View {
    public var cornerRadius: CGFloat
    public var seed: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var fallbackPhase: Double = Double.random(in: 0..<(2.0 * Double.pi))

    private static let referenceDate = Date()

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
