import SwiftUI

struct CenterControlsView: View {
    @ObservedObject var vm: PlayerViewModel
    let showBufferingIndicator: Bool
    let showControls: Bool
    let isSeeking: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var usesGlass: Bool { !reduceTransparency && contrast != .increased }

    var body: some View {
        // Both views have the same layout center; only the transport row has
        // HUD transforms. Symmetric episode buttons keep the play glyph centered.
        ZStack(alignment: .center) {
            transportButtons
            if showBufferingIndicator {
                PlaybackBufferingIndicator()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    private var transportButtons: some View {
        HStack(spacing: 24) {
            if !vm.isMovie {
                episodeButton(.previous, enabled: vm.hasPreviousEpisode) {
                    vm.playPreviousEpisode()
                }
            }

            Button {
                vm.togglePlayPause()
            } label: {
                playPauseGlyph
                    .frame(width: 80, height: 80)
                    .contentShape(Circle())
                    .opacity(showBufferingIndicator ? 0 : 1)
                    .animation(.easeOut(duration: 0.16), value: showBufferingIndicator)
            }
            .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")
            .buttonStyle(TransportStyle(fadeOnPress: reduceMotion || !usesGlass))

            if !vm.isMovie {
                episodeButton(.next, enabled: vm.hasNextEpisode) {
                    vm.playNextEpisode()
                }
            }
        }
        .scaleEffect(showControls ? 1.0 : 0.84)
        .opacity(isSeeking ? 0 : 1)
        .blur(radius: isSeeking ? 10 : 0)
        .scaleEffect(isSeeking ? 0.92 : 1.0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isSeeking)
        .opacity(showControls ? 1 : 0)
        .blur(radius: showControls ? 0 : 14)
        .animation(reduceMotion ? nil : (showControls
            ? .spring(duration: 0.38, bounce: 0.08) : .easeOut(duration: 0.26)), value: showControls)
        .allowsHitTesting(showControls && !isSeeking)
        .accessibilityHidden(!showControls || isSeeking)
    }

    @ViewBuilder
    private var playPauseGlyph: some View {
        if usesGlass {
            let shape = PlayPauseGlassShape(progress: vm.isPlaying ? 1 : 0)
            shape
                .fill(Color.white.opacity(0.001))
                .frame(width: 80, height: 80)
                .glassEffect(.regular.tint(Color.white.opacity(0.12)).interactive(!reduceMotion), in: shape)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: vm.isPlaying)
        } else {
            Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: vm.isPlaying)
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
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
        } else {
            // Give the native interaction the full button bounds. Only the
            // centered symbol path contributes visible glass.
            symbol
                .fill(Color.white.opacity(0.001))
                .frame(width: 56, height: 56)
                .glassEffect(.regular.tint(Color.white.opacity(0.12)).interactive(!reduceMotion), in: symbol)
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
    case next = "forward.end.fill"

    func path(in rect: CGRect) -> Path {
        let w: CGFloat = 36
        let h: CGFloat = 30
        var path = Path()
        let tip = CGPoint(x: w * 0.83, y: h / 2)
        let top = CGPoint(x: 0, y: -h * 0.04)
        let bottom = CGPoint(x: 0, y: h * 1.04)
        let radius = h * 0.085
        path.move(to: CGPoint(x: 0, y: h / 2))
        path.addArc(tangent1End: top, tangent2End: tip, radius: radius)
        path.addArc(tangent1End: tip, tangent2End: bottom, radius: radius)
        path.addArc(tangent1End: bottom, tangent2End: top, radius: radius)
        path.closeSubpath()
        path.addRoundedRect(in: CGRect(x: w * 0.82, y: 0, width: w * 0.18, height: h),
                            cornerSize: CGSize(width: w * 0.06, height: w * 0.06), style: .continuous)
        let mirror = self == .previous
        return path.applying(CGAffineTransform(a: mirror ? -1 : 1, b: 0, c: 0, d: 1,
                                             tx: rect.midX + (mirror ? w / 2 : -w / 2), ty: rect.midY - h / 2))
    }
}
