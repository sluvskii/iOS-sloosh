import SwiftUI
import AVKit

// MARK: - Главный контейнер плеера

struct PlayerContainerView: View {
    @ObservedObject var vm: PlayerViewModel
    let onDismiss: () -> Void
    var onMinimize: ((Bool) -> Void)? = nil
    var startsWithControlsHidden: Bool = false

    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared

    @State private var showControls: Bool

    init(
        vm: PlayerViewModel,
        onDismiss: @escaping () -> Void,
        onMinimize: ((Bool) -> Void)? = nil,
        startsWithControlsHidden: Bool = false
    ) {
        self.vm = vm
        self.onDismiss = onDismiss
        self.onMinimize = onMinimize
        self.startsWithControlsHidden = startsWithControlsHidden
        self._showControls = State(initialValue: !startsWithControlsHidden)
    }
    @State private var isTransitioningMinimize = false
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
    @State private var showBufferingIndicator = false
    @State private var isHoldSpeedActive = false
    @State private var holdSpeedEndedAt: Date = .distantPast
    @State private var zoomFeedbackText: String? = nil
    @State private var zoomFeedbackIcon: String = "arrow.up.left.and.arrow.down.right"
    @State private var zoomFeedbackTask: Task<Void, Never>?
    @Namespace private var errorGlassNS

    enum TapSide { case left, right }

    private enum BufferingPhase: Equatable { case hidden, loading, waiting }

    // HUD visibility and interface lock must never restart an active spinner.
    private var bufferingPhase: BufferingPhase {
        guard vm.error == nil, !vm.isClipMode, !isInteracting, multiSeekSeconds == nil else { return .hidden }
        if vm.isLoading { return .loading }
        return vm.isBuffering ? .waiting : .hidden
    }

    private let showAnimation: Animation = .spring(duration: 0.38, bounce: 0.08)
    private let hideAnimation: Animation = .easeOut(duration: 0.26)

    private var animatedMinimizeCallback: (() -> Void)? {
        guard let onMinimize else { return nil }
        return {
            guard !isTransitioningMinimize else { return }
            isTransitioningMinimize = true
            hideTask?.cancel()
            withAnimation(.easeOut(duration: 0.08)) {
                showControls = false
            }
            onMinimize(isZoomedToFill)
        }
    }

    var body: some View {
        ZStack {
            // 1. Чёрный фон
            Color.black.ignoresSafeArea()

            // 2. Видеослой
            VideoLayerView(player: vm.player, pipController: $pipController, videoGravity: isZoomedToFill ? .resizeAspectFill : .resizeAspect)
                .ignoresSafeArea(edges: isZoomedToFill ? .all : .vertical)
                .onAppear { vm.pipController = pipController }
                .onChange(of: pipController) { _, newVal in vm.pipController = newVal }

            // 3. Один индикатор на весь сеанс буферизации, вне анимаций панели.
            if showBufferingIndicator {
                PlaybackBufferingIndicator()
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
                    .zIndex(9)
                    .transition(.opacity)
            }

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
                            onMinimize: animatedMinimizeCallback,
                            onBackgroundTap: {
                                withAnimation(hideAnimation) {
                                    showControls = false
                                }
                                hideTask?.cancel()
                            },
                            isInteracting: $isInteracting,
                            showControls: showControls,
                            isSeeking: isSeeking,
                            showBufferingIndicator: showBufferingIndicator,
                            onScrubBegan: { cancelDoubleTapState() },
                            onInteraction: {
                                resetHideTimer()
                            }
                        )
                        .zIndex(6)
                    }
                }

                // 8b. Плашка удержания 2.0x или смены масштаба (Liquid Glass)
                if isHoldSpeedActive {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text("2.0x")
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        }
                        .foregroundStyle(.white)
                        .glassForeground()
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.top, 24)
                        Spacer()
                    }
                    .ignoresSafeArea(edges: .vertical)
                    .allowsHitTesting(false)
                    .zIndex(19)
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.92)))
                } else if let zoomText = zoomFeedbackText {
                    VStack {
                        HStack(spacing: 7) {
                            Image(systemName: zoomFeedbackIcon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(zoomText)
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .glassForeground()
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.top, 24)
                        Spacer()
                    }
                    .ignoresSafeArea(edges: .vertical)
                    .allowsHitTesting(false)
                    .zIndex(19)
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.92)))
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
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.94)))
                }

                // 10. Живые реакции совместного просмотра (Watch Party 2.0)
                if !vm.isClipMode && !watchPartyRepo.liveReactions.isEmpty {
                    WatchPartyLiveReactionsOverlay(reactions: watchPartyRepo.liveReactions)
                        .allowsHitTesting(false)
                        .zIndex(18)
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
            zoomFeedbackTask?.cancel()
            cancelDoubleTapState()
            endHoldSpeedIfNeeded()
            isInteracting = false
            if !(vm.pipController?.isPictureInPictureActive == true) && !PlayerMiniSessionManager.shared.isManaging(vm) {
                watchPartyRepo.leaveSession()
            }
        }
        .task(id: bufferingPhase) { [phase = bufferingPhase] in
            // Filter short HLS stalls, but never interrupt a visible loading arc.
            if phase == .waiting && !showBufferingIndicator {
                do { try await Task.sleep(for: .milliseconds(260)) }
                catch { return }
            }
            guard !Task.isCancelled, phase == bufferingPhase else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                showBufferingIndicator = phase != .hidden
            }
        }
        .onChange(of: vm.isPlaying) { _, playing in
            if playing {
                if !vm.isInterfaceLocked && !isInteracting && multiSeekSeconds == nil {
                    scheduleAutoHide()
                }
            } else {
                hideTask?.cancel()
                endHoldSpeedIfNeeded()
            }
        }
        .onChange(of: isInteracting) { _, interacting in
            if interacting {
                hideTask?.cancel()
                endHoldSpeedIfNeeded()
            } else if showControls && !vm.isInterfaceLocked && multiSeekSeconds == nil {
                scheduleAutoHide()
            }
        }
        .onChange(of: vm.isInterfaceLocked) { _, locked in
            if locked {
                hideTask?.cancel()
                cancelDoubleTapState()
                endHoldSpeedIfNeeded()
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
                endHoldSpeedIfNeeded()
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
                        SlooshHaptics.boundary()
                        presentZoomFeedback(filled: true)
                    } else if isZoomedToFill && scale < 0.85 {
                        withAnimation(showAnimation) { isZoomedToFill = false }
                        SlooshHaptics.boundary()
                        presentZoomFeedback(filled: false)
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
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.38, maximumDistance: 10)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .onChanged { value in
                            switch value {
                            case .second(true, _):
                                beginHoldSpeedIfPossible()
                            default:
                                break
                            }
                        }
                        .onEnded { _ in
                            endHoldSpeedIfNeeded()
                        }
                )
            }
        }
    }

    // MARK: - Hold-to-2x & zoom feedback helpers

    private func beginHoldSpeedIfPossible() {
        guard !isHoldSpeedActive,
              !isInteracting,
              !vm.isInterfaceLocked,
              !vm.isClipMode,
              !watchPartyRepo.isConnected,
              vm.isPlaying,
              vm.playbackRate < 2.0 else {
            return
        }
        tapTask?.cancel()
        tapTask = nil
        consecutiveTaps = 0
        activeTapSide = nil
        SlooshHaptics.lift()
        vm.setTemporaryHoldSpeed(true)
        withAnimation(.spring(response: 0.26, dampingFraction: 0.8)) {
            isHoldSpeedActive = true
        }
    }

    private func endHoldSpeedIfNeeded() {
        guard isHoldSpeedActive else { return }
        holdSpeedEndedAt = Date()
        vm.setTemporaryHoldSpeed(false)
        withAnimation(.easeOut(duration: 0.18)) {
            isHoldSpeedActive = false
        }
    }

    private func presentZoomFeedback(filled: Bool) {
        zoomFeedbackTask?.cancel()
        zoomFeedbackIcon = filled ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left"
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            zoomFeedbackText = filled ? "Заполнение экрана" : "Исходный формат"
        }
        zoomFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                self.zoomFeedbackText = nil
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
        guard !isHoldSpeedActive, Date().timeIntervalSince(holdSpeedEndedAt) > 0.35 else { return }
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
            SlooshHaptics.selection()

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
                
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            onDismiss()
                        } label: {
                            Text("Закрыть")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                                .glassForeground()
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.glassPress)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("errorClose", in: errorGlassNS)
                        
                        Button {
                            vm.retryPlayback()
                        } label: {
                            Text("Попробовать снова")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .glassForeground()
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.glassPress)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("errorRetry", in: errorGlassNS)

                        if vm.canSwitchStreamSource {
                            let targetSource: MediaStreamSource = (vm.streamSource == .source1) ? .source2 : .source1
                            Button {
                                vm.switchStreamSource(to: targetSource, automatic: false)
                            } label: {
                                Text(targetSource.title)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .glassForeground()
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 10)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.glassPress)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("errorSource", in: errorGlassNS)
                        }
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
        SlooshHaptics.lift()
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

private struct PlaybackBufferingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

    var body: some View {
        PlaybackArcIcon(direction: nil)
            .rotationEffect(.degrees(rotating ? 360 : 0))
            .onChange(of: reduceMotion, initial: true) { _, reduced in
                if reduced {
                    withAnimation(nil) { rotating = false }
                } else {
                    withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                        rotating = true
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Загрузка видео")
    }
}

// One glass surface along the stroke, with no disc behind it.
private struct PlaybackArcIcon: View {
    let direction: PlayerContainerView.TapSide?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let arc = PlaybackArc(hasArrow: direction != nil)
        Group {
            if reduceTransparency || contrast == .increased {
                arc.fill(.white).shadow(color: .black, radius: 2)
            } else {
                arc.fill(Color.white.opacity(0.001))
                    .glassEffect(.regular.tint(Color.white.opacity(0.22)), in: arc)
            }
        }
        .frame(width: 48, height: 48)
        .scaleEffect(x: direction == .left ? -1 : 1, y: 1)
    }
}

private struct PlaybackArc: Shape {
    let hasArrow: Bool

    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = size * (hasArrow ? 0.32 : 0.39)
        var line = Path()
        line.addArc(center: center, radius: radius, startAngle: .degrees(hasArrow ? -22 : -12),
                    endAngle: .degrees(270), clockwise: false)
        let stroke = line.strokedPath(StrokeStyle(lineWidth: size * 0.115, lineCap: .round))
        guard hasArrow else { return stroke }

        let x = center.x
        let y = center.y - radius
        var head = Path()
        head.move(to: CGPoint(x: x - size * 0.04, y: y - size * 0.11))
        head.addLine(to: CGPoint(x: x - size * 0.04, y: y + size * 0.11))
        head.addQuadCurve(to: CGPoint(x: x + size * 0.02, y: y + size * 0.14),
                          control: CGPoint(x: x - size * 0.04, y: y + size * 0.18))
        head.addLine(to: CGPoint(x: x + size * 0.18, y: y + size * 0.035))
        head.addQuadCurve(to: CGPoint(x: x + size * 0.18, y: y - size * 0.035),
                          control: CGPoint(x: x + size * 0.23, y: y))
        head.addLine(to: CGPoint(x: x + size * 0.02, y: y - size * 0.14))
        head.addQuadCurve(to: CGPoint(x: x - size * 0.04, y: y - size * 0.11),
                          control: CGPoint(x: x - size * 0.04, y: y - size * 0.18))
        head.closeSubpath()
        return stroke.union(head)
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
                                PlaybackArcIcon(direction: s)
                                    .accessibilityHidden(true)

                                Text("\(sec) сек")
                                    .font(.system(size: 16, weight: .bold).monospacedDigit())
                                    .backdropForeground(opacity: 0.9)
                                    .contentTransition(.numericText(value: Double(sec)))
                                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: sec)
                            }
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

private struct WatchPartyLiveReactionsOverlay: View {
    let reactions: [WatchPartyLiveReaction]

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    ForEach(reactions.suffix(5)) { item in
                        HStack(spacing: 6) {
                            Text(item.emoji)
                                .font(.system(size: 18))
                            Text(item.senderName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: Capsule())
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.85)),
                                removal: .move(edge: .top).combined(with: .opacity)
                            )
                        )
                    }
                }
                .padding(.trailing, 18)
                .padding(.bottom, 128)
            }
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.78), value: reactions.map(\.id))
    }
}
