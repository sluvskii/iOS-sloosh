import SwiftUI
import Combine

/// A short optical impulse starts on contact, not after a full animation
/// frame. The light stays alive during a hold; a separate signed pose springs
/// through its neutral position on release rather than just scaling back.
struct WordmarkPressMotion: Equatable {
    static let frameInterval = 1.0 / 60.0
    static let attackDuration = 0.065
    static let releaseDuration = 0.27

    enum Phase: Equatable {
        case idle
        case held(start: TimeInterval, offset: TimeInterval, initial: Double, pose: Double)
        case releasing(start: TimeInterval, time: TimeInterval, initial: Double, pose: Double)
    }

    struct Sample: Equatable {
        let elapsed: TimeInterval
        let amount: Double
        let pose: Double
        // Slight widening/vertical compression, tilt and displacement are
        // independent from the passing light. Never change the hit envelope.
        var scaleX: CGFloat { CGFloat(1 + 0.016 * pose) }
        var scaleY: CGFloat { CGFloat(1 - 0.035 * pose) }
        var rotationDegrees: Double { -3.4 * pose + 0.48 * amount * sin(elapsed * 5.2) }
        var offsetY: CGFloat { CGFloat(2.2 * pose) }
        var flex: Double { pose }

        static let idle = Sample(elapsed: 0, amount: 0, pose: 0)
        static let initialContact = Sample(elapsed: 0, amount: 0.58, pose: 0.24)
    }

    private(set) var phase: Phase = .idle

    var needsTimeline: Bool { phase != .idle }

    var releaseDeadline: TimeInterval? {
        guard case .releasing(let start, _, _, _) = phase else { return nil }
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
        case .held(let start, let offset, let initial, let pose):
            let dt = max(0, now - start)
            let progress = min(1, dt / Self.attackDuration)
            let ease = 1 - pow(1 - progress, 3)
            return Sample(elapsed: offset + dt, amount: initial + (1 - initial) * ease,
                          pose: pose + (1 - pose) * ease)
        case .releasing(let start, let time, let initial, let pose):
            let dt = max(0, now - start)
            let progress = min(1, dt / Self.releaseDuration)
            if progress >= 1 { return .idle }
            // The ink visibly springs past neutral and settles; the front
            // drifts slightly while its color fades. No looping after release.
            let ease = progress * progress * (3 - 2 * progress)
            let envelope = 1 - ease
            let spring = cos(progress * 2 * .pi) * exp(-2.6 * progress) * envelope
            return Sample(elapsed: time + dt * 0.65, amount: initial * envelope,
                          pose: pose * spring)
        }
    }

    mutating func setPressed(_ pressed: Bool, at now: TimeInterval) {
        guard now.isFinite else { reset(); return }
        if pressed {
            if case .held = phase { return }
            let previous = sample(at: now)
            // A normal quick tap must already have a light front on its first
            // frame, even when navigation starts immediately after lift.
            let startsFromRest = previous == .idle
            phase = .held(start: now, offset: previous.elapsed,
                          initial: startsFromRest ? Sample.initialContact.amount : previous.amount,
                          pose: startsFromRest ? Sample.initialContact.pose : previous.pose)
        } else {
            guard case .held = phase else { return }
            let previous = sample(at: now)
            phase = previous.amount > 0.001 || abs(previous.pose) > 0.001
                ? .releasing(start: now, time: previous.elapsed, initial: previous.amount, pose: previous.pose)
                : .idle
        }
    }

    mutating func finishRelease(deadline: TimeInterval) {
        if releaseDeadline == deadline { reset() }
    }

    mutating func reset() { phase = .idle }
}

/// A touch observer is visual feedback only. A drag leaving the small tap
/// slop ends it; no resulting gesture can activate a button or navigation.
struct WordmarkContactTracking: Equatable {
    static let movementLimit: CGFloat = 9
    private(set) var origin: CGPoint?

    var isDown: Bool { origin != nil }

    mutating func begin(at point: CGPoint) {
        origin = point.x.isFinite && point.y.isFinite ? point : nil
    }

    mutating func move(to point: CGPoint) {
        guard let origin else { return }
        let dx = point.x - origin.x, dy = point.y - origin.y
        if !dx.isFinite || !dy.isFinite ||
            dx * dx + dy * dy > Self.movementLimit * Self.movementLimit {
            end()
        }
    }

    mutating func end() { origin = nil }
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

/// The native Button/NavigationLink is the only control that can activate its
/// action. A passive contact observer supplies earlier ink feedback inside
/// scrolling containers, where the system may delay isPressed until the tap
/// is disambiguated. Keyboard/accessible activation still uses isPressed.
struct WordmarkPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        WordmarkPressLabel(configuration: configuration)
    }
}

private struct WordmarkPressLabel: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isEnabled) private var enabled
    @Environment(\.scenePhase) private var scenePhase
    @State private var touching = false

    private var active: Bool { enabled && scenePhase == .active }

    var body: some View {
        let label = configuration.label
            .environment(\.wordmarkPressState, active && (touching || configuration.isPressed))
        #if canImport(UIKit)
        label
            // UIKit representables use SwiftUI's dedicated one-argument gesture overload.
            .gesture(WordmarkTouchObserver(isEnabled: active) { isDown in
                if active { touching = isDown }
            })
            .onChange(of: active) { _, isActive in
                if !isActive { touching = false }
            }
            .onDisappear { touching = false }
        #else
        label
        #endif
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
    private var shouldTick: Bool { canAnimate && (pressed || motion.needsTimeline) }
    private var staticPress: Bool { activeControl && pressed && !allowsMotion }

    var body: some View {
        TimelineView(.animation(minimumInterval: WordmarkPressMotion.frameInterval, paused: !shouldTick)) { timeline in
            // The very first body after the contact already shows a front;
            // it does not wait for onChange to initialize the clock.
            let sample = shouldTick
                ? (motion.needsTimeline ? motion.sample(at: timeline.date.timeIntervalSinceReferenceDate) : .initialContact)
                : .idle
            let amount = Float(sample.amount)
            let time = Float(sample.elapsed)
            let flex = Float(sample.flex)
            content
                .visualEffect { ink, proxy in
                    ink.distortionEffect(
                        ShaderLibrary.wordmarkPressFlex(.float2(proxy.size), .float(time), .float(flex)),
                        maxSampleOffset: CGSize(width: 3, height: 3),
                        isEnabled: abs(flex) > 0.001
                    )
                    .colorEffect(
                        ShaderLibrary.wordmarkPressWave(.float2(proxy.size), .float(time), .float(amount)),
                        isEnabled: amount > 0.001
                    )
                }
                .scaleEffect(x: sample.scaleX, y: sample.scaleY, anchor: .center)
                .rotationEffect(.degrees(sample.rotationDegrees))
                .offset(y: sample.offsetY)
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
