import Foundation
import SwiftUI

public extension Notification.Name {
    static let imagesBaseURLDidChange = Notification.Name("sloosh_images_base_url_did_change")
}

public struct RemoteNotice: Codable, Equatable, Identifiable {
    public let id: String
    public let title: String?
    public let message: String
    public let type: String?
    public let actionUrl: String?
}

enum NetworkError: LocalizedError {
    case invalidURL
    case noData
    case decodingError
    case serverError(Int)
    case unauthorized
    case noInternetConnection
    case timeout
    
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Некорректный адрес сервера"
        case .noData:
            return "Сервер не вернул данные"
        case .decodingError:
            return "Ошибка обработки ответа сервера"
        case .serverError(let code):
            return "Ошибка сервера (\(code))"
        case .unauthorized:
            return "Доступ к серверу ограничен (ошибка авторизации)"
        case .noInternetConnection:
            return "Нет подключения к интернету"
        case .timeout:
            return "Превышено время ожидания ответа"
        }
    }
}

class MoviesApi {
    static let shared = MoviesApi()
    
    // MARK: - Dynamic Endpoint Resolution
    private static let defaultBaseURL = "https://api.slooshapp.ru"
    private static let userDefaultsKey = "sloosh_cached_api_base_url"
    private static let fallbackUrlsKey = "sloosh_cached_fallback_urls"

    /// Текущий активный базовый URL бэкенда (кэшируется в UserDefaults)
    public static var activeBaseURL: String {
        get {
            if let cached = UserDefaults.standard.string(forKey: userDefaultsKey),
               !cached.isEmpty,
               !cached.contains("vercel.app") {
                return cached
            }
            return defaultBaseURL
        }
        set {
            if !newValue.contains("vercel.app") {
                UserDefaults.standard.set(newValue, forKey: userDefaultsKey)
            }
        }
    }

    private static let imagesUserDefaultsKey = "sloosh_cached_images_base_url"

    /// Текущий активный базовый URL для картинок (управляется через endpoint.json, кэшируется в UserDefaults)
    public static var activeImagesBaseURL: String {
        get {
            if let cached = UserDefaults.standard.string(forKey: imagesUserDefaultsKey),
               !cached.isEmpty,
               !cached.contains("vercel.app") {
                return cached
            }
            return activeBaseURL
        }
        set {
            if !newValue.contains("vercel.app") {
                UserDefaults.standard.set(newValue, forKey: imagesUserDefaultsKey)
            }
        }
    }

    /// Резервные URL бэкенда (зеркала)
    public static var fallbackBaseURLs: [String] {
        get {
            return UserDefaults.standard.stringArray(forKey: fallbackUrlsKey) ?? []
        }
        set {
            UserDefaults.standard.set(newValue, forKey: fallbackUrlsKey)
        }
    }

    // MARK: - Host Health (быстрый отказ от заблокированных хостов без ложных банов основного)

    // В России резервные зеркала (workers.dev, vercel.app) периодически блокируются
    // на уровне провайдера, поэтому они имеют короткий таймаут (6 с) и длинный кулдаун (180 с).
    // Основной хост (api.slooshapp.ru) получает 1 немедленный ретрай при единичном сбое
    // и уходит в короткий кулдаун (20 с) только после 2 подряд провалившихся запросов.
    nonisolated(unsafe) private static let hostHealthLock = NSLock()
    nonisolated(unsafe) private static var hostHealthTracker = MoviesApiHostHealthTracker()
    nonisolated(unsafe) private static var lastNetworkErrorLogAt: Date = .distantPast

    static func isHostHealthy(_ base: String) -> Bool {
        hostHealthLock.lock()
        defer { hostHealthLock.unlock() }
        return hostHealthTracker.isHealthy(base)
    }

    static func orderedCandidates(primary: String, fallbacks: [String]) -> [String] {
        hostHealthLock.lock()
        defer { hostHealthLock.unlock() }
        return hostHealthTracker.orderedCandidates(primary: primary, fallbacks: fallbacks)
    }

    static func markHostFailed(_ base: String, isPrimary: Bool = false) {
        hostHealthLock.lock()
        defer { hostHealthLock.unlock() }
        hostHealthTracker.recordFailure(host: base, isPrimary: isPrimary)
    }

    static func markHostHealthy(_ base: String) {
        hostHealthLock.lock()
        defer { hostHealthLock.unlock() }
        hostHealthTracker.recordSuccess(host: base)
    }

    /// Сбрасывает отметки о недоступных хостах (например, после смены сети, возврата из фона или VPN),
    /// чтобы приложение не считало рабочий хост «мёртвым» по старой ошибке.
    static func resetHostHealth() {
        hostHealthLock.lock()
        hostHealthTracker.reset()
        hostHealthLock.unlock()

        configLock.lock()
        lastRemoteConfigAttemptDate = nil
        configLock.unlock()
    }

    private static func logNetworkDiagnostic(host: String, endpoint: String, detail: String) {
        let now = Date()
        let shouldLog: Bool = hostHealthLock.withLock {
            if now.timeIntervalSince(lastNetworkErrorLogAt) < 3.0 {
                return false
            }
            lastNetworkErrorLogAt = now
            return true
        }
        guard shouldLog else { return }
        let safeHost = URL(string: host)?.host ?? host
        AppDiagnostics.shared.log("[MoviesApi] \(detail) host=\(safeHost) endpoint=\(endpoint)")
    }

    // MARK: - Remote Config State

    nonisolated(unsafe) static let configLock = NSLock()
    nonisolated(unsafe) static var configTask: Task<Void, Never>?
    static var lastRemoteConfigSuccessDate: Date? {
        get {
            let value = UserDefaults.standard.double(forKey: "sloosh_remote_config_success_ts")
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: "sloosh_remote_config_success_ts")
            } else {
                UserDefaults.standard.removeObject(forKey: "sloosh_remote_config_success_ts")
            }
        }
    }
    /// Не перезагружаем конфиг чаще, чем раз в 5 минут: при блокировках это
    /// превращалось в шторм запросов к GitHub на каждый сетевой сбой.
    static let remoteConfigHealingCooldown: TimeInterval = 300
    /// Даже неудачные попытки не повторяем чаще раза в минуту.
    nonisolated(unsafe) static var lastRemoteConfigAttemptDate: Date?
    static let remoteConfigAttemptCooldown: TimeInterval = 60
    
    /// Активное системное объявление / статус обслуживания (синхронизировано под `configLock`)
    private var _currentNotice: RemoteNotice?
    public var currentNotice: RemoteNotice? {
        MoviesApi.configLock.withLock { _currentNotice }
    }
    private var _lastRemoteConfigCheckDate: Date?
    private let remoteConfigTtl: TimeInterval = 300 // 5 минут кэша между проверками
    
    private let session: URLSession
    private let decoder = JSONDecoder()
    
    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15.0
        config.timeoutIntervalForResource = 30.0
        config.requestCachePolicy = .useProtocolCachePolicy
        self.session = URLSession(configuration: config)
    }

    /// Проверяет удалённый конфиг, если прошло больше 5 минут с последней проверки
    public func loadRemoteConfigIfNeeded() async {
        let now = Date()
        let last = MoviesApi.configLock.withLock { _lastRemoteConfigCheckDate }
        if let last, now.timeIntervalSince(last) < remoteConfigTtl {
            return
        }
        await loadRemoteConfig()
    }

    private static func acquireOrJoinConfigTask(force: Bool) -> Task<Void, Never>? {
        configLock.lock()
        defer { configLock.unlock() }

        if let inFlight = configTask {
            return inFlight
        }

        if !force, let last = lastRemoteConfigSuccessDate,
           Date().timeIntervalSince(last) < remoteConfigHealingCooldown {
            return nil
        }

        if let lastAttempt = lastRemoteConfigAttemptDate,
           Date().timeIntervalSince(lastAttempt) < remoteConfigAttemptCooldown {
            return nil
        }

        lastRemoteConfigAttemptDate = Date()
        let task = Task { await MoviesApi.shared.performRemoteConfigLoad() }
        configTask = task
        return task
    }

    private static func clearConfigTask() {
        configLock.lock()
        defer { configLock.unlock() }
        configTask = nil
    }

    /// Загружает актуальную ссылку на API, картинки, балансер и ключи из GitHub/Pages/jsDelivr (endpoint.json) без обновления приложения
    public func loadRemoteConfig(force: Bool = false) async {
        // Одновременные запросы (старт + сбой + восстановление) ждут одну и ту же загрузку,
        // а частые повторы при недоступном GitHub отсекаются кулдауном.
        guard let task = MoviesApi.acquireOrJoinConfigTask(force: force) else {
            return
        }
        await task.value
    }

    private func performRemoteConfigLoad() async {
        defer {
            MoviesApi.clearConfigTask()
        }

        // Все источники опрашиваются одновременно: один заблокированный хост больше не
        // добавляет seconds к запуску (раньше 3 адреса шли по очереди с таймаутом 6с каждый).
        guard let data = await MoviesApi.fetchRemoteConfigData(),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        MoviesApi.configLock.withLock {
            MoviesApi.lastRemoteConfigSuccessDate = Date()
            self._lastRemoteConfigCheckDate = Date()
        }

        // 1. API Base URL
        if let remoteBase = (json["apiBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remoteBase.isEmpty {
            let cleanBase = remoteBase.hasSuffix("/") ? String(remoteBase.dropLast()) : remoteBase
            if !cleanBase.contains("vercel.app") && MoviesApi.activeBaseURL != cleanBase {
                print("[MoviesApi] Updated activeBaseURL via remote config to: \(cleanBase)")
                MoviesApi.activeBaseURL = cleanBase
            }
        }

        // 2. Images Base URL
        if let remoteImages = (json["imagesBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remoteImages.isEmpty {
            let cleanImages = remoteImages.hasSuffix("/") ? String(remoteImages.dropLast()) : remoteImages
            if !cleanImages.contains("vercel.app") && MoviesApi.activeImagesBaseURL != cleanImages {
                print("[MoviesApi] Updated activeImagesBaseURL via remote config to: \(cleanImages)")
                MoviesApi.activeImagesBaseURL = cleanImages
                await MainActor.run {
                    NotificationCenter.default.post(name: .imagesBaseURLDidChange, object: nil)
                }
            }
        }

        // 3. Fallback URLs (зеркала)
        if let fallbacks = json["fallbackUrls"] as? [String] {
            MoviesApi.fallbackBaseURLs = fallbacks.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        }

        // 4. Balancer Base URL
        if let balancer = (json["balancerBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !balancer.isEmpty {
            let cleanBalancer = balancer.hasSuffix("/") ? String(balancer.dropLast()) : balancer
            if AllohaRepository.activeBalancerBaseURL != cleanBalancer {
                print("[MoviesApi] Updated balancerBaseURL to: \(cleanBalancer)")
                AllohaRepository.activeBalancerBaseURL = cleanBalancer
            }
        }

        // 5. System Notice (объявления / тех. работы)
        if let noticeDict = json["notice"] as? [String: Any],
           let id = noticeDict["id"] as? String,
           let message = noticeDict["message"] as? String {
            let title = noticeDict["title"] as? String
            let type = noticeDict["type"] as? String
            let actionUrl = noticeDict["actionUrl"] as? String
            let notice = RemoteNotice(id: id, title: title, message: message, type: type, actionUrl: actionUrl)
            MoviesApi.configLock.withLock { self._currentNotice = notice }

            let dismissedKey = "sloosh_dismissed_notice_\(id)"
            if !UserDefaults.standard.bool(forKey: dismissedKey) {
                UserDefaults.standard.set(true, forKey: dismissedKey)
                let icon: String
                let color: Color
                switch type {
                case "warning":
                    icon = "exclamationmark.triangle.fill"
                    color = .orange
                case "error", "critical":
                    icon = "xmark.octagon.fill"
                    color = .red
                default:
                    icon = "info.circle.fill"
                    color = Color.slooshAccent
                }
                await MainActor.run {
                    ToastManager.shared.show(
                        title: title ?? "Сообщение системы",
                        subtitle: message,
                        icon: icon,
                        iconColor: color,
                        duration: 8.0
                    )
                }
            }
        } else {
            MoviesApi.configLock.withLock { self._currentNotice = nil }
        }

        // Editorial campaigns are independently decoded: malformed
        // content must never break API/stream endpoint recovery.
        let campaignData = (json["campaigns"] as? [String: Any]).flatMap {
            try? JSONSerialization.data(withJSONObject: $0)
        }
        await MainActor.run {
            RemoteCampaignStore.shared.apply(campaignData)
        }

        Task {
            await MediaOverridesRepository.shared.fetchOverrides()
        }
    }

    /// Гонка источников: берём первый ответивший, а не ждём по очереди все.
    private static func fetchRemoteConfigData() async -> Data? {
        let configURLs = [
            "https://api.slooshapp.ru/endpoint.json",
            "https://sluvskii.github.io/iOS-sloosh/endpoint.json",
            "https://cdn.jsdelivr.net/gh/sluvskii/iOS-sloosh@main/endpoint.json",
            "https://raw.githubusercontent.com/sluvskii/iOS-sloosh/main/endpoint.json"
        ]

        return await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, urlString) in configURLs.enumerated() {
                group.addTask {
                    guard let url = URL(string: urlString) else { return (index, nil) }
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 4
                    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    do {
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse,
                              (200...299).contains(http.statusCode),
                              !data.isEmpty else {
                            return (index, nil)
                        }
                        return (index, data)
                    } catch {
                        return (index, nil)
                    }
                }
            }

            for await result in group {
                if let data = result.1 {
                    group.cancelAll()
                    return data
                }
            }
            return nil
        }
    }

    private func performRequest<T: Codable>(
        endpoint: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        allowSelfHealingRetry: Bool = true
    ) async throws -> T {
        let isCatalogSearch = endpoint == "api/v1/search" || endpoint == "api/v2/search" || endpoint == "api/v1/search/suggestions"
        if isCatalogSearch { try Task.checkCancellation() }
        let searchTrace = String(UUID().uuidString.prefix(8))
        let primaryBase = MoviesApi.activeBaseURL
        let baseCandidates = MoviesApi.orderedCandidates(
            primary: primaryBase,
            fallbacks: MoviesApi.fallbackBaseURLs
        )
        var lastError: Error = NetworkError.timeout
        var shouldTryRemoteConfigHealing = false
        var sawConnectivityFailure = false

        for currentBase in baseCandidates {
            let isPrimary = (currentBase == primaryBase)
            var components = URLComponents(string: "\(currentBase)/\(endpoint)")
            if !queryItems.isEmpty {
                components?.queryItems = queryItems
                if isCatalogSearch { components?.percentEncodedQuery = CatalogSearchRequest.encodedQuery(queryItems) }
            }
            guard let url = components?.url else { continue }
            
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = MoviesApiHostHealthTracker.requestTimeout(isPrimary: isPrimary)
            if let body = body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            // Единственный API-креденшал — Firebase ID токен пользователя (short-lived, авто-refresh).
            // Никаких статических ключей в бинарнике: исходный код ничего не раскрывает.
            if let token = await AuthRepository.shared.ensureFreshToken(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            
            let maxRetries = MoviesApiHostHealthTracker.maxNetworkAttempts(isPrimary: isPrimary)
            
            for attempt in 0..<maxRetries {
                if isCatalogSearch { try Task.checkCancellation() }
                if attempt > 0 {
                    // Короткая пауза перед ретраем на основном хосте (0.35с)
                    let delay = UInt64(350_000_000) * UInt64(1 << (attempt - 1))
                    try await Task.sleep(nanoseconds: delay)
                }
                
                do {
                    let searchStarted = Date()
                    let (data, response) = try await session.data(for: request)
                    
                    guard let httpResponse = response as? HTTPURLResponse else {
                        lastError = NetworkError.serverError(500)
                        continue
                    }
                    
                    if isCatalogSearch {
                        // Deliberately omit query, URL, headers, UID, cursor and
                        // bodies: exported logs must not contain viewing history
                        // or any credentials. The trace links retries only.
                        let elapsed = Int(Date().timeIntervalSince(searchStarted) * 1000)
                        let hasContract = httpResponse.value(forHTTPHeaderField: "X-Search-Contract") != nil
                        AppDiagnostics.shared.log("[CatalogSearch] http trace=\(searchTrace) endpoint=\(endpoint) attempt=\(attempt + 1) status=\(httpResponse.statusCode) ms=\(elapsed) bytes=\(data.count) versioned=\(hasContract)")
                    }
                    // 401 / 403 — ошибка авторизации. Истёкший/отозванный токен либо смена хоста
                    if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                        shouldTryRemoteConfigHealing = true
                        lastError = NetworkError.unauthorized
                        break
                    }
                    
                    // 4xx — не ретраим, это клиентская ошибка
                    if (400...499).contains(httpResponse.statusCode) {
                        if isCatalogSearch, httpResponse.statusCode == 400,
                           let failure = try? self.decoder.decode(CatalogServerError.self, from: data) {
                            throw failure
                        }
                        throw NetworkError.serverError(httpResponse.statusCode)
                    }
                    
                    // 5xx — пробуем повторить
                    if !(200...299).contains(httpResponse.statusCode) {
                        lastError = NetworkError.serverError(httpResponse.statusCode)
                        MoviesApi.logNetworkDiagnostic(host: currentBase, endpoint: endpoint, detail: "http_\(httpResponse.statusCode)")
                        continue
                    }
                    
                    // Успешный ответ! Отмечаем хост здоровым, но не перезаписываем primaryBase
                    // временным резервным зеркалом (его меняет только endpoint.json).
                    MoviesApi.markHostHealthy(currentBase)
                    if MoviesApiHostHealthTracker.shouldPersistActiveBase(succeededHost: currentBase, currentActiveBase: MoviesApi.activeBaseURL) {
                        MoviesApi.activeBaseURL = currentBase
                    }
                    let decoded = try self.decoder.decode(T.self, from: data)
                    if isCatalogSearch, let envelope = decoded as? ApiEnvelope<MediaResponse>, let page = envelope.data {
                        AppDiagnostics.shared.log("[CatalogSearch] decoded trace=\(searchTrace) items=\(page.allItems.count) page=\(page.page ?? 1) pages=\(page.effectiveTotalPages) cursor=\(page.nextCursor != nil) corrected=\(page.query?.corrected == true)")
                    }
                    return decoded
                } catch let error as CatalogServerError {
                    throw error
                } catch let error as NetworkError {
                    if case .unauthorized = error {
                        shouldTryRemoteConfigHealing = true
                        lastError = error
                        break
                    }
                    throw error
                } catch let urlError as URLError {
                    if urlError.code == .cancelled {
                        throw URLError(.cancelled)
                    }
                    lastError = (urlError.code == .timedOut) ? NetworkError.timeout : NetworkError.noInternetConnection
                    if attempt + 1 < maxRetries {
                        MoviesApi.logNetworkDiagnostic(
                            host: currentBase,
                            endpoint: endpoint,
                            detail: "retry_url_err=\(urlError.code.rawValue)"
                        )
                        continue
                    }
                    MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary)
                    sawConnectivityFailure = true
                    MoviesApi.logNetworkDiagnostic(
                        host: currentBase,
                        endpoint: endpoint,
                        detail: "url_err=\(urlError.code.rawValue)"
                    )
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    print("Decoding error: \(error)")
                    throw NetworkError.decodingError
                }
            }
            if shouldTryRemoteConfigHealing {
                break
            }
        }
        
        // Self-Healing: если все кандидаты упали или получен 401/403, пробуем один раз
        // принудительно обновить Firebase-токен (401 — истёкший токен) и remote config
        // (сменившиеся хосты), после чего повторить запрос. Секретов в endpoint.json больше нет:
        // remote config отвечает только за хосты/объявления/кампании.
        // Если упала именно сеть (а не авторизация), обновлять конфиг из GitHub бессмысленно:
        // это лишние секунды ожидания на заблокированном канале.
        let hasFreshConfig = (Date().timeIntervalSince(MoviesApi.lastRemoteConfigSuccessDate ?? .distantPast) < MoviesApi.remoteConfigHealingCooldown)
        if allowSelfHealingRetry && (shouldTryRemoteConfigHealing || (!sawConnectivityFailure && !hasFreshConfig)) {
            let previousBase = MoviesApi.activeBaseURL
            let previousFallbacks = MoviesApi.fallbackBaseURLs

            if shouldTryRemoteConfigHealing {
                // Принудительный refresh пользовательского токена — единственное авторизационное лечение
                _ = await AuthRepository.shared.ensureFreshToken(force: true)
            }

            await loadRemoteConfig(force: !hasFreshConfig)

            let configChanged = (MoviesApi.activeBaseURL != previousBase) ||
                                (MoviesApi.fallbackBaseURLs != previousFallbacks)

            if configChanged || shouldTryRemoteConfigHealing {
                #if DEBUG
                print("[MoviesApi] Self-healing triggered: \(shouldTryRemoteConfigHealing ? "auth refreshed" : "config updated"), retrying request to \(endpoint)...")
                #endif
                return try await performRequest(
                    endpoint: endpoint,
                    method: method,
                    queryItems: queryItems,
                    body: body,
                    allowSelfHealingRetry: false
                )
            }
        }

        throw lastError
    }
    
    func getPopularMovies(page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/movies/popular", queryItems: [URLQueryItem(name: "page", value: String(page))])
    }
    
    func getTopMovies(page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/movies/top-rated", queryItems: [URLQueryItem(name: "page", value: String(page))])
    }
    
    func getTopTv(page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/tv/top-rated", queryItems: [URLQueryItem(name: "page", value: String(page))])
    }
    
    func getPopularTv(page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/tv/popular", queryItems: [URLQueryItem(name: "page", value: String(page))])
    }
    
    func getCartoons(page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/cartoons", queryItems: [URLQueryItem(name: "page", value: String(page))])
    }

    func getAnime(page: Int = 1, order: String? = nil) async throws -> ApiEnvelope<MediaResponse> {
        var queryItems = [URLQueryItem(name: "page", value: String(page))]
        if let order = order, !order.isEmpty {
            queryItems.append(URLQueryItem(name: "order", value: order))
        }
        return try await performRequest(endpoint: "api/v1/anime", queryItems: queryItems)
    }

    func getTrending(page: Int = 1, window: String = "week") async throws -> ApiEnvelope<MediaResponse> {
        var queryItems = [URLQueryItem(name: "page", value: String(page))]
        if !window.isEmpty {
            queryItems.append(URLQueryItem(name: "window", value: window))
        }
        return try await performRequest(endpoint: "api/v1/trending", queryItems: queryItems)
    }
    
    func getDetails(id: String, type: String? = nil) async throws -> ApiEnvelope<MediaDetailsDto> {
        let cleanId = id.replacingOccurrences(of: "tv_", with: "").replacingOccurrences(of: "movie_", with: "")
        let inferredType = type ?? (id.hasPrefix("tv_") ? "tv" : (id.hasPrefix("movie_") ? "movie" : nil))
        
        let endpoint: String
        if inferredType == "tv" {
            endpoint = "api/v2/tv/\(cleanId)"
        } else {
            endpoint = "api/v2/movie/\(cleanId)"
        }
        
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "v", value: "6")
        ]
        if let t = inferredType {
            queryItems.append(URLQueryItem(name: "type", value: t))
        }
        
        return try await performRequest(endpoint: endpoint, queryItems: queryItems)
    }
    
    func getMediaImages(id: String, type: String? = nil) async throws -> ApiEnvelope<MediaImagesResponseDto> {
        let cleanId = id.replacingOccurrences(of: "tv_", with: "").replacingOccurrences(of: "movie_", with: "")
        let inferredType = type ?? (id.hasPrefix("tv_") ? "tv" : (id.hasPrefix("movie_") ? "movie" : nil))
        
        let endpoint: String
        if inferredType == "tv" {
            endpoint = "api/v1/tv/\(cleanId)/images"
        } else if inferredType == "movie" {
            endpoint = "api/v1/movie/\(cleanId)/images"
        } else {
            endpoint = "api/v1/media/\(cleanId)/images"
        }
        
        var queryItems: [URLQueryItem] = []
        if let t = inferredType {
            queryItems.append(URLQueryItem(name: "type", value: t))
        }
        return try await performRequest(endpoint: endpoint, queryItems: queryItems)
    }
    
    func getSeason(id: String, season: Int) async throws -> ApiEnvelope<TvSeasonDto> {
        return try await performRequest(endpoint: "api/v1/tv/\(id)/season/\(season)")
    }
    
    func getEpisodeDetails(id: String, season: Int, episode: Int) async throws -> ApiEnvelope<TvEpisodeDetailsDto> {
        return try await performRequest(endpoint: "api/v1/tv/\(id)/season/\(season)/episode/\(episode)")
    }

    func getPersonDetails(id: Int) async throws -> ApiEnvelope<PersonDetailsDto> {
        return try await performRequest(endpoint: "api/v2/person/\(id)")
    }
    
    func searchMovies(query: String, page: Int = 1, filters: SearchFilters = SearchFilters(), cursor: String? = nil) async throws -> ApiEnvelope<MediaResponse> {
        try await performRequest(endpoint: "api/v1/search",
            queryItems: CatalogSearchRequest.items(query: query, filters: filters, page: page, cursor: cursor))
    }

    func searchSuggestions(query: String) async throws -> [CatalogSearchSuggestion] {
        let response: ApiEnvelope<SearchSuggestionsResponse> = try await performRequest(
            endpoint: "api/v1/search/suggestions",
            queryItems: [URLQueryItem(name: "query", value: CatalogSearchQuery.text(query)), URLQueryItem(name: "limit", value: "8")])
        guard response.success != false, response.status != "error", let data = response.data else { throw CatalogSearchError.invalidResponse }
        return CatalogSearchSuggestion.fromServer(data)
    }

    func discoverMovies(filters: SearchFilters, page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        try await searchMovies(query: "", page: page, filters: filters)
    }

    // MARK: - Categories & Collections (feat/ts-migration)

    func getCategories() async throws -> ApiEnvelope<[CategorySectionDto]> {
        return try await performRequest(endpoint: "api/v1/categories")
    }

    func getCollection(id: String, page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        let queryItems = [
            URLQueryItem(name: "page", value: String(page))
        ]
        return try await performRequest(endpoint: "api/v1/collection/\(id)", queryItems: queryItems)
    }

    func getRelatedByStudio(type: String, id: String, page: Int = 1) async throws -> ApiEnvelope<RelatedStudioResponse> {
        let cleanType = (type.lowercased().contains("tv") || type.lowercased().contains("serial")) ? "tv" : "movie"
        let cleanId = id.replacingOccurrences(of: "kp_", with: "")
        let queryItems = [
            URLQueryItem(name: "page", value: String(page))
        ]
        return try await performRequest(endpoint: "api/v1/media/\(cleanType)/\(cleanId)/related/studio", queryItems: queryItems)
    }

    func getMovieCollection(id: String) async throws -> ApiEnvelope<MovieCollectionDto> {
        let cleanId = id.replacingOccurrences(of: "kp_", with: "")
        return try await performRequest(endpoint: "api/v1/media/movie/\(cleanId)/collection")
    }

    func getRelatedByCast(type: String, id: String, page: Int = 1) async throws -> ApiEnvelope<MediaResponse> {
        let cleanType = (type.lowercased().contains("tv") || type.lowercased().contains("serial")) ? "tv" : "movie"
        let cleanId = id.replacingOccurrences(of: "kp_", with: "")
        let queryItems = [
            URLQueryItem(name: "page", value: String(page))
        ]
        return try await performRequest(endpoint: "api/v1/media/\(cleanType)/\(cleanId)/related/cast", queryItems: queryItems)
    }

    enum AllohaProxyLookupResult: Sendable {
        case success(Data)
        case notFound
        case unavailable
    }

    /// Прокси-запрос каталога Alloha через sloosh-api: клиент вообще не получает и не хранит токены балансера.
    func lookupAllohaCatalog(params: [String: String], allowAuthRetry: Bool = true) async -> AllohaProxyLookupResult {
        let primaryBase = MoviesApi.activeBaseURL
        let baseCandidates = MoviesApi.orderedCandidates(
            primary: primaryBase,
            fallbacks: MoviesApi.fallbackBaseURLs
        )
        let queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }

        var sawAuthError = false

        for currentBase in baseCandidates {
            let isPrimary = (currentBase == primaryBase)
            guard var components = URLComponents(string: "\(currentBase)/api/v1/streams/alloha") else { continue }
            components.queryItems = queryItems
            guard let url = components.url else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = isPrimary ? 8.0 : 5.0
            if let token = await AuthRepository.shared.ensureFreshToken(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }

            let maxAttempts = MoviesApiHostHealthTracker.maxNetworkAttempts(isPrimary: isPrimary)
            for attempt in 0..<maxAttempts {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                do {
                    let (data, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse else { continue }

                    if http.statusCode == 200 {
                        MoviesApi.markHostHealthy(currentBase)
                        return .success(data)
                    }
                    if http.statusCode == 404 {
                        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let msg = json["message"] as? String,
                           msg.contains("Route ") {
                            return .unavailable
                        }
                        return .notFound
                    }
                    if http.statusCode == 401 || http.statusCode == 403 {
                        sawAuthError = true
                        break
                    }
                    if http.statusCode == 400 || http.statusCode == 429 {
                        return .unavailable
                    }
                } catch let urlError as URLError {
                    if urlError.code == .cancelled { return .unavailable }
                    if attempt + 1 < maxAttempts {
                        continue
                    }
                    MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary)
                    MoviesApi.logNetworkDiagnostic(
                        host: currentBase,
                        endpoint: "api/v1/streams/alloha",
                        detail: "url_err=\(urlError.code.rawValue)"
                    )
                } catch {
                    break
                }
            }
            if sawAuthError {
                break
            }
        }

        if sawAuthError && allowAuthRetry {
            _ = await AuthRepository.shared.ensureFreshToken(force: true)
            return await lookupAllohaCatalog(params: params, allowAuthRetry: false)
        }

        return .unavailable
    }

    func getStreamTokens() async throws -> [String] {
        let envelope: ApiEnvelope<StreamConfigDto> = try await performRequest(endpoint: "api/v1/config/streams")
        return envelope.data?.tokens ?? []
    }

    func fetchCollapsStream(
        kpId: Int? = nil,
        imdbId: String? = nil,
        title: String? = nil,
        isTv: Bool? = nil
    ) async throws -> ApiEnvelope<CollapsStreamResponseDto> {
        var queryItems: [URLQueryItem] = []
        if let kp = kpId, kp > 0 {
            queryItems.append(URLQueryItem(name: "kp", value: String(kp)))
        }
        if let imdb = imdbId?.trimmingCharacters(in: .whitespacesAndNewlines), !imdb.isEmpty {
            queryItems.append(URLQueryItem(name: "imdb", value: imdb))
        }
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            queryItems.append(URLQueryItem(name: "title", value: t))
        }
        if let isTv = isTv {
            queryItems.append(URLQueryItem(name: "isTv", value: isTv ? "true" : "false"))
        }
        return try await performRequest(endpoint: "api/v1/streams/collaps", queryItems: queryItems)
    }

    func fetchScraper(id: String) async throws -> ApiEnvelope<RemoteScraperDto> {
        return try await performRequest(endpoint: "api/v1/scrapers/\(id)")
    }

    // MARK: - Media Artwork Overrides (Admin & Dynamic Sync)

    func getMediaOverrides() async throws -> ApiEnvelope<[String: MediaArtworkOverride]> {
        let ts = Int(Date().timeIntervalSince1970)
        return try await performRequest(
            endpoint: "api/v1/admin/overrides",
            queryItems: [URLQueryItem(name: "_t", value: String(ts))]
        )
    }

    func saveMediaOverride(_ override: MediaArtworkOverride) async throws -> ApiEnvelope<MediaArtworkOverride> {
        let body = try JSONEncoder().encode(override)
        return try await performRequest(
            endpoint: "api/v1/admin/overrides",
            method: "POST",
            body: body
        )
    }

    func deleteMediaOverride(id: String) async throws -> ApiEnvelope<[String: Bool]> {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await performRequest(
            endpoint: "api/v1/admin/overrides/\(cleanId)",
            method: "DELETE"
        )
    }
}

struct StreamConfigDto: Codable {
    let tokens: [String]
}

