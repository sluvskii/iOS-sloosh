import Foundation

/// Профиль качества и стоимости текущего подключения пользователя.
/// Используется во всём приложении как единый источник правды для адаптации
/// картинок, предзагрузки, автокачества видео и частоты фонового опроса.
public enum NetworkProfile: String, Equatable, Sendable {
    case offline
    case constrained  // iOS Low Data Mode
    case cellular     // Сотовая сеть / режим модема (expensive)
    case wifi         // Безлимитный Wi-Fi / проводное подключение

    public static func resolve(
        isConnected: Bool,
        isCellular: Bool,
        isExpensive: Bool,
        isConstrained: Bool
    ) -> NetworkProfile {
        guard isConnected else { return .offline }
        if isConstrained { return .constrained }
        if isCellular || isExpensive { return .cellular }
        return .wifi
    }

    public var isOnline: Bool {
        self != .offline
    }
}

/// Чистая политика адаптации ресурсов под текущую сеть, режим энергосбережения
/// и пользовательские настройки. Покрывается быстрыми unit-тестами в CI.
public struct AdaptiveResourcePolicy: Equatable, Sendable {
    public let profile: NetworkProfile
    public let isLowPowerMode: Bool
    public let effectiveLowQualityPosters: Bool
    public let allowsBackgroundPrefetch: Bool
    public let maxPrefetchItems: Int
    public let recommendedAutoVideoMaxHeight: Int?
    public let recommendedAutoPeakBitRate: Double
    public let messengerPollIntervalSeconds: TimeInterval
    public let channelPollEveryNTicks: Int
    public let requestTimeoutInterval: TimeInterval

    public static func evaluate(
        profile: NetworkProfile,
        isLowPowerMode: Bool,
        userPosterQualityRaw: String?
    ) -> AdaptiveResourcePolicy {
        let userRequestedLow = (userPosterQualityRaw == "low")
        let effectiveLowPosters = userRequestedLow || profile == .constrained

        let allowsPrefetch: Bool
        let maxPrefetch: Int
        switch profile {
        case .offline, .constrained:
            allowsPrefetch = false
            maxPrefetch = 0
        case .cellular:
            allowsPrefetch = !isLowPowerMode
            maxPrefetch = isLowPowerMode ? 0 : 4
        case .wifi:
            allowsPrefetch = true
            maxPrefetch = isLowPowerMode ? 4 : 10
        }

        let maxVideoHeight: Int?
        let peakBitRate: Double
        switch profile {
        case .offline:
            maxVideoHeight = nil
            peakBitRate = 0
        case .constrained:
            maxVideoHeight = 480
            peakBitRate = 1_500_000
        case .cellular:
            if isLowPowerMode {
                maxVideoHeight = 480
                peakBitRate = 1_800_000
            } else {
                maxVideoHeight = 720
                peakBitRate = 3_600_000
            }
        case .wifi:
            maxVideoHeight = nil
            peakBitRate = 0
        }

        let pollInterval: TimeInterval
        switch profile {
        case .offline:
            pollInterval = 15.0
        case .constrained:
            pollInterval = 10.0
        case .cellular:
            pollInterval = isLowPowerMode ? 10.0 : 6.0
        case .wifi:
            pollInterval = isLowPowerMode ? 8.0 : 3.5
        }

        let channelEvery = (profile == .wifi && !isLowPowerMode) ? 3 : 5
        let timeout: TimeInterval = (profile == .cellular || profile == .constrained) ? 16.0 : 12.0

        return AdaptiveResourcePolicy(
            profile: profile,
            isLowPowerMode: isLowPowerMode,
            effectiveLowQualityPosters: effectiveLowPosters,
            allowsBackgroundPrefetch: allowsPrefetch,
            maxPrefetchItems: maxPrefetch,
            recommendedAutoVideoMaxHeight: maxVideoHeight,
            recommendedAutoPeakBitRate: peakBitRate,
            messengerPollIntervalSeconds: pollInterval,
            channelPollEveryNTicks: channelEvery,
            requestTimeoutInterval: timeout
        )
    }
}

/// Умная память предпочтений пользователя между сессиями:
/// сохраняет последние выбранные разделы/сортировку и безопасно откатывается к «Все»,
/// если сохранённая категория внезапно опустела (чтобы пользователь никогда не попадал на пустой экран).
public enum UserContextMemory {
    public static let homeCategoryKey = "sloosh_memory_home_category_v1"
    public static let homeFilterKey = "sloosh_memory_home_filter_v1"
    public static let continueCategoryKey = "sloosh_memory_continue_category_v1"
    public static let profileCategoryKey = "sloosh_memory_profile_category_v1"

    public static func save(_ rawValue: String, forKey key: String, defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: key)
    }

    public static func load(forKey key: String, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key)
    }

    /// Если сохранённая категория пуста, но в общей коллекции есть элементы —
    /// возвращает `fallback` (обычно `.all`), чтобы экран сразу показывал контент.
    public static func resolveNonEmptyCategory<Category: Equatable>(
        saved: Category,
        fallback: Category,
        countInSaved: Int,
        totalCount: Int
    ) -> Category {
        if saved != fallback && countInSaved == 0 && totalCount > 0 {
            return fallback
        }
        return saved
    }
}
