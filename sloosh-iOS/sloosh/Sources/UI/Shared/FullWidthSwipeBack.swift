import SwiftUI

/// Полноэкранный свайп назад обеспечивается системно на уровне `UINavigationController` (`slooshApp`).
/// Модификатор сохранён как безвредная обёртка, чтобы не плодить конкурирующий pan-жест поверх UIKit-перехода.
public struct FullWidthSwipeBackModifier: ViewModifier {
    public func body(content: Content) -> some View {
        content
    }
}

public extension View {
    func fullWidthSwipeBack() -> some View {
        modifier(FullWidthSwipeBackModifier())
    }
}
