import UIKit
import Foundation
import QuartzCore

/// Единый семантический движок тактильного отклика sloosh (по Apple HIG):
/// - Вибрация только на физически и эмоционально значимых действиях (лайк, перетаскивание,
///   отправка, копирование, разрушительные действия, завершение операций, входящее сообщение).
/// - Никакого виброшума при обычной навигации, открытии шитов, кнопках «Назад»/«Закрыть» и переключении меню.
/// - Встроенный антидребезг исключает двойное срабатывание на одном касании.
/// - Учитывает настройку пользователя (`hapticsEnabled`) и режим энергосбережения iOS.
@MainActor
public enum SlooshHaptics {
    public static let settingsKey = "hapticsEnabled"

    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let softGenerator = UIImpactFeedbackGenerator(style: .soft)
    private static let rigidGenerator = UIImpactFeedbackGenerator(style: .rigid)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    private static var lastImpactAt: CFTimeInterval = 0
    private static var lastSelectionAt: CFTimeInterval = 0

    public static var isEnabled: Bool {
        if let stored = UserDefaults.standard.object(forKey: settingsKey) as? Bool {
            return stored
        }
        return true
    }

    private static var isLowPowerMode: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private static func canFireImpact(minInterval: CFTimeInterval = 0.055, allowInLowPower: Bool = true) -> Bool {
        guard isEnabled else { return false }
        if isLowPowerMode && !allowInLowPower { return false }
        let now = CACurrentMediaTime()
        guard now - lastImpactAt >= minInterval else { return false }
        lastImpactAt = now
        return true
    }

    // MARK: - Семантические события

    /// Лайк, добавление в избранное, реакция в чате/канале.
    public static func like() {
        guard canFireImpact(allowInLowPower: false) else { return }
        lightGenerator.impactOccurred(intensity: 0.85)
    }

    /// Отправка сообщения, поста или комментария.
    public static func send() {
        guard canFireImpact(allowInLowPower: false) else { return }
        lightGenerator.impactOccurred(intensity: 0.78)
    }

    /// Копирование ссылки, тега или ID в буфер обмена.
    public static func copy() {
        guard canFireImpact(allowInLowPower: false) else { return }
        lightGenerator.impactOccurred(intensity: 0.72)
    }

    /// Физическая засечка: проход слота при перетаскивании, граница триммера, сегмент, спойлер.
    public static func selection() {
        guard isEnabled, !isLowPowerMode else { return }
        let now = CACurrentMediaTime()
        guard now - lastSelectionAt >= 0.028 else { return }
        lastSelectionAt = now
        selectionGenerator.selectionChanged()
    }

    /// Подъём перетаскиваемой карточки, блокировка экрана плеера, 2x-ускорение.
    public static func lift() {
        guard canFireImpact(allowInLowPower: true) else { return }
        mediumGenerator.impactOccurred(intensity: 0.85)
    }

    /// Посадка карточки в слот или магнитная фиксация мини-плеера.
    public static func land(intensity: CGFloat = 0.85) {
        guard canFireImpact(minInterval: 0.04, allowInLowPower: false) else { return }
        softGenerator.impactOccurred(intensity: intensity)
    }

    /// Упор в физическую границу (зона закрытия мини-плеера, предел триммера, zoom-to-fill).
    public static func boundary() {
        guard canFireImpact(minInterval: 0.045, allowInLowPower: true) else { return }
        rigidGenerator.impactOccurred(intensity: 0.85)
    }

    /// Осознанное основное действие (запуск фильма, старт/пауза загрузки, вход в Watch Party).
    public static func action() {
        guard canFireImpact(allowInLowPower: false) else { return }
        mediumGenerator.impactOccurred(intensity: 0.78)
    }

    /// Разрушительное действие (удаление сообщения, чата, загрузки, сброс уровня/истории).
    public static func destructive() {
        guard canFireImpact(allowInLowPower: true) else { return }
        mediumGenerator.impactOccurred(intensity: 0.90)
    }

    /// Мягкое уведомление о входящем сообщении/посте из мессенджера.
    public static func incomingMessage() {
        guard canFireImpact(minInterval: 0.25, allowInLowPower: false) else { return }
        softGenerator.impactOccurred(intensity: 0.65)
    }

    /// Успешное завершение заметной операции (сохранение в Фото, публикация, очистка кэша).
    public static func success() {
        guard canFireImpact(allowInLowPower: true) else { return }
        notificationGenerator.notificationOccurred(.success)
    }

    /// Предупреждение (потеря сети, ограничение, лимит).
    public static func warning() {
        guard canFireImpact(allowInLowPower: true) else { return }
        notificationGenerator.notificationOccurred(.warning)
    }

    /// Ошибка операции.
    public static func error() {
        guard canFireImpact(allowInLowPower: true) else { return }
        notificationGenerator.notificationOccurred(.error)
    }
}
