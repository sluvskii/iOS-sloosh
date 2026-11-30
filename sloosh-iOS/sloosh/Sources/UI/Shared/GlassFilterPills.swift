import SwiftUI
import UIKit

/// Единый капсульный чип для фильтров, языковых меток и компактных стеклянных действий.
struct GlassFilterChip: View {
    let title: String
    var leadingIcon: String? = nil
    var trailingIcon: String? = nil
    var tint: Color = .primary
    var isSelected: Bool = false
    var fontSize: CGFloat = 13
    var horizontalPadding: CGFloat = 11
    var verticalPadding: CGFloat = 6
    let action: () -> Void

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 5) {
                if let leadingIcon {
                    Image(systemName: leadingIcon)
                        .font(.system(size: max(10, fontSize - 2), weight: .semibold))
                }
                Text(title)
                    .font(.system(size: fontSize, weight: isSelected || tint != .primary ? .semibold : .medium))
                    .lineLimit(1)
                if let trailingIcon {
                    Image(systemName: trailingIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(tint == .primary ? Color.secondary : tint)
                }
            }
            .foregroundStyle(tint)
            .glassForeground(isEnabled: GlassForegroundAppearance.shouldBlend(tint: tint))
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                if isSelected {
                    Capsule().fill(Color.primary.opacity(0.16))
                }
            }
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.glassPress)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Единая горизонтальная лента активных фильтров каталога с кнопкой сброса
/// (используется на Главной и в Поиске).
struct ActiveSearchFiltersStrip: View {
    @Binding var searchFilters: SearchFilters
    var showsResetButton: Bool = true
    var verticalPadding: CGFloat = 6

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CatalogSearchFilter.allCases) { field in
                    if let label = field.label(in: searchFilters) {
                        GlassFilterChip(
                            title: label,
                            trailingIcon: "xmark",
                            tint: .primary
                        ) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                searchFilters = field.removing(from: searchFilters)
                            }
                        }
                        .accessibilityLabel("Убрать фильтр: \(label)")
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                    }
                }

                if showsResetButton {
                    GlassFilterChip(
                        title: "Сбросить",
                        tint: Color.slooshAccent
                    ) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                            searchFilters = SearchFilters()
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, verticalPadding)
        }
        .scrollClipDisabled()
    }
}
