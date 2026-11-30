import SwiftUI
import UIKit

/// Единый капсульный сегментный переключатель с плавным перетекающим индикатором
/// на базе Liquid Glass для шитов и встроенных панелей настроек.
struct GlassSegmentedControl<Option: Hashable>: View {
    enum ControlSize {
        case regular
        case compact

        var outerPadding: CGFloat {
            switch self {
            case .regular: return 4
            case .compact: return 3
            }
        }

        var itemVerticalPadding: CGFloat {
            switch self {
            case .regular: return 9
            case .compact: return 7
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .regular: return 13.5
            case .compact: return 12.5
            }
        }

        var iconSize: CGFloat {
            switch self {
            case .regular: return 12.5
            case .compact: return 11
            }
        }
    }

    let options: [Option]
    @Binding var selection: Option
    var size: ControlSize = .regular
    let title: (Option) -> String
    var icon: ((Option) -> String?)? = nil
    var onSelect: ((Option) -> Void)? = nil

    @Namespace private var pillNamespace
    private static var selectionFeedback: UISelectionFeedbackGenerator { UISelectionFeedbackGenerator() }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                Button {
                    guard selection != option else { return }
                    Self.selectionFeedback.selectionChanged()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        selection = option
                        onSelect?(option)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if let iconName = icon?(option) {
                            Image(systemName: iconName)
                                .font(.system(size: size.iconSize, weight: .semibold))
                        }
                        Text(title(option))
                            .font(.system(size: size.fontSize, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)
                            .allowsTightening(true)
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .glassForeground(isEnabled: GlassForegroundAppearance.shouldBlend(tint: .primary))
                    .padding(.horizontal, 8)
                    .padding(.vertical, size.itemVerticalPadding)
                    .frame(maxWidth: .infinity)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.primary.opacity(0.16))
                                .matchedGeometryEffect(id: "glassSegmentPill", in: pillNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(size.outerPadding)
        .glassEffect(.regular, in: Capsule())
        .sensoryFeedback(.selection, trigger: selection)
    }
}
