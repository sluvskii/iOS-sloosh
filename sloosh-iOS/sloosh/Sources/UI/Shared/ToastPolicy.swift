import Foundation
import CoreGraphics

/// Семантический стиль всплывающего уведомления.
public enum ToastStyle: String, Equatable, Sendable {
    case neutral
    case success
    case warning
    case error
    case messenger

    /// Автоматически определяет семантический стиль для совместимых вызовов `ToastManager.show(...)`,
    /// чтобы ошибки и предупреждения никогда не выглядели и не вибрировали как «успех».
    public static func infer(icon: String, title: String, isErrorTint: Bool = false, isWarningTint: Bool = false) -> ToastStyle {
        if isErrorTint { return .error }
        if isWarningTint { return .warning }
        let lowerIcon = icon.lowercased()
        let lowerTitle = title.lowercased()
        if lowerIcon.contains("xmark") || lowerIcon.contains("nosign") || lowerTitle.hasPrefix("ошибка") || lowerTitle.hasPrefix("не удалось") {
            return .error
        }
        if lowerIcon.contains("wifi.slash") || lowerIcon.contains("exclamationmark") {
            return .warning
        }
        if lowerIcon.contains("checkmark") || (lowerIcon.contains("wifi") && lowerTitle.contains("восстановлено")) {
            return .success
        }
        return .neutral
    }
}

/// Приоритет показа уведомлений в очереди.
public enum ToastPriority: Int, Comparable, Equatable, Sendable {
    case low = 0
    case normal = 1
    case high = 2
    case urgent = 3

    public static func < (lhs: ToastPriority, rhs: ToastPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Чистая математика жеста удержания/смахивания уведомления (покрывается CI-тестами).
public enum ToastDismissGesturePolicy {
    /// Чистое вертикальное отслеживание пальца: 1:1 вверх, мягкое резиновое сопротивление вниз.
    /// Без бокового шатания при касании/чтении.
    public static func rubberBandOffset(translation: CGSize) -> CGSize {
        let dy: CGFloat
        if translation.height < 0 {
            dy = translation.height
        } else {
            dy = translation.height * 0.24 / (1.0 + translation.height / 140.0)
        }
        return CGSize(width: 0, height: dy)
    }

    public static func shouldDismiss(translationY: CGFloat, predictedEndY: CGFloat) -> Bool {
        translationY < -28 || predictedEndY < -64
    }

    public static func isTap(translation: CGSize) -> Bool {
        hypot(translation.width, translation.height) < 8
    }

    /// После отпускания замороженного уведомления даём пользователю комфортный запас времени,
    /// чтобы дочитать текст, даже если до касания оставалось 0.1 с.
    public static func resumedDuration(remaining: TimeInterval, minimumGrace: TimeInterval = 2.2) -> TimeInterval {
        max(remaining, minimumGrace)
    }

    /// Нормализованная начальная скорость для `interpolatingSpring` (в единицах пути/сек),
    /// чтобы при быстром смахивании вверх баннер без торможения сохранял реальную инерцию пальца.
    public static func normalizedSwipeOutVelocity(velocityY: CGFloat, remainingDistance: CGFloat) -> Double {
        let upwardSpeed = max(CGFloat(0), -velocityY)
        let safeDistance = max(CGFloat(60), remainingDistance)
        let raw = Double(upwardSpeed / safeDistance)
        return min(14.0, max(0.0, raw))
    }

    /// Нормализованная начальная скорость возврата пружины при отпускании без смахивания.
    public static func normalizedSnapBackVelocity(velocityY: CGFloat, currentOffsetY: CGFloat) -> Double {
        let distance = abs(currentOffsetY)
        guard distance > 2 else { return 0 }
        // Скорость направлена к нулю, если знаки противоположны
        let towardsZero = (currentOffsetY > 0 && velocityY < 0) || (currentOffsetY < 0 && velocityY > 0)
        let signedSpeed = towardsZero ? abs(velocityY) : -abs(velocityY)
        let raw = Double(signedSpeed / max(CGFloat(24), distance))
        return min(8.0, max(-6.0, raw))
    }
}

/// Чистая параметрическая модель анимации появления, удержания и смахивания уведомления.
/// Принцип Liquid Glass (iOS 26):
/// - Внешняя капсула использует ТОЛЬКО 2D-трансформации (`offsetY`, `scale`), чтобы `.glassEffect(in: Capsule())`
///   всегда оставался живым полупрозрачным стеклом и никогда не превращался в тёмную плашку от offscreen-растеризации.
/// - Параллакс и мягкий фокус-блюр применяются только к внутреннему контенту (иконке и тексту).
public struct ToastMotionState: Equatable, Sendable {
    public let offsetY: CGFloat
    public let scale: CGFloat
    public let contentBlurRadius: CGFloat
    public let contentParallaxY: CGFloat

    public static let identity = ToastMotionState(
        offsetY: 0,
        scale: 1,
        contentBlurRadius: 0,
        contentParallaxY: 0
    )

    public static func evaluate(
        appearProgress: Double,
        dismissProgress: Double,
        dragOffsetY: CGFloat,
        offscreenTravel: CGFloat,
        reduceMotion: Bool
    ) -> ToastMotionState {
        let a = min(1.0, max(0.0, appearProgress))
        let d = min(1.0, max(0.0, dismissProgress))
        let entrance = 1.0 - a

        if reduceMotion {
            let y = -CGFloat(entrance) * 24.0 - CGFloat(d) * 32.0 + dragOffsetY
            return ToastMotionState(
                offsetY: y,
                scale: 1.0,
                contentBlurRadius: 0,
                contentParallaxY: 0
            )
        }

        let dragUp = min(1.0, max(0.0, Double(-dragOffsetY) / 110.0))
        let dragDown = min(1.0, max(0.0, Double(dragOffsetY) / 40.0))

        // Бесшовный полёт от текущей позиции пальца полностью за верхнюю грань экрана.
        let dismissTravel = max(CGFloat(0), offscreenTravel + dragOffsetY)
        let offsetY = -CGFloat(entrance) * offscreenTravel
            + dragOffsetY
            - CGFloat(d) * dismissTravel

        // Плавное монотонное уменьшение без скачков на порогах.
        let entranceScale = 1.0 - entrance * 0.18
        let dragScale = 1.0 - dragUp * 0.10
        let dismissScale = 1.0 - d * 0.24
        let finalScale = CGFloat(max(0.72, entranceScale * dragScale * dismissScale))

        // Лёгкий фокус-блюр только для текста/иконки внутри стекла во время прилёта и улёта.
        let contentBlur = CGFloat(min(6.0, max(entrance * 5.0, d * 5.5)))

        // Аккуратный вертикальный параллакс содержимого внутри капсулы.
        let parallaxY = CGFloat(entrance * 6.0 - dragUp * 4.0 - d * 6.0 + dragDown * 2.5)

        return ToastMotionState(
            offsetY: offsetY,
            scale: finalScale,
            contentBlurRadius: contentBlur,
            contentParallaxY: parallaxY
        )
    }
}

/// Лёгкий токен элемента очереди для чистой, тестируемой логики дедупликации и заморозки.
public struct ToastQueueToken: Equatable, Sendable {
    public let id: UUID
    public let dedupeKey: String
    public let style: ToastStyle
    public let priority: ToastPriority
    public let duration: TimeInterval

    public init(
        id: UUID = UUID(),
        dedupeKey: String,
        style: ToastStyle,
        priority: ToastPriority,
        duration: TimeInterval
    ) {
        self.id = id
        self.dedupeKey = dedupeKey
        self.style = style
        self.priority = priority
        self.duration = duration
    }
}

/// Детерминированный планировщик очереди уведомлений:
/// - Никогда не вырывает уведомление из-под пальца, пока оно заморожено (`isFrozen == true`).
/// - Схлопывает дубликаты (обновляя таймер на месте без лишнего моргания).
/// - Сохраняет последовательность разных входящих сообщений мессенджера (очередь до 3 штук).
public struct ToastQueuePlanner: Equatable, Sendable {
    public enum EnqueueDecision: Equatable, Sendable {
        case presentNow(ToastQueueToken)
        case refreshActive(ToastQueueToken)
        case queued
    }

    public private(set) var active: ToastQueueToken?
    public private(set) var pending: [ToastQueueToken] = []
    public var isFrozen: Bool = false
    public let maxPending: Int

    public init(maxPending: Int = 3) {
        self.maxPending = max(1, maxPending)
    }

    public mutating func enqueue(_ item: ToastQueueToken) -> EnqueueDecision {
        guard let current = active else {
            active = item
            return .presentNow(item)
        }

        if current.dedupeKey == item.dedupeKey {
            let refreshed = ToastQueueToken(
                id: current.id,
                dedupeKey: item.dedupeKey,
                style: item.style,
                priority: max(current.priority, item.priority),
                duration: item.duration
            )
            active = refreshed
            return .refreshActive(refreshed)
        }

        if isFrozen {
            appendToPending(item)
            return .queued
        }

        if current.style == .messenger && item.style == .messenger && item.priority <= current.priority {
            appendToPending(item)
            return .queued
        }

        if item.priority >= current.priority {
            active = item
            return .presentNow(item)
        }

        appendToPending(item)
        return .queued
    }

    public mutating func dismissActive() -> ToastQueueToken? {
        active = nil
        isFrozen = false
        guard !pending.isEmpty else { return nil }
        let next = pending.removeFirst()
        active = next
        return next
    }

    private mutating func appendToPending(_ item: ToastQueueToken) {
        if let existingIndex = pending.firstIndex(where: { $0.dedupeKey == item.dedupeKey }) {
            pending[existingIndex] = item
            return
        }
        pending.append(item)
        if pending.count > maxPending {
            pending.removeFirst(pending.count - maxPending)
        }
    }
}
