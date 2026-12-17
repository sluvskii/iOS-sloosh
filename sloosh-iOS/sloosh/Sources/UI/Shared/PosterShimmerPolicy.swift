import Foundation

// MARK: - Poster Loading Placeholder & Reveal Policy (Pure Foundation, CI-Testable)

/// iOS can render the splash before activation. Hold frame zero during launch
/// and freeze the current frame during interruptions, without counting paused time.
struct LaunchWaveClock {
    private var start: Date?
    private var accumulated: TimeInterval = 0

    func elapsed(at date: Date) -> TimeInterval {
        guard let start else { return accumulated }
        return accumulated + max(0, date.timeIntervalSince(start))
    }

    mutating func setRunning(_ running: Bool, at date: Date) {
        guard running != (start != nil) else { return }
        accumulated = elapsed(at: date)
        start = running ? date : nil
    }
}

/// Only the resting fill varies. The moving dots retain their own opacity.
public enum PosterWaveSurface: Sendable {
    case standard
    case backdrop

    func baseOpacity(dark: Bool, reduceTransparency: Bool) -> Float {
        switch self {
        case .backdrop: return 0
        case .standard: return reduceTransparency ? 0.18 : (dark ? 0.078 : 0.068)
        }
    }
}

public enum PosterPlaceholderPolicy {
    /// 45 fps keeps the fast-sweeping Gemini dot-wave liquid-smooth on 120Hz ProMotion
    /// while still cutting SwiftUI TimelineView ticks by ~2.7x vs unthrottled 120Hz.
    public static let frameIntervalSeconds: TimeInterval = 1.0 / 45.0

    /// Resting phase shown when Reduce Motion / Low Power pauses the wave.
    public static let staticRestingTime: TimeInterval = 1.85

    /// Pause timeline redraws whenever motion is reduced, Low Power Mode is active, or scene is inactive.
    public static func isAnimationPaused(
        reduceMotion: Bool,
        isSceneActive: Bool,
        isLowPowerMode: Bool
    ) -> Bool {
        reduceMotion || !isSceneActive || isLowPowerMode
    }

    /// Reveal duration for standard fade images (logos, avatars, icons):
    /// - RAM cache hits appear instantaneously (0ms) so scrolling back never flashes.
    /// - Asynchronous disk/network loads crossfade smoothly.
    public static func revealDuration(
        wasCachedInMemory: Bool,
        reduceMotion: Bool
    ) -> TimeInterval {
        if wasCachedInMemory {
            return 0.0
        }
        return reduceMotion ? 0.16 : 0.36
    }

    /// Materialization duration for poster & media cards using the Gemini vignette + halftone reveal.
    public static func materializeDuration(
        wasCachedInMemory: Bool,
        reduceMotion: Bool
    ) -> TimeInterval {
        if wasCachedInMemory {
            return 0.0
        }
        return reduceMotion ? 0.18 : 0.54
    }

    /// Subtle optical settle scale on asynchronous reveal (disabled for RAM hits & Reduce Motion).
    public static func initialRevealScale(
        wasCachedInMemory: Bool,
        reduceMotion: Bool
    ) -> Double {
        if wasCachedInMemory || reduceMotion {
            return 1.0
        }
        return 1.028
    }

    /// Deterministic per-card wave phase in [0, 2*pi) so neighboring cards in a grid
    /// flow organically instead of pulsing identically in lockstep.
    public static func phaseOffset(forSeed seed: String?) -> Double {
        guard let seed, !seed.isEmpty else { return 0.0 }
        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 10995911628211
        }
        let normalized = Double(hash % 10_000) / 10_000.0
        return normalized * (2.0 * Double.pi)
    }
}

/// Pure frame-pacing budget preventing bursts of simultaneous HTTP/2 poster completions
/// from mutating SwiftUI state and uploading 12+ decoded textures in a single 8ms frame.
public struct PosterRevealPacerPolicy: Sendable {
    public let maxRevealsPerWindow: Int
    public let windowDurationSeconds: TimeInterval

    private var windowStart: Date?
    private var revealsInWindow: Int = 0

    public init(maxRevealsPerWindow: Int = 2, windowDurationSeconds: TimeInterval = 0.018) {
        self.maxRevealsPerWindow = max(1, maxRevealsPerWindow)
        self.windowDurationSeconds = max(0.004, windowDurationSeconds)
    }

    /// Computes how long the caller should wait before revealing its loaded image.
    /// Returns 0 for the first `maxRevealsPerWindow` arrivals in any frame window.
    public mutating func reserveRevealDelay(now: Date = Date()) -> TimeInterval {
        guard let start = windowStart else {
            windowStart = now
            revealsInWindow = 1
            return 0
        }

        let elapsed = now.timeIntervalSince(start)
        if elapsed < 0 || elapsed >= windowDurationSeconds {
            windowStart = now
            revealsInWindow = 1
            return 0
        }

        let slotIndex = revealsInWindow
        revealsInWindow += 1
        let bucket = slotIndex / maxRevealsPerWindow
        if bucket == 0 {
            return 0
        }
        let targetDate = start.addingTimeInterval(Double(bucket) * windowDurationSeconds)
        return max(0, min(0.14, targetDate.timeIntervalSince(now)))
    }

    public mutating func reset() {
        windowStart = nil
        revealsInWindow = 0
    }
}

/// Give slow visible posters one extra route. Never queue speculative traffic.
actor PosterMirrorLoader {
    static let shared = PosterMirrorLoader()
    private var active = 0

    private func tryMirror<Value: Sendable>(
        _ fetch: @Sendable () async -> Value?
    ) async -> Value? {
        guard active < 2, !Task.isCancelled else { return nil }
        active += 1
        defer { active -= 1 }
        return await fetch()
    }

    nonisolated func load<Value: Sendable>(
        after delay: Duration = .seconds(2),
        primary: @escaping @Sendable () async throws -> Value,
        mirror: @escaping @Sendable () async -> Value?
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await primary() }
            group.addTask {
                try await Task.sleep(for: delay)
                return await self.tryMirror(mirror)
            }
            // A failed mirror must not cancel a working primary transfer.
            for try await value in group {
                if let value { return value }
            }
            throw CancellationError()
        }
    }
}
