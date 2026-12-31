import SwiftUI

/// Lightweight, subtle winter snowfall using a small cached sprite field.
/// Completely non-interactive, battery-aware, and auto-pauses during video playback,
/// Low Power Mode, Reduce Motion, or background scenes.
public struct SnowfallOverlayView: View {
    public var isSuppressedByVideo: Bool
    public var intensity: Double

    @AppStorage(SnowfallPolicy.settingsKey) private var winterSnowEnabled: Bool = SnowfallPolicy.defaultEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var clock = SnowfallClock()
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    public init(isSuppressedByVideo: Bool = false, intensity: Double = 1.0) {
        self.isSuppressedByVideo = isSuppressedByVideo
        self.intensity = intensity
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

                    if let sprites = colorScheme == .dark ? SnowfallSpriteImages.dark : SnowfallSpriteImages.light {
                        let time = clock.time(at: timeline.date)
                        let isDark = colorScheme == .dark
                        // One noninteractive asynchronous canvas. Resolve the
                        // two cached images once per frame; at most 32 tiny
                        // rectangles are drawn. No root layout or gesture work.
                        Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: true) { context, size in
                            let dust = context.resolve(Image(decorative: sprites.dust, scale: 1))
                            let crystal = context.resolve(Image(decorative: sprites.crystal, scale: 1))
                            let width = Double(size.width), height = Double(size.height)
                            let count = SnowfallParticleField.count(width: width, height: height)
                            for index in 0..<count {
                                guard let sample = SnowfallParticleField.sample(
                                    index: index, width: width, height: height, time: time,
                                    intensity: Double(clampedIntensity), dark: isDark
                                ) else { continue }
                                let radius = sample.diameter * 0.5
                                let rect = CGRect(x: sample.x - radius, y: sample.y - radius,
                                                  width: sample.diameter, height: sample.diameter)
                                var particleContext = context
                                particleContext.opacity = sample.opacity
                                particleContext.draw(sample.kind == .crystal ? crystal : dust, in: rect)
                            }
                        }
                    } else {
                        // Rare allocation fallback: use the known, earlier
                        // 2855 soft-dust shader rather than a blank overlay.
                        Rectangle()
                            .fill(Color.black.opacity(0.001))
                            .visualEffect { content, proxy in
                                content.colorEffect(
                                    ShaderLibrary.winterSnowfall(
                                        .float(elapsed),
                                        .float2(proxy.size),
                                        .float(darkFlag),
                                        .float(clampedIntensity)
                                    )
                                )
                            }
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
