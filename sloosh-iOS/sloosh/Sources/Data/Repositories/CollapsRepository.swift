import Foundation

final class CollapsRepository: @unchecked Sendable {
    static let shared = CollapsRepository()

    static let streamHeaders: [String: String] = [
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
        "Referer": "https://kinokrad.my/",
        "Origin": "https://kinokrad.my",
        "Accept": "*/*"
    ]

    static let embedHeaders: [String: String] = [
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
        "Referer": "https://kinokrad.my/",
        "Origin": "https://kinokrad.my",
        "Accept": "text/html,application/xhtml+xml"
    ]

    private static let defaultEmbedHosts = [
        "https://api.kinogram.best",
        "https://api.luxembd.ws",
        "https://api.embess.ws",
        "https://api.delivembd.ws",
        "https://api.manibm.ws"
    ]
    private static let healthyHostDefaultsKey = "sloosh_collaps_healthy_host"

    private let cacheLock = NSLock()
    private var cache: [String: (result: CollapsParser.ParseResult, expiresAt: Date)] = [:]
    private let cacheTtl: TimeInterval = 5 * 60 // 5 minutes
    private var lastHealthyHost: String? = UserDefaults.standard.string(forKey: healthyHostDefaultsKey)

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    private func prioritizedEmbedHosts() -> [String] {
        let preferred = cacheLock.withLock { lastHealthyHost }
        guard let preferred = preferred?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty else {
            return Self.defaultEmbedHosts
        }
        return [preferred] + Self.defaultEmbedHosts.filter { $0 != preferred }
    }

    private func recordHealthyHost(_ hostBase: String) {
        cacheLock.withLock {
            lastHealthyHost = hostBase
        }
        UserDefaults.standard.set(hostBase, forKey: Self.healthyHostDefaultsKey)
    }

    private init() {}

    func fetchMedia(
        kpId: Int?,
        imdbId: String? = nil,
        title: String? = nil,
        isTv: Bool? = nil
    ) async throws -> CollapsParser.ParseResult? {
        let effectiveKp = (kpId ?? 0) > 0 ? kpId : nil
        let effectiveImdb = (imdbId?.isEmpty == false) ? imdbId : nil

        guard effectiveKp != nil || effectiveImdb != nil else {
            return nil
        }

        let typeSuffix = isTv.map { $0 ? "_tv" : "_movie" } ?? ""
        let cacheKey = (effectiveKp.map { "kp_\($0)" } ?? "imdb_\(effectiveImdb!)") + typeSuffix

        cacheLock.lock()
        if let cached = cache[cacheKey], cached.expiresAt > Date() {
            cacheLock.unlock()
            return cached.result
        }
        cacheLock.unlock()

        func isValidType(_ parsed: CollapsParser.ParseResult) -> Bool {
            if let isTv = isTv {
                if isTv && !parsed.apiResult.isSerial {
                    return false
                }
                if !isTv && parsed.apiResult.isSerial {
                    return false
                }
            }
            return true
        }

        func queryEmbed(urlStr: String, refererBase: String? = nil) async -> CollapsParser.ParseResult? {
            guard let url = URL(string: urlStr) else { return nil }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 5.5
            for (k, v) in Self.embedHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if let refererBase {
                request.setValue(refererBase + "/", forHTTPHeaderField: "Referer")
            }
            do {
                let (data, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                    return nil
                }
                guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) else {
                    return nil
                }
                let resolvedTitle = title ?? "Без названия"
                return CollapsParser.parseCatalog(embedHtml: html, defaultTitle: resolvedTitle)
            } catch {
                return nil
            }
        }

        // 1. Попытка через динамический JavaScriptCore скрейпер ScraperEngine
        // Выполняет актуальный JS-скрипт с бэкенда прямо на устройстве (под личным IP пользователя)
        if let scraperResult = await ScraperEngine.shared.resolveCollaps(
            kpId: effectiveKp,
            imdbId: effectiveImdb,
            title: title,
            isTv: isTv
        ), isValidType(scraperResult) {
            AppDiagnostics.shared.log("CollapsRepository: resolved via ScraperEngine for \(cacheKey)")
            cacheLock.lock()
            cache[cacheKey] = (result: scraperResult, expiresAt: Date().addingTimeInterval(cacheTtl))
            cacheLock.unlock()
            return scraperResult
        }

        // 2. Локальный пул зеркал (начинаем с последнего рабочего хоста, быстрый переход при 422/таймауте)
        var embedPaths: [String] = []
        if let kp = effectiveKp { embedPaths.append("/embed/kp/\(kp)") }
        if let imdb = effectiveImdb { embedPaths.append("/embed/imdb/\(imdb)") }

        for hostBase in prioritizedEmbedHosts() {
            for path in embedPaths {
                if let parsed = await queryEmbed(urlStr: "\(hostBase)\(path)"), isValidType(parsed) {
                    recordHealthyHost(hostBase)
                    cacheLock.lock()
                    cache[cacheKey] = (result: parsed, expiresAt: Date().addingTimeInterval(cacheTtl))
                    cacheLock.unlock()
                    return parsed
                }
            }
        }

        return nil
    }

    func invalidateCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }
}
