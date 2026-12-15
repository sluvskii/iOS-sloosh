import SwiftUI
import Combine

/// Gentle pearlescent text sheen for readable fallback titles while an image logo loads
/// (keeps foreground text bright and legible instead of replacing it with a skeleton surface).
struct TextShimmerModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var isPaused: Bool {
        PosterPlaceholderPolicy.isAnimationPaused(
            reduceMotion: reduceMotion,
            isSceneActive: scenePhase == .active,
            isLowPowerMode: lowPowerMode
        )
    }

    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: PosterPlaceholderPolicy.frameIntervalSeconds, paused: isPaused)) { timeline in
            let elapsed = isPaused
                ? PosterPlaceholderPolicy.staticRestingTime
                : timeline.date.timeIntervalSince(PosterShimmerPlaceholder.referenceDate)
            content.visualEffect { content, proxy in
                content.colorEffect(
                    ShaderLibrary.shimmerEffect(
                        .float(elapsed),
                        .float2(proxy.size)
                    )
                )
            }
        }
        .onReceive(NetworkMonitor.shared.$isLowPowerMode.dropFirst().removeDuplicates()) { isLowPower in
            lowPowerMode = isLowPower
        }
    }
}

extension View {
    /// Unified Gemini halftone dot-wave shimmer for all skeleton shapes & placeholders app-wide.
    func shimmer() -> some View {
        self.modifier(PosterCaptionShimmerModifier(seed: "sloosh_skeleton", yOffset: 0.0))
    }

    /// Subtle pearlescent sheen for readable loading text (e.g. fallback title while logo loads).
    func textShimmer() -> some View {
        self.modifier(TextShimmerModifier())
    }
}
