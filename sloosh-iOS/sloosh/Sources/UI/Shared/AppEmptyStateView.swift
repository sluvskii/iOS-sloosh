import SwiftUI

/// Единый компонент пустого состояния и состояния ошибки для экранов и шитов приложения.
/// Стилистика соответствует iOS 26 — крупный символ, жирный заголовок, описание в secondary.
struct AppEmptyStateView: View {
    enum LayoutStyle {
        case standard
        case compact
    }

    enum ActionStyle {
        case bordered
        case glass
    }

    let icon: String
    let title: String
    let description: String
    var style: LayoutStyle = .standard
    var action: ActionConfig? = nil

    struct ActionConfig {
        let label: String
        var style: ActionStyle = .bordered
        let handler: () -> Void
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: style == .compact ? 38 : 52, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, style == .compact ? 14 : 20)

            Text(title)
                .font(style == .compact ? .system(size: 16, weight: .semibold) : .title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)

            Text(description)
                .font(style == .compact ? .system(size: 13) : .subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: style == .compact ? 280 : 300)

            if let action {
                switch action.style {
                case .bordered:
                    Button(action.label) {
                        action.handler()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .tint(Color.slooshAccent)
                    .padding(.top, style == .compact ? 16 : 22)

                case .glass:
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        action.handler()
                    } label: {
                        Text(action.label)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                            .padding(.horizontal, 20)
                            .frame(height: 40)
                            .contentShape(.capsule)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.glassPress)
                    .padding(.top, style == .compact ? 16 : 22)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: style == .standard ? .infinity : nil)
        .padding(.horizontal, style == .compact ? 24 : 32)
    }
}
