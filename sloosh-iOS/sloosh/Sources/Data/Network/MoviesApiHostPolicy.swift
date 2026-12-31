import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
    private var consecutiveCooldownCycles: [String: Int] = [:]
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
        if consecutiveCooldownCycles.count > 24 { consecutiveCooldownCycles.removeAll() }
        if cooldownUntil.count > 24 { cooldownUntil.removeAll() }

        // Concurrent failures from the same in-flight burst (e.g. 12 posters failing
        // during a 0.5s radio switch) must not re-escalate an already-active cooldown
        // straight from 20s to 60s.
        if let until = cooldownUntil[host], now < until {
            return
        }

        let nextCount = (consecutiveFailures[host] ?? 0) + 1
        consecutiveFailures[host] = nextCount

        let threshold = isPrimary ? primaryFailureThreshold : 1
        if nextCount >= threshold {
            let cooldown: TimeInterval
            if isPrimary {
                let cycle = consecutiveCooldownCycles[host] ?? 0
                let multiplier = min(3, 1 << min(cycle, 2))
                cooldown = min(60, primaryCooldown * Double(multiplier))
                consecutiveCooldownCycles[host] = cycle + 1
            } else {
                cooldown = fallbackCooldown
            }
            cooldownUntil[host] = now.addingTimeInterval(cooldown)
            consecutiveFailures.removeValue(forKey: host)
        }
    }

    public mutating func recordSuccess(host: String) {
        consecutiveFailures.removeValue(forKey: host)
        consecutiveCooldownCycles.removeValue(forKey: host)
        cooldownUntil.removeValue(forKey: host)
    }

    @discardableResult
    public mutating func recordSuccessReportingRecovery(host: String) -> Bool {
        let wasCooledDown = cooldownUntil[host] != nil || (consecutiveCooldownCycles[host] ?? 0) > 0
        recordSuccess(host: host)
        return wasCooledDown
    }

    public mutating func reset() {
        consecutiveFailures.removeAll()
        consecutiveCooldownCycles.removeAll()
        cooldownUntil.removeAll()
    }

    @discardableResult
    public mutating func resetReportingOutage() -> Bool {
        let hadOutage = !cooldownUntil.isEmpty || !consecutiveCooldownCycles.isEmpty
        reset()
        return hadOutage
    }

    public func hasActiveCooldown(for host: String, at now: Date = Date()) -> Bool {
        guard let until = cooldownUntil[host] else { return false }
        return now < until
    }

    /// Returns deduplicated candidate base URLs prioritizing healthy hosts.
    /// If all hosts are currently on cooldown, retries only the primary host
    /// instead of re-paying timeout penalties on already cooled-down blocked mirrors.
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
        if !healthy.isEmpty {
            return healthy
        }
        return primary.isEmpty ? all : [primary]
    }

    public static func isHealthyProbeResponse(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["status"] as? String == "ok"
    }

    /// A valid JSON response that does not match one DTO is not a gateway outage.
    /// Only run this extra parse after a decoding failure, never on a successful request.
    public static func shouldFailOverAfterDecodeFailure(method: String, data: Data) -> Bool {
        guard method == "GET" else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) == nil
    }

    /// Count exhausted gateway failures once per read, not once per attempt.
    public static func shouldRecordGatewayFailure(method: String, status: Int, attemptsRemaining: Int) -> Bool {
        method == "GET" && attemptsRemaining == 0 && (502...504).contains(status)
    }

    public static func maxNetworkAttempts(isPrimary: Bool) -> Int {
        isPrimary ? 2 : 1
    }

    public static func requestTimeout(isPrimary: Bool) -> TimeInterval {
        isPrimary ? 12.0 : 4.5
    }

    /// Returns `true` when a transport error indicates a host stall/block (timeout, DNS failure,
    /// unreachable port) and a healthy fallback candidate exists, avoiding a second full timeout wait.
    public static func shouldFailOverImmediately(for urlError: URLError, hasHealthyFallback: Bool) -> Bool {
        guard hasHealthyFallback else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    public static func shouldPersistActiveBase(succeededHost: String, currentActiveBase: String) -> Bool {
        // Never persist a transient fallback mirror over the remote-configured primary host.
        return false
    }
}

/// Only these release-approved gateway origins may receive user Firebase ID tokens.
/// A new gateway must be approved in a client update (or a future independently
/// authenticated config policy); accepting arbitrary HTTPS config is not an authorization boundary.
public enum MoviesApiTrustedOriginPolicy {
    private static let apiHosts: Set<String> = [
        "api.slooshapp.ru", "api-sloosh.vercel.app", "api.sloosh.workers.dev"
    ]
    public static let realtimeHost = "api.slooshapp.ru"

    private static func origin(_ components: URLComponents) -> String? {
        guard let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.fragment == nil else { return nil }
        if scheme == "https", apiHosts.contains(host) { return "https://\(host)" }
        if scheme == "wss", host == realtimeHost { return "wss://\(host)" }
        return nil
    }

    public static func canonicalBaseURL(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https",
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              components.query == nil else { return nil }
        return origin(components)
    }

    public static func isTrustedAPIRequest(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https" else { return false }
        return origin(components) != nil
    }

    public static func authenticatedCandidateBaseURLs(primary: String, fallbacks: [String], isOffline: Bool) -> [String] {
        let safePrimary = canonicalBaseURL(primary) ?? MoviesApiBootstrapPolicy.defaultBaseURL
        return MoviesApiBootstrapPolicy.candidateBaseURLs(
            primary: safePrimary,
            fallbacks: fallbacks.compactMap(canonicalBaseURL),
            isOffline: isOffline
        )
    }

    /// Do not forward a credential across origins, even to another known mirror.
    /// A retry on a mirror constructs a new request after passing its own origin gate.
    public static func allowsAuthenticatedRedirect(from source: URL, to destination: URL) -> Bool {
        guard let from = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let to = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              let original = origin(from), let next = origin(to) else { return false }
        return original == next
    }
}

/// Shared only by authenticated gateway API and WS transport. Media/CDN/image
/// sessions keep their own policies; do not inject account credentials into them.
final class MoviesApiBearerRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let previous = response.url, let next = request.url,
              MoviesApiTrustedOriginPolicy.allowsAuthenticatedRedirect(from: original, to: previous),
              MoviesApiTrustedOriginPolicy.allowsAuthenticatedRedirect(from: original, to: next) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Pure bootstrap, remote-config validation, and candidate selection policy for `MoviesApi`.
/// Kept Foundation-only so it is covered directly by standalone macOS CI tests.
public enum MoviesApiBootstrapPolicy {
    public static let defaultBaseURL = "https://api.slooshapp.ru"

    /// Sanitizes persisted `UserDefaults` gateway URLs.
    /// Rejects legacy Vercel hosts always, and migrates legacy `api.sloosh.workers.dev`
    /// installs straight onto `api.slooshapp.ru` until a fresh validated `endpoint.json`
    /// has been applied post-migration.
    public static func sanitizeCachedBaseURL(
        _ cached: String?,
        hasMigratedToPrimary: Bool,
        defaultBase: String = defaultBaseURL
    ) -> String {
        guard let raw = cached?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return defaultBase
        }
        let clean = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        let lower = clean.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else {
            return defaultBase
        }
        if lower.contains("vercel.app") {
            return defaultBase
        }
        if !hasMigratedToPrimary && lower.contains("api.sloosh.workers.dev") {
            return defaultBase
        }
        return clean
    }

    /// Validates that a remote config payload is real JSON with a valid `https://` `apiBaseUrl`.
    /// Prevents ISP captive-portal / block HTML 200 responses from winning the config race.
    public static func validatedRemoteConfigJSON(from data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawBase = (json["apiBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBase.isEmpty,
              rawBase.lowercased().hasPrefix("https://"),
              let url = URL(string: rawBase),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return json
    }

    /// Builds ordered raw candidate list ensuring `defaultBase` (`api.slooshapp.ru`) is always
    /// tried ahead of legacy fallback mirrors even if cached `UserDefaults` held an older host,
    /// and skips blocked fallback mirrors immediately when the device is offline.
    public static func candidateBaseURLs(
        primary: String,
        fallbacks: [String],
        defaultBase: String = defaultBaseURL,
        isOffline: Bool
    ) -> [String] {
        func normalize(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        }

        var result: [String] = []
        let cleanPrimary = normalize(primary)
        let cleanDefault = normalize(defaultBase)
        if !cleanPrimary.isEmpty {
            result.append(cleanPrimary)
        }
        if !cleanDefault.isEmpty && !result.contains(cleanDefault) {
            result.append(cleanDefault)
        }
        guard !isOffline else {
            return result.isEmpty ? [cleanDefault] : [result[0]]
        }
        for fb in fallbacks {
            let clean = normalize(fb)
            if !clean.isEmpty && !result.contains(clean) {
                result.append(clean)
            }
        }
        return result
    }
}

/// Pure JWT `exp` parser so cold starts skip blocking network token refreshes
/// whenever the stored Firebase ID token still has sufficient remaining validity.
public enum AuthTokenExpiryPolicy {
    public static func jwtExpirationDate(_ jwt: String) -> Date? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }
        if let exp = json["exp"] as? TimeInterval, exp > 0 {
            return Date(timeIntervalSince1970: exp)
        }
        if let expNum = json["exp"] as? NSNumber, expNum.doubleValue > 0 {
            return Date(timeIntervalSince1970: expNum.doubleValue)
        }
        return nil
    }

    public static func needsRefresh(
        idToken: String?,
        lastRefreshedAt: Date,
        cooldown: TimeInterval = 3000,
        leeway: TimeInterval = 300,
        now: Date = Date()
    ) -> Bool {
        guard let token = idToken, !token.isEmpty else { return true }
        if let expiration = jwtExpirationDate(token) {
            return expiration.timeIntervalSince(now) <= leeway
        }
        return now.timeIntervalSince(lastRefreshedAt) >= cooldown
    }
}

/// Canonical details cache key normalizer preventing split keys like `"movie_movie_550"` vs `"movie_550"`.
public enum MoviesRepositoryCacheKeyPolicy {
    public static func detailsKey(id: String, type: String?) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        var normalizedType: String? = {
            switch type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "tv", "series", "serial", "tv_series", "mini_series", "show":
                return "tv"
            case "movie", "film", "cinema":
                return "movie"
            default:
                return nil
            }
        }()

        var bare = trimmed
        if trimmed.hasPrefix("tv_") {
            normalizedType = "tv"
            bare = String(trimmed.dropFirst(3))
        } else if trimmed.hasPrefix("movie_") {
            normalizedType = "movie"
            bare = String(trimmed.dropFirst(6))
        }

        if let normalizedType {
            return "\(normalizedType)_\(bare)"
        }
        return bare
    }
}

/// Pure image URL rewriter shared by `ImageCache.resolveEffectiveUrl(_:)` and unit tests.
/// Ensures legacy Vercel and Cloudflare Workers proxy URLs are transparently routed through
/// the active images gateway (`api.slooshapp.ru`) so cached records never stall on blocked mirrors.
public enum ImageProxyURLRewriter {
    private static let tmdbSizeRegex = try? NSRegularExpression(pattern: #"/api/v1/images/tmdb/(w\d+|original)/"#)
    private static let youtubeThumbRegex = try? NSRegularExpression(
        pattern: #"^https?://(?:img\.youtube\.com|i\d*\.ytimg\.com)/vi/([A-Za-z0-9_-]{11})/([a-z0-9_]+\.jpg)(?:\?.*)?$"#,
        options: [.caseInsensitive]
    )
    private static let ytProxiedThumbRegex = try? NSRegularExpression(
        pattern: #"/api/v1/images/yt/([A-Za-z0-9_-]{11})/([a-z0-9_]+(?:\.jpg)?)$"#,
        options: [.caseInsensitive]
    )
    private static let kinopoiskSizeTokens: Set<String> = ["orig", "300x450", "600x900", "x1000", "1920x"]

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

        // Proxy YouTube trailer thumbnails through our active gateway (zero-disk streaming pass-through)
        if let regex = youtubeThumbRegex {
            let fullRange = NSRange(str.startIndex..<str.endIndex, in: str)
            if let match = regex.firstMatch(in: str, options: [], range: fullRange),
               let idRange = Range(match.range(at: 1), in: str),
               let fileRange = Range(match.range(at: 2), in: str) {
                let videoId = String(str[idRange])
                let rawFile = String(str[fileRange]).lowercased()
                let targetFile = (isLowQuality && rawFile != "default.jpg") ? "mqdefault.jpg" : rawFile
                str = "\(base)/api/v1/images/yt/\(videoId)/\(targetFile)"
                return URL(string: str) ?? original
            }
        }

        // Adapt already-proxied YouTube thumbnail quality when Low Data Mode / low quality toggles
        if str.contains("/api/v1/images/yt/"), let regex = ytProxiedThumbRegex {
            let fullRange = NSRange(str.startIndex..<str.endIndex, in: str)
            if let match = regex.firstMatch(in: str, options: [], range: fullRange),
               let idRange = Range(match.range(at: 1), in: str),
               let fileRange = Range(match.range(at: 2), in: str) {
                let videoId = String(str[idRange])
                let rawFile = String(str[fileRange]).lowercased()
                let normalizedFile = rawFile.hasSuffix(".jpg") ? rawFile : "\(rawFile).jpg"
                let targetFile = (isLowQuality && normalizedFile != "default.jpg") ? "mqdefault.jpg" : normalizedFile
                str = "\(base)/api/v1/images/yt/\(videoId)/\(targetFile)"
                return URL(string: str) ?? original
            }
        }

        // Proxy raw TMDB images through the active gateway
        if str.contains("image.tmdb.org/t/p/") {
            str = str
                .replacingOccurrences(of: "https://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
                .replacingOccurrences(of: "http://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
        }

        // Apply adaptive TMDB size tier for proxied images while preserving explicit compact w300 logos
        // and keeping PNG/SVG ClearLogos crisp (TMDB does not serve w1280 for logos).
        if str.contains("/api/v1/images/tmdb/") {
            if !str.contains("/api/v1/images/tmdb/w300/") {
                let pathWithoutQuery = str.split(separator: "?", maxSplits: 1).first.map(String.init) ?? str
                let lowerPath = pathWithoutQuery.lowercased()
                let isVectorOrLogo = lowerPath.hasSuffix(".png") || lowerPath.hasSuffix(".svg")
                if isVectorOrLogo {
                    if isLowQuality && str.contains("/original/") {
                        str = str.replacingOccurrences(
                            of: "/api/v1/images/tmdb/original/",
                            with: "/api/v1/images/tmdb/w500/"
                        )
                    }
                } else {
                    let isBackdrop = str.contains("/original/") || str.contains("/w780/") || str.contains("/w1280/")
                    // Cap high-quality backdrops at w1280 (exact 3x Retina width for iPhone and 5-25x
                    // lighter than 4K /original/, which ImageCache.decodeImage downsamples to 1440px anyway).
                    let targetSize = isBackdrop ? (isLowQuality ? "w780" : "w1280") : (isLowQuality ? "w185" : "w500")
                    if let regex = tmdbSizeRegex {
                        let range = NSRange(str.startIndex..<str.endIndex, in: str)
                        str = regex.stringByReplacingMatches(
                            in: str,
                            options: [],
                            range: range,
                            withTemplate: "/api/v1/images/tmdb/\(targetSize)/"
                        )
                    }
                }
            }
        } else if str.contains("get-kinopoisk-image") || str.contains("mds.yandex.net") {
            if let lastSlashIndex = str.lastIndex(of: "/") {
                let suffixToken = String(str[str.index(after: lastSlashIndex)...])
                let cleanToken = suffixToken.split(separator: "?").first.map(String.init) ?? suffixToken
                if kinopoiskSizeTokens.contains(cleanToken) {
                    let prefix = str[..<lastSlashIndex]
                    let targetSuffix = isLowQuality ? "300x450" : "orig"
                    let queryPart = suffixToken.contains("?") ? String(suffixToken[suffixToken.firstIndex(of: "?")!...]) : ""
                    str = String(prefix) + "/" + targetSuffix + queryPart
                }
            }
        } else if str.contains("/api/v1/images/backdrops/") {
            if isLowQuality {
                str = str
                    .replacingOccurrences(of: "/original", with: "/small")
                    .replacingOccurrences(of: "/large", with: "/small")
            } else {
                str = str
                    .replacingOccurrences(of: "/small", with: "/original")
                    .replacingOccurrences(of: "/large", with: "/original")
            }
        } else if str.contains("/api/v1/images/kp/") || str.contains("/api/v1/images/kp_small/") {
            if isLowQuality {
                str = str.replacingOccurrences(of: "/api/v1/images/kp/", with: "/api/v1/images/kp_small/")
            } else {
                str = str.replacingOccurrences(of: "/api/v1/images/kp_small/", with: "/api/v1/images/kp/")
            }
        }

        return URL(string: str) ?? original
    }

    /// Produces a tiny thumbnail URL (~15 KB `w300`) solely for 32px dominant-color sampling
    /// when the full-resolution image is not already in memory or in flight.
    public static func colorSampleURL(
        from url: URL?,
        activeImagesBaseURL: String
    ) -> URL? {
        guard let rewritten = rewrite(url: url, activeImagesBaseURL: activeImagesBaseURL, isLowQuality: true) else {
            return nil
        }
        var str = rewritten.absoluteString
        if str.contains("/api/v1/images/tmdb/"), let regex = tmdbSizeRegex {
            let range = NSRange(str.startIndex..<str.endIndex, in: str)
            str = regex.stringByReplacingMatches(
                in: str,
                options: [],
                range: range,
                withTemplate: "/api/v1/images/tmdb/w300/"
            )
            return URL(string: str) ?? rewritten
        }
        return rewritten
    }

    /// Canonical `scheme://host[:port]` origin string matching gateway base URLs.
    public static func originString(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !scheme.isEmpty, !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// A brand-logo resolver is a typed gateway route, not a generic external image.
    public static func isBrandLogoURL(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/")
        guard parts.count == 5, parts[3] == "company" || parts[3] == "network",
              let id = Int(parts[4]), id > 0 else { return false }
        return url.path == "/api/v1/brand-logos/\(parts[3])/\(id)"
    }

    /// A legacy gateway can deny an otherwise public logo route. Never attach credentials;
    /// just try the same anonymous GET on the next approved image gateway, if available.
    public static func shouldTryNextBrandLogoGateway(url: URL, httpStatus: Int, hasNextCandidate: Bool) -> Bool {
        guard hasNextCandidate, isBrandLogoURL(url) else { return false }
        switch httpStatus {
        case 400, 401, 403, 404, 410: return true
        default: return false
        }
    }

    /// Produces ordered failover gateway URLs for proxied sloosh image and brand-logo paths.
    /// Non-gateway external URLs (avatars, third-party CDNs) return `[effectiveURL]` unchanged.
    public static func failoverImageURLs(
        for effectiveURL: URL,
        orderedGatewayBases: [String],
        knownGatewayHosts: Set<String> = []
    ) -> [URL] {
        let path = effectiveURL.path
        let isBrandLogo = isBrandLogoURL(effectiveURL)
        guard path.hasPrefix("/api/v1/images/") || path.hasPrefix("/api/v2/images/") || isBrandLogo,
              let host = effectiveURL.host?.lowercased() else {
            return [effectiveURL]
        }

        let isSlooshGateway = host == "api.slooshapp.ru"
            || host.hasSuffix(".slooshapp.ru")
            || host == "api-sloosh.vercel.app"
            || host == "api.sloosh.workers.dev"
            || knownGatewayHosts.contains(host)
        guard isSlooshGateway else {
            return [effectiveURL]
        }
        if isBrandLogo {
            guard effectiveURL.scheme?.lowercased() == "https",
                  effectiveURL.user == nil, effectiveURL.password == nil,
                  effectiveURL.port == nil || effectiveURL.port == 443,
                  knownGatewayHosts.contains(host) else { return [effectiveURL] }
        }

        var result: [URL] = []
        var seen = Set<String>()

        for rawBase in orderedGatewayBases {
            let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let baseComponents = URLComponents(string: trimmed),
                  let baseScheme = baseComponents.scheme,
                  let baseHost = baseComponents.host,
                  !baseScheme.isEmpty, !baseHost.isEmpty,
                  var targetComponents = URLComponents(url: effectiveURL, resolvingAgainstBaseURL: false) else {
                continue
            }
            if isBrandLogo {
                guard baseScheme.lowercased() == "https", knownGatewayHosts.contains(baseHost.lowercased()),
                      baseComponents.user == nil, baseComponents.password == nil,
                      baseComponents.port == nil || baseComponents.port == 443 else { continue }
            }
            targetComponents.scheme = baseScheme
            targetComponents.host = baseHost
            targetComponents.port = baseComponents.port
            if let candidate = targetComponents.url, seen.insert(candidate.absoluteString).inserted {
                result.append(candidate)
            }
        }

        if seen.insert(effectiveURL.absoluteString).inserted {
            result.append(effectiveURL)
        }
        return result.isEmpty ? [effectiveURL] : result
    }
}
