import SwiftUI
import UIKit

/// Протокол пункта выпадающего меню разделов в навигационной панели.
protocol ToolbarMenuOption: Hashable {
    var menuTitle: String { get }
    var menuIcon: String { get }
}

extension MediaCollectionCategory: ToolbarMenuOption {
    var menuTitle: String { title }
    var menuIcon: String { icon }
}

/// Единое выпадающее меню выбора раздела/категории в системной навигационной панели
/// (`ToolbarItem(placement: .principal)`). Используется на экранах Главной, Профиля, Загрузок и Админ-панели.
struct ToolbarSectionMenu<Option: ToolbarMenuOption>: View {
    enum HeaderStyle {
        /// Фиксированный заголовок экрана сверху и активный раздел строкой ниже.
        case titled(String)
        /// Активный раздел как основной заголовок и опциональная подпись ниже.
        case prominentOption(subtitle: String? = nil)
    }

    let options: [Option]
    let selection: Option
    var displayedOption: Option? = nil
    var counts: [Option: Int]? = nil
    let style: HeaderStyle
    var accessibilityLabelText: String? = nil
    let onSelect: (Option) -> Void

    private var activeDisplayedOption: Option {
        displayedOption ?? selection
    }

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                let count = counts?[option] ?? 0
                let itemTitle = count > 0 ? "\(option.menuTitle) · \(count)" : option.menuTitle
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onSelect(option)
                } label: {
                    if selection == option {
                        Label(itemTitle, systemImage: "checkmark")
                    } else {
                        Label(itemTitle, systemImage: option.menuIcon)
                    }
                }
            }
        } label: {
            headerLabel
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .accessibilityLabel(accessibilityLabelText ?? defaultAccessibilityLabel)
    }

    @ViewBuilder
    private var headerLabel: some View {
        switch style {
        case .titled(let heading):
            VStack(spacing: 1) {
                Text(heading)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Image(systemName: activeDisplayedOption.menuIcon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .contentTransition(.symbolEffect(.replace))
                    Text(activeDisplayedOption.menuTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary.opacity(0.85))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)

        case .prominentOption(let subtitle):
            VStack(spacing: 1) {
                HStack(spacing: 5) {
                    Image(systemName: activeDisplayedOption.menuIcon)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .contentTransition(.symbolEffect(.replace))
                    Text(activeDisplayedOption.menuTitle)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
            }
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
        }
    }

    private var defaultAccessibilityLabel: String {
        switch style {
        case .titled(let heading):
            return "\(heading): \(activeDisplayedOption.menuTitle)"
        case .prominentOption(let subtitle):
            if let subtitle, !subtitle.isEmpty {
                return "\(activeDisplayedOption.menuTitle), \(subtitle)"
            }
            return activeDisplayedOption.menuTitle
        }
    }
}

/// Единый заголовок для inline-тулбара (`ToolbarItem(placement: .principal)`).
struct ToolbarScreenTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
    }
}
