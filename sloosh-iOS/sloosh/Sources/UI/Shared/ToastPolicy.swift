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
        if lowerIcon.contains("checkmark") || lowerIcon.contains("wifi") && lowerTitle.contains("восстановлено") {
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
    /// Сглаженное 2D-смещение с естественным резиновым сопротивлением вниз и по сторонам,
    /// и 1:1 движением вверх для лёгкого смахивания.
    public static func rubberBandOffset(translation: CGSize) -> CGSize {
        let dy: CGFloat
        if translation.height < 0 {
            dy = translation.height
        } else {
            dy = translation.height * 0.28 / (1.0 + translation.height / 140.0)
        }
        let absX = abs(translation.width)
        let dx = translation.width * 0.14 / (1.0 + absX / 120.0)
        return CGSize(width: dx, height: dy)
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
}

/// Чистая параметрическая модель анимации появления, живого перетаскивания, параллакса и ухода уведомления.
/// Гарантирует 100% непрозрачность стекла во время смахивания, наклон с эффектом параллакса, масштаб и motion-blur.
public struct ToastMotionState: Equatable, Sendable {
    public let offsetX: CGFloat
    public let offsetY: CGFloat
    public let scale: CGFloat
    public let pitchDegrees: Double
    public let yawDegrees: Double
    public let rollDegrees: Double
    public let blurRadius: CGFloat
    public let innerParallax: CGSize

    public static let identity = ToastMotionState(
        offsetX: 0,
        offsetY: 0,
        scale: 1,
        pitchDegrees: 0,
        yawDegrees: 0,
        rollDegrees: 0,
        blurRadius: 0,
        innerParallax: .zero
    )

    public static func evaluate(
        appearProgress: Double,
        dismissProgress: Double,
        dragOffset: CGSize,
        isHolding: Bool,
        offscreenTravel: CGFloat,
        reduceMotion: Bool
    ) -> ToastMotionState {
        let a = min(1.0, max(0.0, appearProgress))
        let d = min(1.0, max(0.0, dismissProgress))
        let entrance = 1.0 - a

        if reduceMotion {
            let y = -CGFloat(entrance) * 24.0 - CGFloat(d) * 32.0 + dragOffset.height
            return ToastMotionState(
                offsetX: dragOffset.width,
                offsetY: y,
                scale: 1.0,
                pitchDegrees: 0,
                yawDegrees: 0,
                rollDegrees: 0,
                blurRadius: 0,
                innerParallax: .zero
            )
        }

        let dragUp = min(1.0, max(0.0, Double(-dragOffset.height) / 110.0))
        let dragDown = min(1.0, max(0.0, Double(dragOffset.height) / 40.0))
        let dragXRatio = min(1.0, max(-1.0, Double(dragOffset.width) / 24.0))

        // Вертикальный перелёт от текущего смещения пальца полностью за верхний край без скачков.
        let dismissTravel = max(CGFloat(0), offscreenTravel + dragOffset.height)
        let offsetY = -CGFloat(entrance) * offscreenTravel
            + dragOffset.height
            - CGFloat(d) * dismissTravel
        let offsetX = dragOffset.width * CGFloat(1.0 - d * 0.65)

        // Уменьшение при появлении/смахивании/автоскрытии + мягкий отклик при удержании.
        let entranceScale = 1.0 - entrance * 0.22
        let holdFactor = (isHolding && dragOffset.height >= -6 && d < 0.01) ? 0.985 : 1.0
        let dragScale = (1.0 - dragUp * 0.14) + dragDown * 0.02
        let dismissScaleFactor = 1.0 - d * 0.30
        let finalScale = CGFloat(max(0.64, entranceScale * holdFactor * dragScale * dismissScaleFactor))

        // Объёмный 3D-наклон (тангаж по X при полёте вверх/вниз + лёгкий крен/рыскание вбок).
        let pitch = (-entrance * 16.0) + (dragUp * 12.0) + (d * 22.0) - (dragDown * 8.0)
        let yaw = dragXRatio * 9.0 * (1.0 - d * 0.5)
        let roll = dragXRatio * 2.8 * (1.0 - d * 0.5)

        // Оптический motion-blur на прилёте/улёте и ноль блюра в покое и при чтении под пальцем.
        let entranceBlur = entrance * 9.0
        let dragBlur = max(0.0, dragUp - 0.18) * 6.0
        let dismissBlur = d * 11.0
        let blur = CGFloat(min(12.0, max(entranceBlur, max(dragBlur, dismissBlur))))

        // Многослойный параллакс содержимого относительно стеклянной капсулы.
        let pY = CGFloat(entrance * 10.0 - dragUp * 5.0 - d * 10.0 + dragDown * 4.0)
        let pX = dragOffset.width * CGFloat(0.35 * (1.0 - d * 0.5))

        return ToastMotionState(
            offsetX: offsetX,
            offsetY: offsetY,
            scale: finalScale,
            pitchDegrees: pitch,
            yawDegrees: yaw,
            rollDegrees: roll,
            blurRadius: blur,
            innerParallax: CGSize(width: pX, height: pY)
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
        // 1. Нет активного уведомления — показываем сразу
        guard let current = active else {
            active = item
            return .presentNow(item)
        }

        // 2. Дубликат активного уведомления — мягко обновляем на месте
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

        // 3. Пока пользователь держит/двигает баннер — никогда не сбрасываем его, ставим новое в очередь
        if isFrozen {
            appendToPending(item)
            return .queued
        }

        // 4. Два разных уведомления мессенджера или urgent — показываем по очереди, не теряя первое
        if current.style == .messenger && item.style == .messenger && item.priority <= current.priority {
            appendToPending(item)
            return .queued
        }

        // 5. Более высокий или равный приоритет (обычные статусы/ошибки) — плавно заменяем активное
        if item.priority >= current.priority {
            active = item
            return .presentNow(item)
        }

        // 6. Менее важное уведомление ждёт окончания более важного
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
