import SwiftUI

struct CenterControlsView: View {
    @ObservedObject var vm: PlayerViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var symbolTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.55).combined(with: .opacity)
    }

    private var usesGlass: Bool { !reduceTransparency && contrast != .increased }

    var body: some View {
        HStack(spacing: 24) {
            if !vm.isMovie {
                episodeButton(.previous, enabled: vm.hasPreviousEpisode) {
                    vm.playPreviousEpisode()
                }
            }

            Button {
                vm.togglePlayPause()
            } label: {
                // Keep the button mounted while the outgoing and incoming glass
                // surfaces animate independently, without a shared glass identity.
                ZStack {
                    if vm.isLoading || vm.isBuffering {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(1.6)
                            .transition(.opacity)
                    } else if vm.isPlaying {
                        icon(.pause).transition(symbolTransition)
                    } else {
                        icon(.play).transition(symbolTransition)
                    }
                }
                .frame(width: 80, height: 80)
                .contentShape(Circle())
                .animation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.3, bounce: 0.16),
                           value: vm.isPlaying)
                .animation(.easeOut(duration: 0.16), value: vm.isLoading || vm.isBuffering)
            }
            .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")
            .buttonStyle(TransportStyle(fadeOnPress: reduceMotion || !usesGlass))

            if !vm.isMovie {
                episodeButton(.next, enabled: vm.hasNextEpisode) {
                    vm.playNextEpisode()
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
        .buttonStyle(TransportStyle(fadeOnPress: reduceMotion || !usesGlass))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(symbol == .previous ? "Предыдущая серия" : "Следующая серия")
    }

    @ViewBuilder
    private func icon(_ symbol: TransportSymbol) -> some View {
        if !usesGlass {
            Image(systemName: symbol.rawValue)
                .font(.system(size: symbol.isEpisode ? 30 : 44, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
        } else {
            // Give the native interaction the full button bounds. Only the
            // centered symbol path contributes visible glass.
            symbol
                .fill(Color.white.opacity(0.001))
                .frame(width: symbol.isEpisode ? 56 : 80, height: symbol.isEpisode ? 56 : 80)
                .glassEffect(.regular.interactive(!reduceMotion), in: symbol)
        }
    }
}

private struct TransportStyle: ButtonStyle {
    let fadeOnPress: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(fadeOnPress && configuration.isPressed ? 0.65 : 1)
    }
}

private enum TransportSymbol: String, Shape {
    case previous = "backward.end.fill"
    case play = "play.fill"
    case pause = "pause.fill"
    case next = "forward.end.fill"

    var isEpisode: Bool { self == .previous || self == .next }

    func path(in rect: CGRect) -> Path {
        let w: CGFloat = isEpisode ? 36 : 48
        let h: CGFloat = isEpisode ? 30 : 48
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
                                             tx: rect.midX + (mirror ? w / 2 : -w / 2), ty: rect.midY - h / 2))
    }
}
