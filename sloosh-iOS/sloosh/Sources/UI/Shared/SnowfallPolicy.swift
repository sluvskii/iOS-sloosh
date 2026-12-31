import Foundation

// MARK: - Winter Snowfall Policy (Pure Foundation, CI-Testable)

public enum SnowfallPolicy {
    public static let settingsKey = "winterSnowEnabled"
    public static let defaultEnabled = true
    public static let frameIntervalSeconds: TimeInterval = 1.0 / 30.0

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

/// Analytic, bounded scroll parallax. It is sampled by the snowfall timeline,
/// not by the scroll view's layout, and decays without timers or animation tasks.
public struct SnowfallScrollMotion: Equatable, Sendable {
    private var horizontal: Double = 0
    private var vertical: Double = 0
    private var sampledAt: TimeInterval?
    public static let maxHorizontal: Double = 7
    public static let maxVertical: Double = 15
    public static let decayTime: TimeInterval = 0.45

    public init() {}

    public func displacement(at time: TimeInterval) -> CGPoint {
        guard let sampledAt, time.isFinite else { return .zero }
        let elapsed = max(0, time - sampledAt)
        let decay = exp(-elapsed / Self.decayTime)
        return CGPoint(x: horizontal * decay, y: vertical * decay)
    }

    public mutating func receive(delta: CGPoint, at time: TimeInterval) {
        guard time.isFinite, delta.x.isFinite, delta.y.isFinite,
              sampledAt.map({ time >= $0 }) ?? true else { return }
        let previous = displacement(at: time)
        // Per-event clamping also rejects discontinuities from a lifted
        // finger, changed coordinate system, or synthetic large scroll jump.
        let dx = min(36, max(-36, Double(delta.x)))
        let dy = min(36, max(-36, Double(delta.y)))
        horizontal = min(Self.maxHorizontal, max(-Self.maxHorizontal, Double(previous.x) + dx * 0.05))
        vertical = min(Self.maxVertical, max(-Self.maxVertical, Double(previous.y) + dy * 0.07))
        sampledAt = time
    }

    public mutating func reset() { self = SnowfallScrollMotion() }
}
