import SwiftUI

/// Нативный пружинящий стиль нажатия для карточек, строк и чипов в стиле Apple:
/// при обычном тапе элемент плавно и упруго утапливается, сохраняя контекстное меню и нативные переходы.
struct CardPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.955
    var pressedOpacity: Double = 1.0
    var response: Double = 0.24
    var dampingFraction: Double = 0.72

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(.spring(response: response, dampingFraction: dampingFraction), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == CardPressButtonStyle {
    static var cardPress: CardPressButtonStyle { CardPressButtonStyle() }
    static func cardPress(
        scale: CGFloat = 0.955,
        opacity: Double = 1.0,
        response: Double = 0.24,
        dampingFraction: Double = 0.72
    ) -> CardPressButtonStyle {
        CardPressButtonStyle(
            scale: scale,
            pressedOpacity: opacity,
            response: response,
            dampingFraction: dampingFraction
        )
    }

    /// Упругий непрозрачный отклик без затемнения (иконки реакций и панелей).
    static var tactilePress: CardPressButtonStyle {
        CardPressButtonStyle(scale: 0.92, pressedOpacity: 1.0, response: 0.22, dampingFraction: 0.68)
    }
}
