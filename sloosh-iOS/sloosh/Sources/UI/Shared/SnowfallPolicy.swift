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
