import Foundation

/// Pure Foundation policy helpers for the unified authenticated WebSocket hub (`wss://.../ws`),
/// NTP-style RTT-filtered server clock offset estimation, and reconnect backoff.
public enum SlooshRealtimeURLPolicy {
    /// Converts a configured API base URL into the corresponding WebSocket endpoint (`wss://.../ws`).
    /// Returns `nil` for serverless edge hosts (`workers.dev`, `vercel.app`) that do not host stateful WS rooms.
    public static func webSocketURL(fromApiBaseString rawBase: String) -> URL? {
        let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            return nil
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        if host.hasSuffix(".workers.dev") || host.hasSuffix(".vercel.app") {
            return nil
        }

        switch components.scheme?.lowercased() {
        case "https", "wss":
            components.scheme = "wss"
        case "http", "ws":
            components.scheme = "ws"
        default:
            return nil
        }
        components.path = "/ws"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public static func isValidDirectChatId(_ chatId: String, uidA: String, uidB: String) -> Bool {
        guard !chatId.isEmpty, !uidA.isEmpty, !uidB.isEmpty else { return false }
        return [uidA, uidB].sorted().joined(separator: "_") == chatId
    }
}

public struct ServerClockOffsetEstimator: Sendable, Equatable {
    public private(set) var offsetMs: Int64 = 0
    public private(set) var bestRttMs: Int64 = .max
    public private(set) var sampleCount: Int = 0

    public init() {}

    /// Updates clock offset using an NTP round-trip sample.
    /// Rejects samples with invalid timestamps or severe asymmetric latency spikes once calibrated.
    public mutating func recordSample(
        clientSendMs: Int64,
        serverNowMs: Int64,
        clientReceiveMs: Int64
    ) {
        guard serverNowMs > 0, clientReceiveMs >= clientSendMs else { return }
        let rtt = clientReceiveMs - clientSendMs
        guard rtt <= 10_000 else { return }

        let midpointMs = clientSendMs + (rtt / 2)
        let candidateOffset = serverNowMs - midpointMs

        if sampleCount == 0 {
            offsetMs = candidateOffset
            bestRttMs = rtt
            sampleCount = 1
            return
        }

        sampleCount += 1
        if rtt <= bestRttMs + 25 {
            // New sample has comparable or better RTT — trust heavily and refresh best RTT
            bestRttMs = min(bestRttMs, rtt)
            offsetMs = (offsetMs + candidateOffset) / 2
        } else if rtt <= max(200, bestRttMs * 3) {
            // Moderate jitter — gentle exponential smoothing
            offsetMs = (offsetMs * 3 + candidateOffset) / 4
        }
        // Extreme RTT spikes (>3x best RTT) are ignored so transient LTE lag never jerks Watch Party clock
    }

    public func calibratedNowMs(localNowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int64 {
        localNowMs + offsetMs
    }

    public mutating func reset() {
        offsetMs = 0
        bestRttMs = .max
        sampleCount = 0
    }
}

public enum SlooshRealtimeBackoff {
    public static func delaySeconds(attempt: Int) -> Double {
        let clampedAttempt = max(0, min(attempt, 6))
        let base = min(15.0, pow(2.0, Double(clampedAttempt)))
        return min(15.0, max(1.0, base))
    }
}
