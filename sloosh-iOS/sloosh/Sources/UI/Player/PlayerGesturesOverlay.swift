import SwiftUI
import MediaPlayer
import AVFoundation

struct PlayerGesturesModifier: ViewModifier {
    var isCustomEnabled: Bool? = nil
    var onInteractionBegan: (() -> Void)?
    var onInteractionEnded: (() -> Void)?
    
    @AppStorage("playerVolumeBrightnessGestures") private var storedEnabled = true
    
    @State private var showIndicator = false
    @State private var indicatorValue: Double = 0
    @State private var indicatorIcon: String = "sun.max.fill"
    
    // Начальные значения перед жестом
    @State private var initialBrightness: CGFloat = 0.0
    @State private var initialVolume: Float = 0.0
    @State private var isDragging: Bool = false
    @State private var axisLocked: Bool = false
    @State private var gestureRejected: Bool = false
    @State private var draggingSide: TapSide? = nil
    @State private var hideTask: Task<Void, Never>?
    @State private var cachedScreen: UIScreen? = nil
    
    enum TapSide { case left, right }
    
    private var isEnabled: Bool {
        isCustomEnabled ?? storedEnabled
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                if isEnabled {
                    content
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 12)
                                .onChanged { value in
                                    if !axisLocked {
                                        let width = geo.size.width
                                        let height = geo.size.height
                                        let start = value.startLocation
                                        // Не перехватываем системные зоны у краёв (Control Center / шторка / Home Bar)
                                        let isEdgeTouch = start.y < 24 || start.y > height - 24 || start.x < 16 || start.x > width - 16
                                        let dx = abs(value.translation.width)
                                        let dy = abs(value.translation.height)

                                        if isEdgeTouch || dx > dy * 1.1 {
                                            gestureRejected = true
                                            axisLocked = true
                                            return
                                        }
                                        guard dy >= 10 else { return }

                                        axisLocked = true
                                        gestureRejected = false
                                    }

                                    guard !gestureRejected else { return }

                                    hideTask?.cancel()
                                    hideTask = nil

                                    if !isDragging {
                                        isDragging = true
                                        onInteractionBegan?()
                                        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                                        let screen = scenes.first(where: { $0.activationState == .foregroundActive })?.screen
                                            ?? scenes.first?.screen
                                        cachedScreen = screen
                                        initialBrightness = screen?.brightness ?? 0.5
                                        initialVolume = VolumeManager.shared.currentVolume
                                        draggingSide = value.startLocation.x > geo.size.width / 2 ? .right : .left
                                    }
                                    handleDrag(value: value, height: geo.size.height)
                                }
                                .onEnded { _ in
                                    let hadDrag = isDragging
                                    isDragging = false
                                    axisLocked = false
                                    gestureRejected = false
                                    cachedScreen = nil
                                    if hadDrag {
                                        onInteractionEnded?()
                                    }

                                    hideTask?.cancel()
                                    hideTask = Task {
                                        try? await Task.sleep(for: .seconds(1.0))
                                        guard !Task.isCancelled else { return }
                                        await MainActor.run {
                                            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                                                showIndicator = false
                                            }
                                        }
                                    }
                                }
                        )
                        .onDisappear {
                            hideTask?.cancel()
                            hideTask = nil
                            if isDragging {
                                isDragging = false
                                onInteractionEnded?()
                            }
                            axisLocked = false
                            gestureRejected = false
                            cachedScreen = nil
                            showIndicator = false
                        }
                } else {
                    content
                }
                
                // Верхний индикатор (подобен системному), только для яркости (левая сторона)
                if isEnabled && showIndicator && draggingSide == .left {
                    HStack(spacing: 12) {
                        Image(systemName: indicatorIcon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 24)
                        
                        GeometryReader { barGeo in
                            Capsule()
                                .fill(Color.white.opacity(0.3))
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(width: max(0, barGeo.size.width * indicatorValue))
                                }
                        }
                        .frame(height: 5)
                    }
                    .padding(.horizontal, 16)
                    .frame(width: 180, height: 40)
                    .glassEffect(.regular, in: .capsule)
                    .environment(\.colorScheme, .dark)
                    .padding(.top, 24)
                    .transition(.asymmetric(
                        insertion: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.95)),
                        removal: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.8))
                    ))
                }
            }
        }
    }
    
    private func handleDrag(value: DragGesture.Value, height: CGFloat) {
        let delta = -value.translation.height / max(180, height * 0.55)
        let isRightSide = draggingSide == .right
        
        if isRightSide {
            let newVolume = max(0.0, min(1.0, initialVolume + Float(delta)))
            VolumeManager.shared.setVolume(newVolume)
            
            if showIndicator {
                withAnimation { showIndicator = false }
            }
        } else {
            let rawBrightness = initialBrightness + delta
            let clamped = max(0.0, min(1.0, rawBrightness))
            let newBrightness: CGFloat = (clamped <= 0.005) ? 0.0 : ((clamped >= 0.995) ? 1.0 : clamped)
            if let screen = cachedScreen,
               abs(Double(newBrightness) - Double(screen.brightness)) >= 0.01 || newBrightness == 0.0 || newBrightness == 1.0 {
                screen.brightness = newBrightness
            }
            
            indicatorIcon = newBrightness < 0.3 ? "sun.min.fill" : "sun.max.fill"
            indicatorValue = Double(newBrightness)
            
            if !showIndicator {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                    showIndicator = true
                }
            }
        }
    }
}

extension View {
    func playerGestures(
        isEnabled: Bool? = nil,
        onInteractionBegan: (() -> Void)? = nil,
        onInteractionEnded: (() -> Void)? = nil
    ) -> some View {
        self.modifier(PlayerGesturesModifier(
            isCustomEnabled: isEnabled,
            onInteractionBegan: onInteractionBegan,
            onInteractionEnded: onInteractionEnded
        ))
    }
}

@MainActor
final class VolumeManager {
    static let shared = VolumeManager()
    
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
    private weak var volumeSlider: UISlider?
    
    var currentVolume: Float {
        let sessionVolume = AVAudioSession.sharedInstance().outputVolume
        if sessionVolume.isFinite && sessionVolume >= 0 && sessionVolume <= 1 {
            return sessionVolume
        }
        return findSlider()?.value ?? 0.5
    }
    
    private init() {
        volumeView.isUserInteractionEnabled = false
        volumeSlider = Self.findSlider(in: volumeView)
    }

    private func findSlider() -> UISlider? {
        if let volumeSlider { return volumeSlider }
        let found = Self.findSlider(in: volumeView)
        self.volumeSlider = found
        return found
    }

    private static func findSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let nested = findSlider(in: subview) {
                return nested
            }
        }
        return nil
    }
    
    func setVolume(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        findSlider()?.value = clamped
    }
}
