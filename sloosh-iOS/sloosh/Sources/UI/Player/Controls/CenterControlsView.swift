import SwiftUI

struct CenterControlsView: View {
    @ObservedObject var vm: PlayerViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var glassNS

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 24) {
                if !vm.isMovie {
                    episodeButton(.previous, enabled: vm.hasPreviousEpisode) {
                        vm.playPreviousEpisode()
                    }
                }

                Button {
                    vm.togglePlayPause()
                } label: {
                    Group {
                        if vm.isLoading || vm.isBuffering {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                                .scaleEffect(1.6)
                        } else {
                            icon(vm.isPlaying ? .pause : .play)
                                .id(vm.isPlaying)
                                .transition(.opacity)
                        }
                    }
                    .frame(width: 80, height: 80)
                    .contentShape(Circle())
                }
                .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")
                .buttonStyle(TransportStyle())
                .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.22), value: vm.isPlaying)

                if !vm.isMovie {
                    episodeButton(.next, enabled: vm.hasNextEpisode) {
                        vm.playNextEpisode()
                    }
                }
            }
        }
    }

    private func episodeButton(_ symbol: TransportSymbol, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon(symbol)
                .frame(width: 56, height: 56)
                .contentShape(Circle())
        }
        .buttonStyle(TransportStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(symbol == .previous ? "Предыдущая серия" : "Следующая серия")
    }

    @ViewBuilder
    private func icon(_ symbol: TransportSymbol) -> some View {
        if reduceTransparency || contrast == .increased {
            Image(systemName: symbol.rawValue)
                .font(.system(size: symbol.isEpisode ? 30 : 44, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
        } else {
            TransportGlassIcon(symbol: symbol, namespace: glassNS)
        }
    }
}

private extension EnvironmentValues {
    @Entry var transportPressed: Bool = false
}

private struct TransportStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.transportPressed, configuration.isPressed)
    }
}

private struct TransportGlassIcon: View {
    let symbol: TransportSymbol
    let namespace: Namespace.ID
    @Environment(\.transportPressed) private var pressed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Interactive glass adds a circular hotspot across disconnected strokes.
        // Tint the whole silhouette and keep the larger button target stationary.
        symbol
            .fill(Color.white.opacity(0.001))
            .frame(width: symbol.isEpisode ? 36 : 48, height: symbol.isEpisode ? 30 : 48)
            .glassEffect(.regular.tint(pressed ? Color.white.opacity(0.35) : nil), in: symbol)
            .glassEffectID(symbol, in: namespace)
            .scaleEffect(pressed && !reduceMotion ? 1.10 : 1)
            .animation(reduceMotion ? .easeOut(duration: 0.1) : .snappy(duration: 0.2), value: pressed)
    }
}

private enum TransportSymbol: String, Shape {
    case previous = "backward.end.fill"
    case play = "play.fill"
    case pause = "pause.fill"
    case next = "forward.end.fill"

    var isEpisode: Bool { self == .previous || self == .next }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        if self == .pause {
            for x in [0.12, 0.59] as [CGFloat] {
                path.addRoundedRect(in: CGRect(x: w * x, y: h * 0.04, width: w * 0.29, height: h * 0.92),
                                    cornerSize: CGSize(width: w * 0.075, height: w * 0.075), style: .continuous)
            }
        } else {
            // Shift the play triangle slightly right to balance its visual weight.
            let left = isEpisode ? 0 : w * 0.14
            let tip = CGPoint(x: w * (isEpisode ? 0.83 : 1.02), y: h / 2)
            let top = CGPoint(x: left, y: -h * 0.04)
            let bottom = CGPoint(x: left, y: h * 1.04)
            let radius = h * 0.085
            path.move(to: CGPoint(x: left, y: h / 2))
            path.addArc(tangent1End: top, tangent2End: tip, radius: radius)
            path.addArc(tangent1End: tip, tangent2End: bottom, radius: radius)
            path.addArc(tangent1End: bottom, tangent2End: top, radius: radius)
            path.closeSubpath()
            if isEpisode {
                path.addRoundedRect(in: CGRect(x: w * 0.82, y: 0, width: w * 0.18, height: h),
                                    cornerSize: CGSize(width: w * 0.06, height: w * 0.06), style: .continuous)
            }
        }
        let mirror = self == .previous
        return path.applying(CGAffineTransform(a: mirror ? -1 : 1, b: 0, c: 0, d: 1,
                                             tx: mirror ? rect.maxX : rect.minX, ty: rect.minY))
    }
}
