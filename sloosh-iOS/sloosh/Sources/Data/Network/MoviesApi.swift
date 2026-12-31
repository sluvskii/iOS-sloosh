import Foundation
import SwiftUI

public extension Notification.Name {
    static let imagesBaseURLDidChange = Notification.Name("sloosh_images_base_url_did_change")
    static let apiBaseURLDidChange = Notification.Name("sloosh_api_base_url_did_change")
    static let networkGatewayDidRecover = Notification.Name("sloosh_network_gateway_did_recover")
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
    private static let defaultBaseURL = MoviesApiBootstrapPolicy.defaultBaseURL
    private static let userDefaultsKey = "sloosh_cached_api_base_url"
    private static let fallbackUrlsKey = "sloosh_cached_fallback_urls"
    private static let primaryGatewayMigratedKey = "sloosh_primary_gateway_migrated_v2"

    /// Текущий активный базовый URL бэкенда (кэшируется в UserDefaults)
    public static var activeBaseURL: String {
        get {
            let cached = UserDefaults.standard.string(forKey: userDefaultsKey)
            let migrated = UserDefaults.standard.bool(forKey: primaryGatewayMigratedKey)
            let migratedBase = MoviesApiBootstrapPolicy.sanitizeCachedBaseURL(cached, hasMigratedToPrimary: migrated)
            return MoviesApiTrustedOriginPolicy.canonicalBaseURL(migratedBase) ?? defaultBaseURL
        }
        set {
            if let clean = MoviesApiTrustedOriginPolicy.canonicalBaseURL(newValue), !clean.contains("vercel.app") {
                UserDefaults.standard.set(clean, forKey: userDefaultsKey)
            }
        }
    }

    private static let imagesUserDefaultsKey = "sloosh_cached_images_base_url"

    /// Текущий активный базовый URL для картинок (управляется через endpoint.json, кэшируется в UserDefaults)
    public static var activeImagesBaseURL: String {
        get {
            let cached = UserDefaults.standard.string(forKey: imagesUserDefaultsKey)
            let migrated = UserDefaults.standard.bool(forKey: primaryGatewayMigratedKey)
            return MoviesApiBootstrapPolicy.sanitizeCachedBaseURL(
                cached,
                hasMigratedToPrimary: migrated,
                defaultBase: activeBaseURL
            )
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            if !clean.isEmpty && !clean.contains("vercel.app") {
                UserDefaults.standard.set(clean, forKey: imagesUserDefaultsKey)
            }
        }
    }

    /// Резервные URL бэкенда (зеркала)
    public static var fallbackBaseURLs: [String] {
        get {
            if let stored = UserDefaults.standard.stringArray(forKey: fallbackUrlsKey) {
                return stored
            }
            return ["https://api-sloosh.vercel.app", "https://api.sloosh.workers.dev"]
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
    nonisolated(unsafe) private static var primaryWasMarkedUnhealthy = false
    nonisolated(unsafe) private static var notifiedFallbackRecoveryForOutage = false
    nonisolated(unsafe) private static var lastRecoveryBroadcastAt: Date = .distantPast
    nonisolated(unsafe) private static var primaryRecoveryProbeTask: Task<Void, Never>?
    nonisolated(unsafe) private static var primaryRecoveryProbeCount = 0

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

    static func isPrimaryGatewayOrigin(_ origin: String) -> Bool {
        let clean = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
        guard !clean.isEmpty else { return false }
        return clean == activeBaseURL || clean == activeImagesBaseURL || clean == defaultBaseURL
    }

    static func allKnownGatewayHosts() -> Set<String> {
        let origins = [activeBaseURL, activeImagesBaseURL, defaultBaseURL] + fallbackBaseURLs
        return Set(origins.compactMap { URL(string: $0)?.host?.lowercased() })
    }

    static func orderedImageCandidateBases(primaryImagesBase: String = activeImagesBaseURL) -> [String] {
        let raw = MoviesApiBootstrapPolicy.candidateBaseURLs(
            primary: primaryImagesBase,
            fallbacks: fallbackBaseURLs,
            defaultBase: defaultBaseURL,
            isOffline: !NetworkMonitor.currentProfileSnapshot.isOnline
        )
        return orderedCandidates(primary: raw.first ?? primaryImagesBase, fallbacks: Array(raw.dropFirst()))
    }

    static func markHostFailed(_ base: String, isPrimary: Bool = false) {
        let shouldScheduleProbe: Bool = hostHealthLock.withLock {
            hostHealthTracker.recordFailure(host: base, isPrimary: isPrimary)
            if isPrimary && hostHealthTracker.hasActiveCooldown(for: base) {
                primaryWasMarkedUnhealthy = true
                return primaryRecoveryProbeTask == nil
                    && primaryRecoveryProbeCount < 12
                    && NetworkMonitor.currentProfileSnapshot.isOnline
            }
            return false
        }
        if shouldScheduleProbe {
            schedulePrimaryRecoveryProbe(for: base)
        }
    }

    static func markHostHealthy(_ base: String) {
        let isPrimary = isPrimaryGatewayOrigin(base)
        let shouldBroadcast: Bool = hostHealthLock.withLock {
            let recoveredFromCooldown = hostHealthTracker.recordSuccessReportingRecovery(host: base)
            let now = Date()
            if isPrimary {
                let hadOutage = recoveredFromCooldown || primaryWasMarkedUnhealthy
                primaryWasMarkedUnhealthy = false
                notifiedFallbackRecoveryForOutage = false
                primaryRecoveryProbeCount = 0
                primaryRecoveryProbeTask?.cancel()
                primaryRecoveryProbeTask = nil
                guard hadOutage, now.timeIntervalSince(lastRecoveryBroadcastAt) >= 2.0 else {
                    return false
                }
                lastRecoveryBroadcastAt = now
                return true
            } else if primaryWasMarkedUnhealthy && !notifiedFallbackRecoveryForOutage {
                notifiedFallbackRecoveryForOutage = true
                guard now.timeIntervalSince(lastRecoveryBroadcastAt) >= 2.0 else {
                    return false
                }
                lastRecoveryBroadcastAt = now
                return true
            }
            return false
        }
        if shouldBroadcast {
            Task { @MainActor in
                NotificationCenter.default.post(name: .networkGatewayDidRecover, object: nil)
            }
        }
    }

    /// Сбрасывает отметки о недоступных хостах (например, после смены сети, возврата из фона или VPN),
    /// чтобы приложение не считало рабочий хост «мёртвым» по старой ошибке.
    static func resetHostHealth() {
        let shouldBroadcast: Bool = hostHealthLock.withLock {
            let hadOutage = hostHealthTracker.resetReportingOutage() || primaryWasMarkedUnhealthy
            primaryWasMarkedUnhealthy = false
            notifiedFallbackRecoveryForOutage = false
            primaryRecoveryProbeCount = 0
            primaryRecoveryProbeTask?.cancel()
            primaryRecoveryProbeTask = nil
            let now = Date()
            guard hadOutage,
                  NetworkMonitor.currentProfileSnapshot.isOnline,
                  now.timeIntervalSince(lastRecoveryBroadcastAt) >= 2.0 else {
                return false
            }
            lastRecoveryBroadcastAt = now
            return true
        }

        configLock.lock()
        lastRemoteConfigAttemptDate = nil
        configLock.unlock()

        if shouldBroadcast {
            Task { @MainActor in
                NotificationCenter.default.post(name: .networkGatewayDidRecover, object: nil)
            }
        }
    }

    private static func schedulePrimaryRecoveryProbe(for primaryBase: String) {
        let probeDelaySeconds: TimeInterval = hostHealthLock.withLock {
            primaryRecoveryProbeCount += 1
            // Probe sooner after the first blip (10s -> 25s -> 45s) so a brief cellular hiccup
            // restores api.slooshapp.ru quickly instead of stranding requests on blocked fallbacks.
            switch primaryRecoveryProbeCount {
            case 1: return 10.0
            case 2: return 25.0
            default: return 45.0
            }
        }
        let task = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(probeDelaySeconds * 1_000_000_000))
            hostHealthLock.withLock {
                primaryRecoveryProbeTask = nil
            }
            guard !Task.isCancelled, NetworkMonitor.currentProfileSnapshot.isOnline else { return }
            let targetBase = activeBaseURL.isEmpty ? primaryBase : activeBaseURL
            guard let url = URL(string: "\(targetBase)/health") else { return }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
            req.httpMethod = "GET"
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   MoviesApiHostHealthTracker.isHealthyProbeResponse(data) {
                    MoviesApi.markHostHealthy(targetBase)
                    return
                }
            } catch {
                if (error as? URLError)?.code == .cancelled { return }
            }
            if !Task.isCancelled && NetworkMonitor.currentProfileSnapshot.isOnline {
                MoviesApi.markHostFailed(targetBase, isPrimary: true)
            }
        }
        hostHealthLock.withLock {
            primaryRecoveryProbeTask?.cancel()
            primaryRecoveryProbeTask = task
        }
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
        self.session = URLSession(configuration: config, delegate: MoviesApiBearerRedirectDelegate(), delegateQueue: nil)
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

        let needsMigration = !UserDefaults.standard.bool(forKey: primaryGatewayMigratedKey)
        if !force, !needsMigration, let last = lastRemoteConfigSuccessDate,
           Date().timeIntervalSince(last) < remoteConfigHealingCooldown {
            return nil
        }

        let attemptCooldown: TimeInterval = force ? 15 : remoteConfigAttemptCooldown
        if let lastAttempt = lastRemoteConfigAttemptDate,
           Date().timeIntervalSince(lastAttempt) < attemptCooldown {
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

        // Приоритет — наш основной VPS; резервные CDN подключаются со смещением 250мс,
        // а любой HTML/битый 200 ответ отклоняется валидатором схемы ДО отмены остальных задач.
        guard let data = await MoviesApi.fetchRemoteConfigData(),
              let json = MoviesApiBootstrapPolicy.validatedRemoteConfigJSON(from: data) else {
            return
        }

        let previousEffectiveBase = MoviesApi.activeBaseURL
        let previousEffectiveImages = MoviesApi.activeImagesBaseURL

        MoviesApi.configLock.withLock {
            MoviesApi.lastRemoteConfigSuccessDate = Date()
            self._lastRemoteConfigCheckDate = Date()
        }

        // 1. API Base URL (persisted unconditionally so legacy workers.dev entries in UserDefaults
        // are rewritten before flipping primaryGatewayMigratedKey)
        if let remoteBase = json["apiBaseUrl"] as? String,
           let cleanBase = MoviesApiTrustedOriginPolicy.canonicalBaseURL(remoteBase) {
            if !cleanBase.contains("vercel.app") {
                MoviesApi.activeBaseURL = cleanBase
                if previousEffectiveBase != cleanBase {
                    print("[MoviesApi] Updated activeBaseURL via remote config to: \(cleanBase)")
                    MoviesApi.resetHostHealth()
                    await MainActor.run {
                        NotificationCenter.default.post(name: .apiBaseURLDidChange, object: nil)
                    }
                }
            }
        }

        // 2. Images Base URL (if omitted in remote config, clear any legacy workers.dev/vercel.app
        // override before flipping the migration flag so images inherit activeBaseURL)
        if let remoteImages = (json["imagesBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remoteImages.isEmpty {
            let cleanImages = remoteImages.hasSuffix("/") ? String(remoteImages.dropLast()) : remoteImages
            if !cleanImages.contains("vercel.app") {
                MoviesApi.activeImagesBaseURL = cleanImages
            }
        } else if let storedImages = UserDefaults.standard.string(forKey: MoviesApi.imagesUserDefaultsKey),
                  storedImages.contains("api.sloosh.workers.dev") || storedImages.contains("vercel.app") {
            UserDefaults.standard.removeObject(forKey: MoviesApi.imagesUserDefaultsKey)
        }

        // Flip migration flag only AFTER persisting fresh base/image hosts to avoid race reversion
        UserDefaults.standard.set(true, forKey: MoviesApi.primaryGatewayMigratedKey)

        let updatedEffectiveImages = MoviesApi.activeImagesBaseURL
        if previousEffectiveImages != updatedEffectiveImages {
            print("[MoviesApi] Updated activeImagesBaseURL via remote config to: \(updatedEffectiveImages)")
            await MainActor.run {
                NotificationCenter.default.post(name: .imagesBaseURLDidChange, object: nil)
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

        // MediaOverridesRepository manages its own realtime SSE stream and cooldown.
    }

    /// Гонка источников с форой 250мс для основного VPS и строгой JSON-валидацией до отмены остальных:
    /// HTML-заглушки провайдера и устаревшие CDN не могут выиграть гонку у живого api.slooshapp.ru.
    private static func fetchRemoteConfigData() async -> Data? {
        let configURLs = [
            "https://api.slooshapp.ru/endpoint.json",
            "https://sluvskii.github.io/iOS-sloosh/endpoint.json",
            "https://raw.githubusercontent.com/sluvskii/iOS-sloosh/main/endpoint.json",
            "https://cdn.jsdelivr.net/gh/sluvskii/iOS-sloosh@main/endpoint.json"
        ]

        return await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, urlString) in configURLs.enumerated() {
                group.addTask {
                    if index > 0 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        if Task.isCancelled { return (index, nil) }
                    }
                    guard let url = URL(string: urlString) else { return (index, nil) }
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 4
                    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    do {
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse,
                              (200...299).contains(http.statusCode),
                              MoviesApiBootstrapPolicy.validatedRemoteConfigJSON(from: data) != nil else {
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
        ignoreCache: Bool = false,
        allowSelfHealingRetry: Bool = true
    ) async throws -> T {
        let isCatalogSearch = endpoint == "api/v1/search" || endpoint == "api/v2/search" || endpoint == "api/v1/search/suggestions"
        if isCatalogSearch { try Task.checkCancellation() }
        let kpContract = CatalogKPDataContract(endpoint: endpoint, method: method)
        var effectiveQueryItems = queryItems
        if kpContract != nil {
            // Differentiate the new contract from stale CDN responses before
            // checking the authoritative header on every returning mirror.
            effectiveQueryItems.removeAll { $0.name == CatalogKPDataContract.queryName }
            effectiveQueryItems.append(URLQueryItem(name: CatalogKPDataContract.queryName,
                                                    value: CatalogKPDataContract.version))
        }
        let searchTrace = String(UUID().uuidString.prefix(8))
        let primaryBase = MoviesApi.activeBaseURL
        let rawCandidates = MoviesApiTrustedOriginPolicy.authenticatedCandidateBaseURLs(
            primary: primaryBase,
            fallbacks: MoviesApi.fallbackBaseURLs,
            isOffline: !NetworkMonitor.currentProfileSnapshot.isOnline
        )
        let baseCandidates = MoviesApi.orderedCandidates(
            primary: rawCandidates.first ?? primaryBase,
            fallbacks: Array(rawCandidates.dropFirst())
        )
        var lastError: Error = NetworkError.timeout
        var shouldTryRemoteConfigHealing = false

        for (candidateIndex, currentBase) in baseCandidates.enumerated() {
            let isPrimary = (currentBase == primaryBase || currentBase == MoviesApi.defaultBaseURL)
            let hasHealthyFallback = (candidateIndex + 1) < baseCandidates.count
            var components = URLComponents(string: "\(currentBase)/\(endpoint)")
            if !effectiveQueryItems.isEmpty {
                components?.queryItems = effectiveQueryItems
                if isCatalogSearch { components?.percentEncodedQuery = CatalogSearchRequest.encodedQuery(queryItems) }
            }
            guard let url = components?.url, MoviesApiTrustedOriginPolicy.isTrustedAPIRequest(url) else { continue }
            
            var request = URLRequest(url: url)
            request.httpMethod = method
            if ignoreCache {
                request.cachePolicy = .reloadIgnoringLocalCacheData
            }
            request.timeoutInterval = isPrimary
                ? NetworkMonitor.currentAdaptivePolicySnapshot.requestTimeoutInterval
                : MoviesApiHostHealthTracker.requestTimeout(isPrimary: false)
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
                        if kpContract != nil { break }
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
                    // Old mirrors/CDN can answer with the wrong numeric title
                    // or a spurious 404. Reject an unverified response only for
                    // the explicit-KP data contract and try the next candidate.
                    // A missing marker says nothing about normal numeric routes.
                    if let kpContract, !(500...599).contains(httpResponse.statusCode),
                       !kpContract.acceptsMarker(httpResponse.value(forHTTPHeaderField: CatalogKPDataContract.header)) {
                        lastError = NetworkError.serverError(502)
                        break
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
                        if MoviesApiHostHealthTracker.shouldRecordGatewayFailure(
                            method: method, status: httpResponse.statusCode, attemptsRemaining: maxRetries - attempt - 1
                        ) {
                            MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary)
                        }
                        lastError = NetworkError.serverError(httpResponse.statusCode)
                        MoviesApi.logNetworkDiagnostic(host: currentBase, endpoint: endpoint, detail: "http_\(httpResponse.statusCode)")
                        continue
                    }
                    
                    let decoded: T
                    do {
                        decoded = try self.decoder.decode(T.self, from: data)
                    } catch {
                        try Task.checkCancellation()
                        if kpContract != nil {
                            lastError = NetworkError.decodingError
                            break
                        }
                        guard MoviesApiHostHealthTracker.shouldFailOverAfterDecodeFailure(method: method, data: data) else {
                            throw NetworkError.decodingError
                        }
                        lastError = NetworkError.decodingError
                        MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary)
                        MoviesApi.logNetworkDiagnostic(host: currentBase, endpoint: endpoint, detail: "invalid_json")
                        break
                    }
                    // Validate the attested details before accepting a host.
                    // This also permits a good mirror after a malformed or
                    // mismatched successful response on another one.
                    if let kpContract, kpContract.isDetails {
                        guard let details = (decoded as? ApiEnvelope<MediaDetailsDto>)?.data,
                              CatalogKPIdentityPolicy.acceptsDetails(requestID: kpContract.requestID,
                                                                    detailID: details.id,
                                                                    externalKP: details.externalIds?.kp,
                                                                    idsKP: details.ids?.kp) else {
                            lastError = NetworkError.decodingError
                            break
                        }
                    }

                    // Успешный ответ! Отмечаем хост здоровым, но не перезаписываем primaryBase
                    // временным резервным зеркалом (его меняет только endpoint.json).
                    MoviesApi.markHostHealthy(currentBase)
                    if MoviesApiHostHealthTracker.shouldPersistActiveBase(succeededHost: currentBase, currentActiveBase: MoviesApi.activeBaseURL) {
                        MoviesApi.activeBaseURL = currentBase
                    }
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
                    if attempt + 1 < maxRetries,
                       !MoviesApiHostHealthTracker.shouldFailOverImmediately(for: urlError, hasHealthyFallback: hasHealthyFallback) {
                        MoviesApi.logNetworkDiagnostic(
                            host: currentBase,
                            endpoint: endpoint,
                            detail: "retry_url_err=\(urlError.code.rawValue)"
                        )
                        continue
                    }
                    MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary)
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
        
        // Self-Healing: если получен 401/403 (истёкший токен), сменился активный шлюз пока шёл запрос,
        // либо при сетевой ошибке онлайн конфиг устарел — обновляем токен/endpoint.json и повторяем 1 раз.
        let hasFreshConfig = (Date().timeIntervalSince(MoviesApi.lastRemoteConfigSuccessDate ?? .distantPast) < MoviesApi.remoteConfigHealingCooldown)
        let baseChangedWhileInFlight = (MoviesApi.activeBaseURL != primaryBase)
        let canHealViaRemoteConfig = (!hasFreshConfig && NetworkMonitor.currentProfileSnapshot.isOnline)
        if allowSelfHealingRetry && (shouldTryRemoteConfigHealing || baseChangedWhileInFlight || canHealViaRemoteConfig) {
            let previousBase = MoviesApi.activeBaseURL
            let previousFallbacks = MoviesApi.fallbackBaseURLs

            if shouldTryRemoteConfigHealing {
                // Принудительный refresh пользовательского токена — единственное авторизационное лечение
                _ = await AuthRepository.shared.ensureFreshToken(force: true)
            }

            if !hasFreshConfig || shouldTryRemoteConfigHealing {
                await loadRemoteConfig(force: !hasFreshConfig)
            }

            let configChanged = (MoviesApi.activeBaseURL != previousBase) ||
                                (MoviesApi.fallbackBaseURLs != previousFallbacks)

            if configChanged || baseChangedWhileInFlight || shouldTryRemoteConfigHealing {
                #if DEBUG
                print("[MoviesApi] Self-healing triggered: \(shouldTryRemoteConfigHealing ? "auth refreshed" : "config updated"), retrying request to \(endpoint)...")
                #endif
                return try await performRequest(
                    endpoint: endpoint,
                    method: method,
                    queryItems: queryItems,
                    body: body,
                    ignoreCache: ignoreCache,
                    allowSelfHealingRetry: false
                )
            }
        }

        throw lastError
    }
    
    func getPopularMovies(page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/movies/popular", queryItems: [URLQueryItem(name: "page", value: String(page))], ignoreCache: ignoreCache)
    }
    
    func getTopMovies(page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/movies/top-rated", queryItems: [URLQueryItem(name: "page", value: String(page))], ignoreCache: ignoreCache)
    }
    
    func getTopTv(page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/tv/top-rated", queryItems: [URLQueryItem(name: "page", value: String(page))], ignoreCache: ignoreCache)
    }
    
    func getPopularTv(page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/tv/popular", queryItems: [URLQueryItem(name: "page", value: String(page))], ignoreCache: ignoreCache)
    }
    
    func getCartoons(page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        return try await performRequest(endpoint: "api/v1/cartoons", queryItems: [URLQueryItem(name: "page", value: String(page))], ignoreCache: ignoreCache)
    }

    func getAnime(page: Int = 1, order: String? = nil, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        var queryItems = [URLQueryItem(name: "page", value: String(page))]
        if let order = order, !order.isEmpty {
            queryItems.append(URLQueryItem(name: "order", value: order))
        }
        return try await performRequest(endpoint: "api/v1/anime", queryItems: queryItems, ignoreCache: ignoreCache)
    }

    func getTrending(page: Int = 1, window: String = "week", ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        var queryItems = [URLQueryItem(name: "page", value: String(page))]
        if !window.isEmpty {
            queryItems.append(URLQueryItem(name: "window", value: window))
        }
        return try await performRequest(endpoint: "api/v1/trending", queryItems: queryItems, ignoreCache: ignoreCache)
    }
    
    func getDetails(id: String, type: String? = nil, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaDetailsDto> {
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
        
        return try await performRequest(endpoint: endpoint, queryItems: queryItems, ignoreCache: ignoreCache)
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

    func getPersonDetails(id: Int, ignoreCache: Bool = false) async throws -> ApiEnvelope<PersonDetailsDto> {
        return try await performRequest(endpoint: "api/v2/person/\(id)", ignoreCache: ignoreCache)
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

    func getCategories(ignoreCache: Bool = false) async throws -> ApiEnvelope<[CategorySectionDto]> {
        return try await performRequest(endpoint: "api/v1/categories", ignoreCache: ignoreCache)
    }

    func getCollection(id: String, page: Int = 1, ignoreCache: Bool = false) async throws -> ApiEnvelope<MediaResponse> {
        let queryItems = [
            URLQueryItem(name: "page", value: String(page))
        ]
        return try await performRequest(endpoint: "api/v1/collection/\(id)", queryItems: queryItems, ignoreCache: ignoreCache)
    }

    func getRelatedByStudio(type: String, id: String, page: Int = 1) async throws -> ApiEnvelope<RelatedStudioResponse> {
        let cleanType = (type.lowercased().contains("tv") || type.lowercased().contains("serial")) ? "tv" : "movie"
        let cleanId = CatalogKPIdentityPolicy.routeID(id)
        let queryItems = [
            URLQueryItem(name: "page", value: String(page))
        ]
        return try await performRequest(endpoint: "api/v1/media/\(cleanType)/\(cleanId)/related/studio", queryItems: queryItems)
    }

    func getMovieCollection(id: String) async throws -> ApiEnvelope<MovieCollectionDto> {
        let cleanId = CatalogKPIdentityPolicy.routeID(id)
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
    func lookupAllohaCatalog(params: [String: String], allowAuthRetry: Bool = true, forMoment: Bool = false) async -> AllohaProxyLookupResult {
        let primaryBase = MoviesApi.activeBaseURL
        let rawCandidates = MoviesApiTrustedOriginPolicy.authenticatedCandidateBaseURLs(
            primary: primaryBase,
            fallbacks: MoviesApi.fallbackBaseURLs,
            isOffline: !NetworkMonitor.currentProfileSnapshot.isOnline
        )
        let baseCandidates = MoviesApi.orderedCandidates(
            primary: rawCandidates.first ?? primaryBase,
            fallbacks: Array(rawCandidates.dropFirst())
        )
        let queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }

        var sawAuthError = false

        for currentBase in baseCandidates {
            let isPrimary = (currentBase == primaryBase || currentBase == MoviesApi.defaultBaseURL)
            guard var components = URLComponents(string: "\(currentBase)/api/v1/streams/alloha") else { continue }
            components.queryItems = queryItems
            guard let url = components.url, MoviesApiTrustedOriginPolicy.isTrustedAPIRequest(url) else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            // A moment has seven seconds for catalog, URL resolution AND seek.
            // Leave time for the existing provider fallback within that budget.
            request.timeoutInterval = forMoment ? 2.5 : (isPrimary ? 8.0 : 5.0)
            if let token = await AuthRepository.shared.ensureFreshToken(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }

            let maxAttempts = forMoment ? 1 : MoviesApiHostHealthTracker.maxNetworkAttempts(isPrimary: isPrimary)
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
                    if !forMoment { MoviesApi.markHostFailed(currentBase, isPrimary: isPrimary) }
                    MoviesApi.logNetworkDiagnostic(
                        host: currentBase,
                        endpoint: "api/v1/streams/alloha",
                        detail: "url_err=\(urlError.code.rawValue)"
                    )
                } catch {
                    break
                }
            }
            if forMoment || sawAuthError {
                break
            }
        }

        if sawAuthError && allowAuthRetry {
            _ = await AuthRepository.shared.ensureFreshToken(force: true)
            return await lookupAllohaCatalog(params: params, allowAuthRetry: false, forMoment: forMoment)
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

    // MARK: - Smart Voiceover Stats & Community Ranking

    func fetchVoiceoverStats(mediaKey: String) async throws -> ApiEnvelope<VoiceoverStatsDto> {
        let cleanKey = mediaKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw NetworkError.invalidURL }
        return try await performRequest(endpoint: "api/v1/voiceovers/stats/\(cleanKey)")
    }

    func fetchVoiceoverStatsBatch(keys: [String]) async throws -> ApiEnvelope<[String: VoiceoverStatsDto]> {
        let joined = Array(Set(keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
            .prefix(15)
            .joined(separator: ",")
        guard !joined.isEmpty else { throw NetworkError.invalidURL }
        return try await performRequest(
            endpoint: "api/v1/voiceovers/stats/batch",
            queryItems: [URLQueryItem(name: "keys", value: joined)]
        )
    }

    func submitVoiceoverVote(
        mediaKey: String,
        voiceName: String,
        explicit: Bool
    ) async throws -> ApiEnvelope<VoiceoverStatsDto> {
        let payload: [String: Any] = [
            "mediaKey": mediaKey,
            "voiceName": voiceName,
            "mode": explicit ? "explicit" : "auto"
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await performRequest(
            endpoint: "api/v1/voiceovers/vote",
            method: "POST",
            body: body
        )
    }
}

struct VoiceoverRankItemDto: Codable, Sendable, Equatable {
    let voice: String
    let votes: Int
    let explicitVotes: Int
    let score: Double
    let isTop: Bool
}

struct VoiceoverStatsDto: Codable, Sendable, Equatable {
    let mediaKey: String
    let totalVotes: Int
    let topVoice: String?
    let ranking: [VoiceoverRankItemDto]
    let updatedAtMs: Int64?
}

struct StreamConfigDto: Codable {
    let tokens: [String]
}

