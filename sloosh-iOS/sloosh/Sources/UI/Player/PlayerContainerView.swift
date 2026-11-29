import SwiftUI
import AVKit

// MARK: - Главный контейнер плеера

struct PlayerContainerView: View {
    @ObservedObject var vm: PlayerViewModel
    let onDismiss: () -> Void

    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared

    @State private var showControls = true
    @State private var showLockOverlay = false
    @State private var lockHideTask: Task<Void, Never>?
    @State private var pipController: AVPictureInPictureController?
    @State private var hideTask: Task<Void, Never>?
    @State private var isInteracting = false
    @State private var isZoomedToFill = false
    @State private var tapTask: Task<Void, Never>?
    @State private var seekDebounceTask: Task<Void, Never>?
    @State private var overlayDismissTask: Task<Void, Never>?
    @State private var consecutiveTaps: Int = 0
    @State private var activeTapSide: TapSide? = nil
    @State private var multiSeekSeconds: Int? = nil
    @State private var initialSeekTime: Double = 0

    enum TapSide { case left, right }

    private let showAnimation: Animation = .easeInOut(duration: 0.24)
    private let hideAnimation: Animation = .easeInOut(duration: 0.22)

    var body: some View {
        ZStack {
            // 1. Чёрный фон
            Color.black.ignoresSafeArea()

            // 2. Видеослой
            VideoLayerView(player: vm.player, pipController: $pipController, videoGravity: isZoomedToFill ? .resizeAspectFill : .resizeAspect)
                .ignoresSafeArea(edges: isZoomedToFill ? .all : .vertical)
                .onAppear { vm.pipController = pipController }
                .onChange(of: pipController) { _, newVal in vm.pipController = newVal }

            // 3. (Буферизация перенесена в саму кнопку Play)

            // 4. Ошибка (показываем поверх видео, скрываем всё остальное)
            if let error = vm.error {
                errorView(error)
                    .zIndex(10)
            } else {
                // 5. Субтитры (чистый оверлей под контролами, не перехватывает клики)
                if let subtitleText = vm.currentSubtitleText, !subtitleText.isEmpty {
                    SubtitleOverlayView(
                        text: subtitleText,
                        showControls: vm.isInterfaceLocked ? false : showControls,
                        isZoomedToFill: isZoomedToFill
                    )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .zIndex(2)
                }

                if vm.isInterfaceLocked {
                    // MARK: - Режим блокировки экрана
                    lockedOverlayView
                        .zIndex(8)
                } else {
                    // 6. Жесты (двойной тап = перемотка, одинарный = контролы)
                    gestureLayer

                    // 7. Multi-tap Seek feedback
                    MultiSeekFeedbackView(side: activeTapSide, seconds: multiSeekSeconds)
                        .allowsHitTesting(false)
                        .zIndex(5)

                    // 8. Контролы или Режим создания момента
                    if vm.isClipMode {
                        PlayerClipTrimmerView(vm: vm)
                            .zIndex(7)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    } else {
                        let isSeeking = multiSeekSeconds != nil || isInteracting
                        PlayerControlsView(
                            vm: vm,
                            onDismiss: onDismiss,
                            onBackgroundTap: {
                                withAnimation(hideAnimation) {
                                    showControls = false
                                }
                                hideTask?.cancel()
                            },
                            isInteracting: $isInteracting,
                            showControls: showControls,
                            isSeeking: isSeeking,
                            onInteraction: {
                                resetHideTimer()
                            }
                        )
                        .allowsHitTesting(showControls)
                        .zIndex(6)
                    }
                }

                // 9. Оверлей статуса совместного просмотра или переключения источника (Liquid Glass Toast)
                if let toast = watchPartyRepo.lastStatusToast ?? vm.sourceToastMessage {
                    let hasSeasonButton = !vm.isMovie && vm.currentSeason != nil && vm.currentEpisode != nil
                    let toastTopPadding: CGFloat = hasSeasonButton ? 108 : 80

                    VStack {
                        WatchPartyStatusToast(message: toast)
                            .padding(.top, toastTopPadding)
                        Spacer()
                    }
                    .zIndex(20)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .tint(.white)
        .onAppear {
            scheduleAutoHide()
            setupWatchPartySync()
        }
        .onDisappear {
            hideTask?.cancel()
            lockHideTask?.cancel()
            cancelDoubleTapState()
            isInteracting = false
            if !(vm.pipController?.isPictureInPictureActive == true) {
                watchPartyRepo.leaveSession()
            }
        }
        .onChange(of: vm.isPlaying) { _, playing in
            if playing {
                if !vm.isInterfaceLocked && !isInteracting && multiSeekSeconds == nil {
                    scheduleAutoHide()
                }
            } else {
                hideTask?.cancel()
            }
        }
        .onChange(of: isInteracting) { _, interacting in
            if interacting {
                hideTask?.cancel()
            } else if showControls && !vm.isInterfaceLocked && multiSeekSeconds == nil {
                scheduleAutoHide()
            }
        }
        .onChange(of: vm.isInterfaceLocked) { _, locked in
            if locked {
                hideTask?.cancel()
                cancelDoubleTapState()
                isInteracting = false
                showControls = false
                showLockOverlay = true
                scheduleLockAutoHide()
            } else {
                lockHideTask?.cancel()
                showLockOverlay = false
            }
        }
        .onChange(of: vm.isClipMode) { _, clipMode in
            if clipMode {
                hideTask?.cancel()
                cancelDoubleTapState()
                isInteracting = false
            }
        }
        .simultaneousGesture(
            MagnifyGesture()
                .onEnded { val in
                    guard !vm.isInterfaceLocked, !vm.isClipMode, vm.error == nil else { return }
                    let scale = val.magnification
                    if !isZoomedToFill && scale > 1.2 {
                        withAnimation(showAnimation) { isZoomedToFill = true }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } else if isZoomedToFill && scale < 0.85 {
                        withAnimation(showAnimation) { isZoomedToFill = false }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                }
        )
    }

    // MARK: - Gesture layer

    private var gestureLayer: some View {
        Group {
            if !vm.isClipMode {
                HStack(spacing: 0) {
                    // Левая половина — -10с
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { handleTap(side: .left) }

                    // Правая половина — +10с
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { handleTap(side: .right) }
                }
                .playerGestures(
                    onInteractionBegan: {
                        isInteracting = true
                    },
                    onInteractionEnded: {
                        isInteracting = false
                    }
                )
            }
        }
    }

    private func effectivePlayerPosition() -> Double {
        if let playerPos = vm.player?.currentTime().seconds,
           playerPos.isFinite && !playerPos.isNaN && playerPos >= 0 {
            return playerPos
        }
        return vm.currentTime
    }

    private func effectiveDuration() -> Double {
        if vm.currentDuration > 0 { return vm.currentDuration }
        if let dur = vm.player?.currentItem?.duration.seconds,
           dur.isFinite && !dur.isNaN && dur > 0 {
            return dur
        }
        return 0
    }

    private func cancelDoubleTapState(commitPendingSeek: Bool = false) {
        tapTask?.cancel()
        tapTask = nil
        seekDebounceTask?.cancel()
        seekDebounceTask = nil
        overlayDismissTask?.cancel()
        overlayDismissTask = nil
        if commitPendingSeek, let pending = vm.screenScrubTime {
            vm.seek(to: pending)
        }
        vm.screenScrubTime = nil
        consecutiveTaps = 0
        activeTapSide = nil
        multiSeekSeconds = nil
    }

    private func handleTap(side: TapSide) {
        if activeTapSide != side {
            cancelDoubleTapState(commitPendingSeek: multiSeekSeconds != nil)
            activeTapSide = side
            initialSeekTime = effectivePlayerPosition()
        } else {
            tapTask?.cancel()
            tapTask = nil
            seekDebounceTask?.cancel()
            seekDebounceTask = nil
            overlayDismissTask?.cancel()
            overlayDismissTask = nil
        }

        consecutiveTaps += 1
        let currentTaps = consecutiveTaps

        if currentTaps == 1 {
            let wasControlsShown = showControls
            tapTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(210))
                guard !Task.isCancelled else { return }

                self.consecutiveTaps = 0
                self.activeTapSide = nil

                withAnimation(wasControlsShown ? hideAnimation : showAnimation) {
                    self.showControls = !wasControlsShown
                }
                if wasControlsShown {
                    self.hideTask?.cancel()
                } else {
                    self.scheduleAutoHide()
                }
            }
        } else if currentTaps >= 2 {
            if currentTaps == 2 && multiSeekSeconds == nil {
                initialSeekTime = vm.screenScrubTime ?? effectivePlayerPosition()
            }

            let stepSeconds = 10
            let direction = (side == .right) ? 1.0 : -1.0
            let totalSeconds = (currentTaps - 1) * stepSeconds

            withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                self.multiSeekSeconds = totalSeconds
            }

            let rawTarget = initialSeekTime + Double(totalSeconds) * direction
            let dur = effectiveDuration()
            let clampedTarget = dur > 0 ? max(0, min(dur, rawTarget)) : max(0, rawTarget)
            vm.screenScrubTime = clampedTarget

            hideTask?.cancel()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()

            seekDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                if let finalScrubTime = vm.screenScrubTime {
                    vm.seek(to: finalScrubTime)
                }
            }

            overlayDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(680))
                guard !Task.isCancelled else { return }

                vm.screenScrubTime = nil
                self.consecutiveTaps = 0
                withAnimation(.easeOut(duration: 0.35)) {
                    self.activeTapSide = nil
                    self.multiSeekSeconds = nil
                }
                if self.showControls && vm.isPlaying && !vm.isInterfaceLocked {
                    self.scheduleAutoHide()
                }
            }
        }
    }

    // MARK: - Error view

    private func errorView(_ error: String) -> some View {
        ZStack {
            Color.black.opacity(0.85).ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.orange)
                
                Text("Ошибка воспроизведения")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                
                Text(error)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                
                HStack(spacing: 12) {
                    Button("Закрыть") {
                        onDismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .buttonStyle(.glassPress)
                    
                    Button("Попробовать снова") {
                        vm.retryPlayback()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .buttonStyle(.glassPress)

                    if vm.canSwitchStreamSource {
                        let targetSource: MediaStreamSource = (vm.streamSource == .source1) ? .source2 : .source1
                        Button(targetSource.title) {
                            vm.switchStreamSource(to: targetSource, automatic: false)
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .buttonStyle(.glassPress)
                    }
                }
            }
        }
    }

    // MARK: - Auto-hide

    private func toggleControls() {
        if showControls {
            withAnimation(hideAnimation) { showControls = false }
            hideTask?.cancel()
        } else {
            withAnimation(showAnimation) { showControls = true }
            scheduleAutoHide()
        }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard vm.isPlaying, !isInteracting, multiSeekSeconds == nil else { return }
        hideTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3.5))
                guard !Task.isCancelled, vm.isPlaying, !isInteracting else { return }

                if isSystemMenuPresented() {
                    try? await Task.sleep(for: .seconds(1.5))
                    continue
                }

                withAnimation(hideAnimation) { showControls = false }
                break
            }
        }
    }

    func resetHideTimer() {
        if !showControls { withAnimation(showAnimation) { showControls = true } }
        scheduleAutoHide()
    }

    @MainActor
    private func isSystemMenuPresented() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                let winName = String(describing: type(of: window))
                if winName.contains("ContextMenu") {
                    if !window.isHidden && window.alpha > 0.05 {
                        return true
                    }
                }
                for subview in window.subviews {
                    let subName = String(describing: type(of: subview))
                    if subName.contains("ContextMenu") || subName.contains("PopoverView") {
                        if !subview.isHidden && subview.alpha > 0.05 {
                            return true
                        }
                    }
                    for child in subview.subviews {
                        let childName = String(describing: type(of: child))
                        if childName.contains("ContextMenu") || childName.contains("PopoverView") {
                            if !child.isHidden && child.alpha > 0.05 {
                                return true
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    // MARK: - Locked overlay view

    private var lockedOverlayView: some View {
        ZStack {
            // 1. Полноэкранный перехватчик касаний — ВСЕГДА активен, перехватывает все тапы по экрану
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture {
                    toggleLockOverlay()
                }

            // 2. Мягкое затемнение сверху (чисто визуальное, не блокирует тапы)
            LinearGradient(
                colors: [.black.opacity(0.55), .clear, .clear],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .opacity(showLockOverlay ? 1 : 0)

            // 3. Кнопка разблокировки — точно на месте кнопки блокировки в TopBarView
            VStack {
                HStack(alignment: .center, spacing: 8) {
                    Spacer()
                    unlockButton
                }
                .padding(.horizontal, 8)
                .padding(.top, 24)
                .offset(y: showLockOverlay ? 0 : -8)

                Spacer()
            }
            .opacity(showLockOverlay ? 1 : 0)
            .blur(radius: showLockOverlay ? 0 : 16)
            .allowsHitTesting(showLockOverlay)
        }
        .animation(.easeInOut(duration: 0.24), value: showLockOverlay)
    }

    private var unlockButton: some View {
        Button {
            unlockInterface()
        } label: {
            Image(systemName: "lock.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Разблокировать экран")
    }

    private func unlockInterface() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        lockHideTask?.cancel()
        withAnimation(showAnimation) {
            vm.isInterfaceLocked = false
            showLockOverlay = false
            showControls = true
        }
        scheduleAutoHide()
    }

    private func toggleLockOverlay() {
        withAnimation(.easeInOut(duration: 0.24)) {
            showLockOverlay.toggle()
        }
        if showLockOverlay {
            scheduleLockAutoHide()
        } else {
            lockHideTask?.cancel()
        }
    }

    private func scheduleLockAutoHide() {
        lockHideTask?.cancel()
        lockHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showLockOverlay = false
            }
        }
    }

    private func setupWatchPartySync() {
        watchPartyRepo.localPlaybackTimeProvider = { [weak vm] in
            guard let player = vm?.player else { return vm?.currentTime ?? 0 }
            let t = player.currentTime().seconds
            return (t.isFinite && !t.isNaN && t >= 0) ? t : (vm?.currentTime ?? 0)
        }
        watchPartyRepo.onRemotePlay = { [weak vm] in
            vm?.applyRemotePlay()
        }
        watchPartyRepo.onRemotePause = { [weak vm] in
            vm?.applyRemotePause()
        }
        watchPartyRepo.onRemoteSeek = { [weak vm] targetSec in
            vm?.applyRemoteSeek(to: targetSec)
        }
        watchPartyRepo.onRemoteRateChange = { [weak vm] rate in
            vm?.applyRemoteRate(rate)
        }
        watchPartyRepo.onRemoteSpeedChange = { [weak vm] speed in
            vm?.applyRemoteSpeed(speed)
        }
        watchPartyRepo.onRemoteEpisodeChange = { [weak vm] season, episode in
            vm?.selectEpisode(season: season, episode: episode, isRemote: true)
        }
        watchPartyRepo.onRemoteVoiceoverChange = { [weak vm] voiceName in
            vm?.switchVoiceover(to: voiceName)
        }
    }
}

// MARK: - Seek ripple transitions

private struct BlurTransitionModifier: ViewModifier {
    let isActive: Bool
    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 0 : 1)
            .blur(radius: isActive ? 20 : 0)
            .scaleEffect(isActive ? 1.2 : 1.0)
    }
}

extension AnyTransition {
    static var blurFade: AnyTransition {
        .modifier(
            active: BlurTransitionModifier(isActive: true),
            identity: BlurTransitionModifier(isActive: false)
        )
    }
}

private struct MultiSeekFeedbackView: View {
    let side: PlayerContainerView.TapSide?
    let seconds: Int?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            
            ZStack {
                if let sec = seconds, let s = side {
                    HStack(spacing: 0) {
                        if s == .right { Spacer(minLength: 0) }
                        
                        ZStack {
                            // Плавный прогрессивный блюр с градиентом
                            VariableBlurView(
                                maxBlurRadius: 6,
                                direction: s == .left ? .blurredLeadingClearTrailing : .blurredTrailingClearLeading,
                                tintColor: .black,
                                tintOpacity: 0.35
                            )
                            .transition(.opacity)
                            
                            VStack(spacing: 12) {
                                Image(systemName: s == .left ? "gobackward" : "goforward")
                                    .font(.system(size: 32, weight: .medium))
                                
                                Text("\(sec) сек")
                                    .font(.system(size: 16, weight: .bold))
                                    .contentTransition(.numericText(value: Double(sec)))
                                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: sec)
                            }
                            .backdropForeground(opacity: 0.65)
                            .offset(x: s == .left ? -15 : 15)
                            .transition(.blurFade)
                        }
                        .frame(width: width * 0.45) // Чуть шире для более плавного градиента
                        
                        if s == .left { Spacer(minLength: 0) }
                    }
                    .id(s) // Предотвращаем анимацию перемещения с одной стороны на другую
                }
            }
        }
        .ignoresSafeArea() // Полностью игнорируем челку/островки для плотного прилегания
    }
}
