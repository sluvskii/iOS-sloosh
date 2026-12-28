import SwiftUI
import Combine

/// Clock and transition state of an individual *pressed* wordmark. There is
/// no repeating animation in the idle state, and re-pressing during release
/// continues from its current intensity instead of flashing or jumping.
struct WordmarkPressMotion: Equatable {
    static let frameInterval = 1.0 / 30.0
    static let attackDuration = 0.085
    static let releaseDuration = 0.18

    enum Phase: Equatable {
        case idle
        case held(start: TimeInterval, offset: TimeInterval, initial: Double)
        case releasing(start: TimeInterval, time: TimeInterval, initial: Double)
    }

    struct Sample: Equatable {
        let elapsed: TimeInterval
        let amount: Double
        var scaleX: CGFloat { CGFloat(1 - 0.027 * amount) }
        var scaleY: CGFloat { CGFloat(1 - 0.043 * amount) }

        static let idle = Sample(elapsed: 0, amount: 0)
    }

    private(set) var phase: Phase = .idle

    var needsTimeline: Bool { phase != .idle }

    var releaseDeadline: TimeInterval? {
        guard case .releasing(let start, _, _) = phase else { return nil }
        return start + Self.releaseDuration
    }

    static func allowsMotion(reduceMotion: Bool, increasedContrast: Bool,
                             reduceTransparency: Bool, accessibilityType: Bool,
                             lowPower: Bool) -> Bool {
        !reduceMotion && !increasedContrast && !reduceTransparency && !accessibilityType && !lowPower
    }

    func sample(at now: TimeInterval) -> Sample {
        guard now.isFinite else { return .idle }
        switch phase {
        case .idle:
            return .idle
        case .held(let start, let offset, let initial):
            let dt = max(0, now - start)
            let progress = min(1, dt / Self.attackDuration)
            let ease = 1 - pow(1 - progress, 3)
            return Sample(elapsed: offset + dt, amount: initial + (1 - initial) * ease)
        case .releasing(let start, let time, let initial):
            let progress = min(1, max(0, now - start) / Self.releaseDuration)
            if progress >= 1 { return .idle }
            // Freeze the moving crest at release and fade the same pixels back
            // to their original color; the ink scale restores continuously.
            let ease = progress * progress * (3 - 2 * progress)
            return Sample(elapsed: time, amount: initial * (1 - ease))
        }
    }

    mutating func setPressed(_ pressed: Bool, at now: TimeInterval) {
        guard now.isFinite else { reset(); return }
        if pressed {
            if case .held = phase { return }
            let previous = sample(at: now)
            phase = .held(start: now, offset: previous.elapsed, initial: previous.amount)
        } else {
            guard case .held = phase else { return }
            let previous = sample(at: now)
            phase = previous.amount > 0.001
                ? .releasing(start: now, time: previous.elapsed, initial: previous.amount)
                : .idle
        }
    }

    mutating func finishRelease(deadline: TimeInterval) {
        // A cancelled release task cannot stop a newer press.
        if releaseDeadline == deadline { reset() }
    }

    mutating func reset() { phase = .idle }
}

/// nil means a passive wordmark, not an idle button. Passive titles never
/// create a press clock or shader wrapper.
private struct WordmarkPressStateKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

/// Render fixtures can request reduced motion without writing SwiftUI's
/// read-only system accessibility key. This only adds a motion constraint;
/// even an explicit false can never override the user's system preference.
private struct WordmarkPressReducedMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    var wordmarkPressState: Bool? {
        get { self[WordmarkPressStateKey.self] }
        set { self[WordmarkPressStateKey.self] = newValue }
    }

    var wordmarkPressReducedMotionOverride: Bool? {
        get { self[WordmarkPressReducedMotionOverrideKey.self] }
        set { self[WordmarkPressReducedMotionOverrideKey.self] = newValue }
    }
}

/// Keep native Button/NavigationLink touch arbitration. Only the wordmark
/// renderer consumes isPressed; neither the surrounding tap area nor other
/// row content is transformed. No separate gesture can steal a scroll or tap.
struct WordmarkPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.wordmarkPressState, configuration.isPressed)
    }
}

extension ButtonStyle where Self == WordmarkPressStyle {
    static var wordmarkPress: WordmarkPressStyle { WordmarkPressStyle() }
}

extension View {
    /// Apply to the actual transparent wordmark, before the outer hit envelope.
    /// Loading brand titles keep their existing separate wave unchanged.
    func wordmarkPressInk(enabled: Bool = true) -> some View {
        modifier(WordmarkPressInkModifier(isEnabledForArtwork: enabled))
    }
}

private struct WordmarkPressInkModifier: ViewModifier {
    let isEnabledForArtwork: Bool
    @Environment(\.wordmarkPressState) private var pressed

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabledForArtwork, let pressed {
            WordmarkPressInkSurface(content: content, pressed: pressed)
        } else {
            content
        }
    }
}

private struct WordmarkPressInkSurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.wordmarkPressReducedMotionOverride) private var reducedMotionOverride
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var controlEnabled
    @State private var visible = false
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var motion = WordmarkPressMotion()

    private var allowsMotion: Bool {
        WordmarkPressMotion.allowsMotion(reduceMotion: reduceMotion || (reducedMotionOverride == true),
                                        increasedContrast: contrast == .increased,
                                        reduceTransparency: reduceTransparency, accessibilityType: dynamicTypeSize.isAccessibilitySize,
                                        lowPower: lowPowerMode)
    }

    private var activeControl: Bool { controlEnabled && scenePhase == .active }
    private var canAnimate: Bool { visible && allowsMotion && activeControl }
    private var animatedPress: Bool { canAnimate && pressed }
    private var shouldTick: Bool { canAnimate && motion.needsTimeline }
    private var staticPress: Bool { activeControl && pressed && !allowsMotion }

    var body: some View {
        TimelineView(.animation(minimumInterval: WordmarkPressMotion.frameInterval, paused: !shouldTick)) { timeline in
            let sample = shouldTick ? motion.sample(at: timeline.date.timeIntervalSinceReferenceDate) : .idle
            let amount = Float(sample.amount)
            let time = Float(sample.elapsed)
            content
                .visualEffect { ink, proxy in
                    ink.colorEffect(
                        ShaderLibrary.wordmarkPressWave(.float2(proxy.size), .float(time), .float(amount)),
                        isEnabled: amount > 0.001
                    )
                }
                .scaleEffect(x: sample.scaleX, y: sample.scaleY, anchor: .center)
                // No sweep, scale, or animated flash with accessibility/power
                // constraints. A quiet stationary response still confirms a tap.
                .opacity(staticPress ? 0.86 : 1)
        }
        .onAppear {
            visible = true
            syncMotion()
        }
        .onChange(of: animatedPress) { _, _ in syncMotion() }
        .onChange(of: canAnimate) { _, _ in syncMotion() }
        .onDisappear {
            visible = false
            motion.reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        // Only a release owns this short, cancellable task. Once complete the
        // timeline is paused and the Metal effect is disabled again.
        .task(id: motion.releaseDeadline) {
            guard let deadline = motion.releaseDeadline else { return }
            let delay = max(0, deadline - Date().timeIntervalSinceReferenceDate)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            motion.finishRelease(deadline: deadline)
        }
    }

    private func syncMotion() {
        if canAnimate {
            motion.setPressed(pressed, at: Date().timeIntervalSinceReferenceDate)
        } else {
            motion.reset()
        }
    }
}
