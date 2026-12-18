import SwiftUI

extension EnvironmentValues {
    // Opt in on individual poster cards so navigation to the catalog stays unchanged.
    @Entry var usesDetailTitles = false
}

extension View {
    func detailHeading() -> some View {
        font(.custom(CatalogFallbackTitleStyle.postScriptName, size: 20, relativeTo: .headline).leading(.tight))
            .textCase(.uppercase)
            .tracking(-0.2)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    func detailLogoLoading(_ loading: Bool) -> some View {
        if loading {
            modifier(DetailLogoWave())
        } else {
            self
        }
    }
}

private struct DetailLogoWave: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if reduceMotion || contrast == .increased {
            content
        } else {
            PosterWaveClock { time in
                content.visualEffect { text, proxy in
                    text.colorEffect(ShaderLibrary.detailTitleWave(.float2(proxy.size), .float(time)))
                }
            }
        }
    }
}
