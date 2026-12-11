import Foundation

/// Pure host-health and failover policy for `MoviesApi`.
///
/// Key guarantees:
/// - A single transient `URLError` on the configured primary host (e.g. an idle HTTP/2
///   keep-alive socket reset or brief radio switch) is retried immediately and never
///   evicts the primary host on its own.
/// - Primary host cooldown is short (20s) after 2 consecutive request-level failures,
///   whereas secondary fallback mirrors (which may be ISP-blocked in some regions)
///   fail fast (6s timeout) and stay cooled down for 180s.
/// - Transient fallback successes never overwrite the persisted `activeBaseURL` — only
///   explicit remote config updates (`endpoint.json`) change the primary host.
public struct MoviesApiHostHealthTracker: Sendable {
    public var primaryFailureThreshold: Int
    public var primaryCooldown: TimeInterval
    public var fallbackCooldown: TimeInterval

    private var consecutiveFailures: [String: Int] = [:]
    private var cooldownUntil: [String: Date] = [:]

    public init(
        primaryFailureThreshold: Int = 2,
        primaryCooldown: TimeInterval = 20,
        fallbackCooldown: TimeInterval = 180
    ) {
        self.primaryFailureThreshold = max(1, primaryFailureThreshold)
        self.primaryCooldown = max(1, primaryCooldown)
        self.fallbackCooldown = max(1, fallbackCooldown)
    }

    public mutating func isHealthy(_ host: String, at now: Date = Date()) -> Bool {
        guard let until = cooldownUntil[host] else { return true }
        if now >= until {
            cooldownUntil.removeValue(forKey: host)
            consecutiveFailures.removeValue(forKey: host)
            return true
        }
        return false
    }

    public mutating func recordFailure(host: String, isPrimary: Bool, at now: Date = Date()) {
        if consecutiveFailures.count > 24 { consecutiveFailures.removeAll() }
        if cooldownUntil.count > 24 { cooldownUntil.removeAll() }

        let nextCount = (consecutiveFailures[host] ?? 0) + 1
        consecutiveFailures[host] = nextCount

        let threshold = isPrimary ? primaryFailureThreshold : 1
        if nextCount >= threshold {
            let cooldown = isPrimary ? primaryCooldown : fallbackCooldown
            cooldownUntil[host] = now.addingTimeInterval(cooldown)
        }
    }

    public mutating func recordSuccess(host: String) {
        consecutiveFailures.removeValue(forKey: host)
        cooldownUntil.removeValue(forKey: host)
    }

    public mutating func reset() {
        consecutiveFailures.removeAll()
        cooldownUntil.removeAll()
    }

    /// Returns deduplicated candidate base URLs prioritizing healthy hosts.
    /// If all hosts are currently on cooldown, falls back to `[primary] + fallbacks`
    /// so the primary host is always retried first.
    public mutating func orderedCandidates(
        primary: String,
        fallbacks: [String],
        at now: Date = Date()
    ) -> [String] {
        var all: [String] = []
        if !primary.isEmpty {
            all.append(primary)
        }
        for fb in fallbacks where !fb.isEmpty && !all.contains(fb) {
            all.append(fb)
        }
        let healthy = all.filter { isHealthy($0, at: now) }
        return healthy.isEmpty ? all : healthy
    }

    public static func maxNetworkAttempts(isPrimary: Bool) -> Int {
        isPrimary ? 2 : 1
    }

    public static func requestTimeout(isPrimary: Bool) -> TimeInterval {
        isPrimary ? 12.0 : 6.0
    }

    public static func shouldPersistActiveBase(succeededHost: String, currentActiveBase: String) -> Bool {
        // Never persist a transient fallback mirror over the remote-configured primary host.
        return false
    }
}

/// Pure image URL rewriter shared by `ImageCache.resolveEffectiveUrl(_:)` and unit tests.
/// Ensures legacy Vercel and Cloudflare Workers proxy URLs are transparently routed through
/// the active images gateway (`api.slooshapp.ru`) so cached records never stall on blocked mirrors.
public enum ImageProxyURLRewriter {
    public static func rewrite(
        url: URL?,
        activeImagesBaseURL: String,
        isLowQuality: Bool
    ) -> URL? {
        guard let original = url else { return nil }
        var str = original.absoluteString
        let base = activeImagesBaseURL.hasSuffix("/")
            ? String(activeImagesBaseURL.dropLast())
            : activeImagesBaseURL

        // Rewrite legacy Vercel proxy URLs to the active gateway
        if str.contains("api-sloosh.vercel.app") {
            str = str
                .replacingOccurrences(of: "https://api-sloosh.vercel.app", with: base)
                .replacingOccurrences(of: "http://api-sloosh.vercel.app", with: base)
        }

        // Rewrite legacy Cloudflare Workers gateway URLs when a dedicated gateway is active
        if str.contains("api.sloosh.workers.dev"), !base.contains("api.sloosh.workers.dev") {
            str = str
                .replacingOccurrences(of: "https://api.sloosh.workers.dev", with: base)
                .replacingOccurrences(of: "http://api.sloosh.workers.dev", with: base)
        }

        // Proxy raw TMDB images through the active gateway
        if str.contains("image.tmdb.org/t/p/") {
            str = str
                .replacingOccurrences(of: "https://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
                .replacingOccurrences(of: "http://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
        }

        // Apply adaptive TMDB size tier for proxied images
        if str.contains("/api/v1/images/tmdb/") {
            let isBackdrop = str.contains("/original/") || str.contains("/w780/") || str.contains("/w1280/")
            let targetSize = isBackdrop ? (isLowQuality ? "w780" : "original") : (isLowQuality ? "w185" : "w500")
            let pattern = #"/api/v1/images/tmdb/(w\d+|original)/"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(str.startIndex..<str.endIndex, in: str)
                str = regex.stringByReplacingMatches(
                    in: str,
                    options: [],
                    range: range,
                    withTemplate: "/api/v1/images/tmdb/\(targetSize)/"
                )
            }
        }

        return URL(string: str) ?? original
    }
}
