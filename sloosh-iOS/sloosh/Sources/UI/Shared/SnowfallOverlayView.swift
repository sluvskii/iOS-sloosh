import SwiftUI

/// Subtle, cinema-grade Metal-shaded winter snowfall overlay.
/// Completely non-interactive, battery-aware, and auto-pauses during video playback,
/// Low Power Mode, Reduce Motion, or background scenes.
public struct SnowfallOverlayView: View {
    public var isSuppressedByVideo: Bool
    public var intensity: Double
    private let scrollMotion: SnowfallMotionSource?

    @AppStorage(SnowfallPolicy.settingsKey) private var winterSnowEnabled: Bool = SnowfallPolicy.defaultEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var clock = SnowfallClock()
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    public init(isSuppressedByVideo: Bool = false, intensity: Double = 1.0) {
        self.isSuppressedByVideo = isSuppressedByVideo
        self.intensity = intensity
        self.scrollMotion = nil
    }

    init(isSuppressedByVideo: Bool, intensity: Double = 1.0, scrollMotion: SnowfallMotionSource) {
        self.isSuppressedByVideo = isSuppressedByVideo
        self.intensity = intensity
        self.scrollMotion = scrollMotion
    }

    private var shouldRender: Bool {
        SnowfallPolicy.shouldRender(
            isEnabled: winterSnowEnabled,
            reduceMotion: reduceMotion,
            isSuppressedByVideo: isSuppressedByVideo
        )
    }

    private var isPaused: Bool {
        SnowfallPolicy.isAnimationPaused(
            isEnabled: winterSnowEnabled,
            reduceMotion: reduceMotion,
            isSceneActive: scenePhase == .active,
            isLowPowerMode: lowPowerMode,
            isSuppressedByVideo: isSuppressedByVideo
        )
    }

    public var body: some View {
        Group {
            if shouldRender {
                TimelineView(.animation(minimumInterval: SnowfallPolicy.frameIntervalSeconds, paused: isPaused)) { timeline in
                    let elapsed = Float(clock.time(at: timeline.date))
                    let darkFlag: Float = colorScheme == .dark ? 1.0 : 0.0
                    let clampedIntensity = Float(min(1.0, max(0.0, intensity)))
                    let parallax = isPaused ? CGPoint.zero : (scrollMotion?.displacement() ?? .zero)

                    Rectangle()
                        .fill(Color.black.opacity(0.001))
                        .visualEffect { content, proxy in
                            content.colorEffect(
                                ShaderLibrary.winterSnowfall(
                                    .float(elapsed),
                                    .float2(proxy.size),
                                    .float(darkFlag),
                                    .float(clampedIntensity),
                                    .float2(parallax)
                                )
                            )
                        }
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.45), value: shouldRender)
        .onAppear {
            clock.setRunning(!isPaused, at: Date())
        }
        .onChange(of: isPaused) { _, paused in
            clock.setRunning(!paused, at: Date())
        }
        .onDisappear {
            clock.setRunning(false, at: Date())
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
