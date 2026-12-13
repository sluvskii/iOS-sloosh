import SwiftUI

/// Единый модификатор автоматического самовосстановления экранов при возвращении сети.
/// Когда `NetworkMonitor.shared.reconnectGeneration` увеличивается (стабильный переход offline -> online)
/// и `shouldRetry == true`, экран сам перезагружает данные без ручного нажатия «Повторить».
struct AutoRetryOnReconnectModifier: ViewModifier {
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    let shouldRetry: Bool
    let action: @MainActor () async -> Void

    @State private var retryTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: networkMonitor.reconnectGeneration) { _, _ in
                triggerRetryIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: .networkGatewayDidRecover)) { _ in
                triggerRetryIfNeeded()
            }
            .onDisappear {
                retryTask?.cancel()
                retryTask = nil
            }
    }

    private func triggerRetryIfNeeded() {
        guard shouldRetry else { return }
        retryTask?.cancel()
        retryTask = Task { @MainActor in
            await action()
        }
    }
}

extension View {
    /// Автоматически повторяет загрузку при восстановлении подключения к сети,
    /// пока экран находится в состоянии ошибки или не загрузил данные.
    func autoRetryOnReconnect(
        when shouldRetry: Bool,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(AutoRetryOnReconnectModifier(shouldRetry: shouldRetry, action: action))
    }
}
