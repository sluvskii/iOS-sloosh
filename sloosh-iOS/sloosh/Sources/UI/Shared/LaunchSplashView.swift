import SwiftUI
import Combine

/// The app loads behind this overlay. Its lifetime is independent of the animation clock.
struct LaunchSplashView: View {
    @Binding var isPresented: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var scenePhase
    @State private var clock = LaunchWaveClock()
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var fading = false

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "Версия \(version) (\(build))"
    }

    var body: some View {
        let dark = colorScheme == .dark
        let still = reduceMotion || lowPower
        let running = !still && scenePhase == .active
        let version = appVersion
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !running)) { tick in
            let time = still ? 0.56 : clock.elapsed(at: tick.date)
            let progress = Float(min(time / 1.65, 1))
            let entrance = still ? 1.0 : 1 - pow(max(0, 1 - time / 0.64), 3)
            ZStack {
                dark ? Color.black : Color.white
                Rectangle()
                    .fill(Color.slooshAccent)
                    .visualEffect { content, proxy in
                        content.colorEffect(ShaderLibrary.launchWave(
                            .float2(proxy.size), .float(progress), .float(dark ? 1 : 0)
                        ))
                    }
                Group {
                    if reduceTransparency || contrast == .increased {
                        LaunchWordmark().fill(Color.slooshAccent)
                    } else {
                        Color.clear
                            .glassEffect(.regular.tint(Color.slooshAccent.opacity(0.65)), in: LaunchWordmark())
                    }
                }
                .aspectRatio(LaunchWordmark.aspect, contentMode: .fit)
                .frame(maxWidth: 240, maxHeight: 64)
                .scaleEffect(CGFloat(0.92 + 0.08 * entrance))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("sloosh")
                VStack {
                    Spacer()
                    Text(version)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primary.opacity(0.38))
                        .padding(.bottom, 28)
                }
                .opacity(entrance)
            }
        }
        .ignoresSafeArea()
        .opacity(fading ? 0 : 1)
        .onChange(of: running, initial: true) { _, active in
            clock.setRunning(active, at: Date())
        }
        .onReceive(NetworkMonitor.shared.$isLowPowerMode) { lowPower = $0 }
        .task {
            do {
                try await Task.sleep(for: .milliseconds(1450))
                withAnimation(.easeInOut(duration: 0.4)) { fading = true }
                try await Task.sleep(for: .milliseconds(420))
                isPresented = false
            } catch {
                // A dismissed splash must not dismiss a subsequent presentation.
            }
        }
    }
}
