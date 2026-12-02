import SwiftUI
import AVKit
import UIKit

// MARK: - Глобальный менеджер сессии мини-плеера

/// Удерживает живой `PlayerViewModel` при сворачивании полноэкранного плеера в миниатюру,
/// обеспечивая мгновенное переключение без повторной буферизации и разрыва WatchParty.
@MainActor
final class PlayerMiniSessionManager: ObservableObject {
    static let shared = PlayerMiniSessionManager()

    @Published private(set) var activeViewModel: PlayerViewModel?
    @Published var isExpandedPresented: Bool = false

    private init() {}

    var isMiniVisible: Bool {
        activeViewModel != nil && !isExpandedPresented
    }

    func isManaging(_ vm: PlayerViewModel) -> Bool {
        activeViewModel === vm
    }

    /// Сворачивает активный плеер в плавающий мини-плеер поверх интерфейса приложения.
    func minimize(vm: PlayerViewModel) {
        if let existing = activeViewModel, existing !== vm {
            existing.prepareForDismiss()
            existing.cleanup(preserveSharedServices: true)
        }
        if vm.isPiPActive {
            vm.pipController?.stopPictureInPicture()
        }
        vm.isInterfaceLocked = false
        if vm.isClipMode {
            vm.isClipMode = false
        }
        activeViewModel = vm
        isExpandedPresented = false
    }

    /// Сворачивает плеер обратно в миниатюру из развёрнутого состояния.
    func collapseFromExpanded() {
        guard activeViewModel != nil else { return }
        isExpandedPresented = false
    }

    /// Разворачивает мини-плеер обратно в полноэкранный режим без перебуферизации.
    func expand() {
        guard activeViewModel != nil else { return }
        isExpandedPresented = true
    }

    /// Полностью закрывает мини-плеер и освобождает ресурсы.
    /// - Parameter leaveWatchParty: явное закрытие пользователем завершает совместный просмотр,
    ///   а служебная замена сессии (переход в новую WatchParty) — нет.
    func close(preserveSharedServices: Bool = false, leaveWatchParty: Bool = false) {
        guard let vm = activeViewModel else {
            isExpandedPresented = false
            return
        }
        isExpandedPresented = false
        activeViewModel = nil
        if leaveWatchParty {
            WatchPartyRepository.shared.leaveSession()
        }
        vm.prepareForDismiss()
        vm.cleanup(preserveSharedServices: preserveSharedServices)
    }

    /// Закрывает предыдущую мини-сессию перед запуском нового фильма, не трогая общие аудио/прокси сервисы.
    func closeForReplacement(except incoming: PlayerViewModel) {
        guard let existing = activeViewModel, existing !== incoming else { return }
        close(preserveSharedServices: true)
    }
}

// MARK: - Плавающий мини-плеер (нативная физика iOS PiP + Liquid Glass)
//
// • Плавный свободный ресайз щипком в реальном времени (от компактного окна до ширины экрана,
//   выбранный размер запоминается) с мягким резиновым сопротивлением на границах.
// • Перетаскивание с учётом скорости броска и плавной привязкой к 4 углам (угол запоминается).
// • Вывод за левый/правый край плавно размывает видео под матовым стеклом и прячет окно на боковую полку
//   (видео продолжает играть, возврат — тапом по язычку или свайпом обратно).
// • Осознанное закрытие: крестик в HUD или перетаскивание в магнитную зону «×» внизу экрана.
// • Без постоянной полосы прогресса поверх кадра; аккуратный полупрозрачный прогресс живёт внутри HUD.

private enum MiniPlayerCorner: String, CaseIterable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    var isLeading: Bool { self == .topLeading || self == .bottomLeading }
    var isTop: Bool { self == .topLeading || self == .topTrailing }

    static func make(top: Bool, leading: Bool) -> MiniPlayerCorner {
        switch (top, leading) {
        case (true, true): return .topLeading
        case (true, false): return .topTrailing
        case (false, true): return .bottomLeading
        case (false, false): return .bottomTrailing
        }
    }
}

private struct MiniPlayerAppearModifier: ViewModifier {
    let isActive: Bool
    let scale: CGFloat
    let blurRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(isActive ? scale : 1.0)
            .blur(radius: isActive ? blurRadius : 0)
            .opacity(isActive ? 0 : 1)
    }
}

struct FloatingMiniPlayerView: View {
    @ObservedObject var manager: PlayerMiniSessionManager
    let containerSize: CGSize

    var body: some View {
        if let vm = manager.activeViewModel, manager.isMiniVisible {
            FloatingMiniPlayerOverlay(
                vm: vm,
                manager: manager,
                containerSize: containerSize
            )
            .transition(.asymmetric(
                insertion: .modifier(
                    active: MiniPlayerAppearModifier(isActive: true, scale: 0.78, blurRadius: 14),
                    identity: MiniPlayerAppearModifier(isActive: false, scale: 1.0, blurRadius: 0)
                ),
                removal: .modifier(
                    active: MiniPlayerAppearModifier(isActive: true, scale: 0.86, blurRadius: 10),
                    identity: MiniPlayerAppearModifier(isActive: false, scale: 1.0, blurRadius: 0)
                )
            ))
        }
    }
}

private struct FloatingMiniPlayerOverlay: View {
    @ObservedObject var vm: PlayerViewModel
    @ObservedObject var manager: PlayerMiniSessionManager
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared

    let containerSize: CGSize

    @AppStorage("miniPlayerCorner") private var storedCorner: String = MiniPlayerCorner.bottomTrailing.rawValue
    @AppStorage("miniPlayerWidth") private var storedWidth: Double = 216

    @State private var stashedSide: HorizontalEdge?
    @State private var dragTranslation: CGSize = .zero
    @State private var isDragging = false
    @State private var pinchScale: CGFloat = 1.0
    @State private var isPinching = false
    @State private var hitPinchBoundary = false
    @State private var isOverCloseTarget = false
    @State private var isClosing = false
    @State private var showControls = false
    @State private var seekBackPulse = false
    @State private var seekForwardPulse = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    // MARK: Геометрия и пропорции

    private let horizontalInset: CGFloat = 12
    private let topReserved: CGFloat = 56      // не перекрываем верхнюю навигационную панель
    private let bottomReserved: CGFloat = 78   // не перекрываем плавающий таб-бар
    private let stashPeek: CGFloat = 38        // видимый стеклянный язычок спрятанного окна
    private let closeTargetSize: CGFloat = 62
    private let closeTargetRadius: CGFloat = 72

    private var minCardWidth: CGFloat { 156 }

    private var maxCardWidth: CGFloat {
        max(minCardWidth, containerSize.width - horizontalInset * 2)
    }

    private var clampedStoredWidth: CGFloat {
        min(maxCardWidth, max(minCardWidth, CGFloat(storedWidth)))
    }

    /// Текущая ширина карточки в реальном времени (свободный ресайз + резиновое сопротивление на краях).
    private var liveCardWidth: CGFloat {
        let raw = clampedStoredWidth * pinchScale
        if raw < minCardWidth {
            return minCardWidth - rubberBand(minCardWidth - raw, limit: 22)
        } else if raw > maxCardWidth {
            return maxCardWidth + rubberBand(raw - maxCardWidth, limit: 26)
        }
        return raw
    }

    private var cardSize: CGSize {
        let w = liveCardWidth
        return CGSize(width: w, height: (w * 9.0 / 16.0).rounded())
    }

    /// Нормализованный коэффициент размера `0...1` для пропорционального масштабирования кнопок и скруглений.
    private var sizeRatio: CGFloat {
        let span = max(1, maxCardWidth - minCardWidth)
        return min(1, max(0, (liveCardWidth - minCardWidth) / span))
    }

    private var cardCornerRadius: CGFloat {
        15 + 7 * sizeRatio
    }

    private var corner: MiniPlayerCorner {
        MiniPlayerCorner(rawValue: storedCorner) ?? .bottomTrailing
    }

    private var topBound: CGFloat { topReserved + cardSize.height / 2 }
    private var bottomBound: CGFloat { max(topBound, containerSize.height - bottomReserved - cardSize.height / 2) }
    private var leadingBound: CGFloat { horizontalInset + cardSize.width / 2 }
    private var trailingBound: CGFloat { max(leadingBound, containerSize.width - horizontalInset - cardSize.width / 2) }

    private var closeTargetCenter: CGPoint {
        CGPoint(x: containerSize.width / 2, y: containerSize.height - 36)
    }

    private func centerPoint(for target: MiniPlayerCorner) -> CGPoint {
        CGPoint(
            x: target.isLeading ? leadingBound : trailingBound,
            y: target.isTop ? topBound : bottomBound
        )
    }

    private func stashedX(_ side: HorizontalEdge) -> CGFloat {
        side == .leading
            ? stashPeek - cardSize.width / 2
            : containerSize.width - stashPeek + cardSize.width / 2
    }

    /// Точка покоя без учёта активного жеста.
    private var restingCenter: CGPoint {
        let base = centerPoint(for: corner)
        if let stashedSide {
            return CGPoint(x: stashedX(stashedSide), y: base.y)
        }
        return base
    }

    private func rawCenter(_ translation: CGSize) -> CGPoint {
        CGPoint(x: restingCenter.x + translation.width, y: restingCenter.y + translation.height)
    }

    /// Плавное магнитное притяжение к цели «×» по мере приближения пальца (без телепортации).
    private var closePullProgress: CGFloat {
        guard showsCloseTarget else { return 0 }
        let raw = rawCenter(dragTranslation)
        let dist = hypot(raw.x - closeTargetCenter.x, raw.y - closeTargetCenter.y)
        let outer = closeTargetRadius * 1.95
        guard dist < outer else { return 0 }
        let t = max(0, min(1, (outer - dist) / max(1, outer - closeTargetRadius)))
        return t * t * 0.24
    }

    /// Визуальный центр карточки с резинкой у краёв и плавным притяжением к зоне закрытия.
    private var displayCenter: CGPoint {
        if isClosing {
            return closeTargetCenter
        }
        let raw = rawCenter(dragTranslation)
        var y = raw.y
        if y < topBound {
            y = topBound - rubberBand(topBound - y, limit: 54)
        }
        let maxY = containerSize.height - cardSize.height * 0.22
        if y > maxY {
            y = maxY + rubberBand(y - maxY, limit: 36)
        }
        var x = raw.x
        let minX = stashedX(.leading)
        let maxX = stashedX(.trailing)
        if x < minX {
            x = minX - rubberBand(minX - x, limit: 34)
        } else if x > maxX {
            x = maxX + rubberBand(x - maxX, limit: 34)
        }

        let clamped = CGPoint(x: x, y: y)
        if isOverCloseTarget {
            return CGPoint(
                x: clamped.x + (closeTargetCenter.x - clamped.x) * 0.80,
                y: clamped.y + (closeTargetCenter.y - clamped.y) * 0.80
            )
        }
        if closePullProgress > 0 {
            return CGPoint(
                x: clamped.x + (closeTargetCenter.x - clamped.x) * closePullProgress,
                y: clamped.y + (closeTargetCenter.y - clamped.y) * closePullProgress
            )
        }
        return clamped
    }

    /// Непрерывная степень «спрятанности» у края (`0...1`) — плавно включает блюр и стеклянный язычок прямо в процессе перетаскивания.
    private var liveStashState: (side: HorizontalEdge?, progress: CGFloat) {
        if let side = stashedSide {
            guard isDragging else { return (side, 1.0) }
            let inward = side == .leading ? max(0, dragTranslation.width) : max(0, -dragTranslation.width)
            let span = max(56, min(cardSize.width * 0.48, 110))
            let progress = min(1, max(0, 1.0 - inward / span))
            return (side, progress)
        }

        guard isDragging, !isOverCloseTarget, !isPinching else { return (nil, 0) }
        let raw = rawCenter(dragTranslation)
        let offLeft = max(0, leadingBound - raw.x)
        let offRight = max(0, raw.x - trailingBound)
        let triggerSpan = max(52, min(cardSize.width * 0.42, 96))

        if offLeft > 6 {
            return (.leading, min(1, (offLeft - 6) / triggerSpan))
        }
        if offRight > 6 {
            return (.trailing, min(1, (offRight - 6) / triggerSpan))
        }
        return (nil, 0)
    }

    private func rubberBand(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0 else { return 0 }
        return limit * (1 - 1 / (distance / limit * 0.55 + 1))
    }

    private var showsCloseTarget: Bool {
        isDragging && !isPinching && stashedSide == nil && hypot(dragTranslation.width, dragTranslation.height) > 20
    }

    private var isControlsVisible: Bool {
        showControls && stashedSide == nil && !isDragging && !isPinching && !isClosing
    }

    private var cardScale: CGFloat {
        if isClosing { return 0.16 }
        if isOverCloseTarget { return 0.56 }
        if isDragging && stashedSide == nil { return 1.025 }
        return 1.0
    }

    private var compactSubtitle: String? {
        if !vm.isMovie, let season = vm.currentSeason, let episode = vm.currentEpisode {
            return "\(season) сезон · \(episode) серия"
        }
        return vm.fallbackTitle.isEmpty ? nil : vm.fallbackTitle
    }

    private var shouldShowStandaloneBuffering: Bool {
        !isControlsVisible && stashedSide == nil && !isPinching && (vm.isLoading || vm.isBuffering) && vm.error == nil
    }

    // MARK: Body

    var body: some View {
        // Оба слоя позиционируются через .offset относительно (ширина/2, верх),
        // поэтому область касаний никогда не растягивается на весь экран.
        ZStack(alignment: .top) {
            card
                .offset(
                    x: displayCenter.x - containerSize.width / 2,
                    y: displayCenter.y - cardSize.height / 2
                )

            // Цель «×» поверх карточки: окно визуально «затягивается» в неё.
            closeTarget
                .offset(
                    x: closeTargetCenter.x - containerSize.width / 2,
                    y: closeTargetCenter.y - closeTargetSize / 2
                )
                .allowsHitTesting(false)
        }
        .onAppear {
            if !vm.isPlaying {
                withAnimation(.spring(duration: 0.38, bounce: 0.08)) {
                    showControls = true
                }
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
        }
    }

    // MARK: Цель закрытия

    private var closeTarget: some View {
        VStack(spacing: 6) {
            if isOverCloseTarget {
                Text("Закрыть")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1)
                    .transition(.opacity.combined(with: .scale(scale: 0.88)).combined(with: .offset(y: 4)))
            }

            Image(systemName: "xmark")
                .font(.system(size: isOverCloseTarget ? 22 : 19, weight: .bold))
                .foregroundStyle(isOverCloseTarget ? Color.white : Color.white.opacity(0.92))
                .glassForeground(isEnabled: !isOverCloseTarget)
                .frame(width: closeTargetSize, height: closeTargetSize)
                .background {
                    Circle()
                        .fill(Color.red.opacity(isOverCloseTarget ? 0.84 : 0))
                }
                .glassEffect(.regular, in: .circle)
                .scaleEffect(isOverCloseTarget ? 1.15 : (showsCloseTarget ? 1.0 : 0.65))
                .shadow(color: .black.opacity(0.32), radius: 12, x: 0, y: 5)
        }
        .offset(y: isOverCloseTarget ? -12 : 0)
        .opacity(showsCloseTarget || isClosing ? 1 : 0)
        .blur(radius: showsCloseTarget || isClosing ? 0 : 8)
        .animation(.spring(duration: 0.34, bounce: 0.2), value: isOverCloseTarget)
        .animation(.spring(duration: 0.32, bounce: 0.14), value: showsCloseTarget)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }

    // MARK: Карточка

    private var card: some View {
        let stash = liveStashState
        let stashProgress = stash.progress
        let shape = RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)

        return ZStack {
            Color.black

            // 1. Живой видеослой с плавным блюром при уходе в боковую полку или закрытии
            VideoLayerView(
                player: vm.player,
                pipController: $miniPipController,
                videoGravity: .resizeAspectFill
            )
            .scaleEffect(1.0 + 0.08 * stashProgress)
            .blur(radius: 12 * stashProgress + (isOverCloseTarget ? 5 : 0) + (isClosing ? 10 : 0))
            .saturation(1.0 + 0.24 * Double(stashProgress))
            .allowsHitTesting(false)

            // 2. Индикатор WatchParty при скрытых контролах
            if watchPartyRepo.isConnected && !isControlsVisible && stashProgress < 0.2 {
                VStack {
                    HStack {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                            .shadow(color: .black.opacity(0.6), radius: 2, x: 0, y: 1)
                            .padding(9)
                        Spacer()
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // 3. Индикатор буферизации при скрытом HUD
            if shouldShowStandaloneBuffering && stashProgress < 0.3 {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white.opacity(0.88))
                    .frame(width: 38, height: 38)
                    .glassEffect(.regular, in: .circle)
                    .allowsHitTesting(false)
                    .transition(.blurFade)
            }

            // 4. Слой контролов с многослойной анимацией появления (в стиле основного HUD плеера)
            controlsOverlay

            // 5. Матовый Liquid Glass слой и язычок при сворачивании на боковую полку
            if let side = stash.side, stashProgress > 0.005 {
                stashedGlassOverlay(side: side, progress: stashProgress, shape: shape)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(Color.white.opacity(0.18 + 0.18 * Double(stashProgress)), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .shadow(
            color: .black.opacity(isDragging ? 0.52 : 0.40),
            radius: isDragging ? 26 : 18,
            x: 0,
            y: isDragging ? 14 : 8
        )
        .shadow(color: .black.opacity(0.22), radius: 4, x: 0, y: 2)
        .scaleEffect(cardScale)
        .opacity(isClosing ? 0 : 1)
        .environment(\.colorScheme, .dark)
        .contentShape(shape)
        .onTapGesture {
            handleTap()
        }
        .gesture(dragGesture)
        .simultaneousGesture(magnifyGesture)
        .onAppear {
            if let pip = miniPipController {
                vm.pipController = pip
            }
        }
        .onChange(of: miniPipController) { _, newPip in
            if let newPip {
                vm.pipController = newPip
            }
        }
        .onDisappear {
            if let pip = miniPipController, vm.pipController === pip {
                vm.pipController = nil
            }
        }
        .onChange(of: vm.isPlaying) { _, playing in
            if playing {
                scheduleAutoHideControls()
            } else if stashedSide == nil {
                hideControlsTask?.cancel()
                showControls = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Мини-плеер: \(vm.fallbackTitle)")
        .accessibilityAction(named: Text("Развернуть")) { expand() }
        .accessibilityAction(named: Text(vm.isPlaying ? "Пауза" : "Воспроизвести")) { vm.togglePlayPause() }
        .accessibilityAction(named: Text("Закрыть")) { closeAnimated() }
    }

    // MARK: Боковая полка (Liquid Glass блюр + индикатор воспроизведения)

    private func stashedGlassOverlay(
        side: HorizontalEdge,
        progress: CGFloat,
        shape: RoundedRectangle
    ) -> some View {
        ZStack(alignment: side == .leading ? .trailing : .leading) {
            // Нативный Liquid Glass блюр поверх аппаратного видеослоя — пропускает мягкое свечение фильма
            Color.black.opacity(0.24)
                .glassEffect(.regular, in: shape)

            VStack(spacing: 5) {
                Image(systemName: side == .leading ? "chevron.compact.right" : "chevron.compact.left")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .glassForeground()

                if !vm.isPlaying {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.76))
                        .glassForeground()
                } else if watchPartyRepo.isConnected {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                        .shadow(color: .green.opacity(0.6), radius: 3)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .glassForeground()
                        .symbolEffect(.variableColor.iterative, isActive: vm.isPlaying)
                }
            }
            .frame(width: stashPeek)
            .scaleEffect(0.84 + 0.16 * progress)
            .blur(radius: (1 - progress) * 6)
        }
        .opacity(Double(progress))
        .allowsHitTesting(false)
    }

    // MARK: Контролы с многослойной анимацией

    private var controlsOverlay: some View {
        let visible = isControlsVisible
        let topBtnSize = (28 + 6 * sizeRatio).rounded()
        let topIconSize = 11.5 + 2.5 * sizeRatio
        let playSize = (38 + 14 * sizeRatio).rounded()
        let playIconSize = 16 + 6 * sizeRatio
        let skipSize = (28 + 10 * sizeRatio).rounded()
        let skipIconSize = 12 + 3.5 * sizeRatio
        let centerSpacing = 10 + 14 * sizeRatio
        let showSkipButtons = liveCardWidth >= 174
        let footerFontSize = 10 + 2 * sizeRatio
        let hudAnim: Animation = visible
            ? .spring(duration: 0.36, bounce: 0.08)
            : .easeOut(duration: 0.24)

        return ZStack {
            LinearGradient(
                colors: [
                    Color.black.opacity(0.48),
                    Color.black.opacity(0.14),
                    Color.black.opacity(0.56)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            GlassEffectContainer(spacing: 10) {
                ZStack {
                    VStack(spacing: 0) {
                        HStack {
                            miniButton(
                                icon: "arrow.up.left.and.arrow.down.right",
                                size: topBtnSize,
                                iconSize: topIconSize,
                                id: "miniExpand",
                                label: "Развернуть на весь экран"
                            ) {
                                expand()
                            }

                            Spacer()

                            miniButton(
                                icon: "xmark",
                                size: topBtnSize,
                                iconSize: topIconSize,
                                id: "miniClose",
                                label: "Закрыть мини-плеер"
                            ) {
                                closeAnimated()
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                        .offset(y: visible ? 0 : -8)
                        .scaleEffect(visible ? 1.0 : 0.92, anchor: .top)

                        Spacer(minLength: 0)

                        VStack(spacing: 5) {
                            HStack(spacing: 6) {
                                if watchPartyRepo.isConnected {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                }
                                if let subtitle = compactSubtitle {
                                    Text(subtitle)
                                        .font(.system(size: footerFontSize, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                MiniPlayerRemainingLabel(timeTracker: vm.timeTracker, fontSize: footerFontSize)
                            }

                            MiniPlayerControlsProgressBar(timeTracker: vm.timeTracker)
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .offset(y: visible ? 0 : 8)
                        .allowsHitTesting(false)
                    }

                    HStack(spacing: centerSpacing) {
                        if showSkipButtons {
                            miniButton(
                                icon: "gobackward.10",
                                size: skipSize,
                                iconSize: skipIconSize,
                                id: "miniBack",
                                label: "Назад на 10 секунд"
                            ) {
                                vm.seek(by: -10)
                                pulse($seekBackPulse)
                                scheduleAutoHideControls()
                            }
                            .scaleEffect(seekBackPulse ? 0.84 : 1.0)
                            .animation(.spring(duration: 0.24, bounce: 0.35), value: seekBackPulse)
                        }

                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            vm.togglePlayPause()
                            scheduleAutoHideControls()
                        } label: {
                            Group {
                                if vm.isLoading || vm.isBuffering {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.white.opacity(0.88))
                                } else {
                                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: playIconSize, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .glassForeground()
                                        .contentTransition(.symbolEffect(.replace))
                                        .offset(x: vm.isPlaying ? 0 : 1)
                                }
                            }
                            .frame(width: playSize, height: playSize)
                            .contentShape(Circle())
                        }
                        .buttonStyle(.glassPress)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .glassEffectID("miniPlay", in: miniGlassNS)
                        .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")

                        if showSkipButtons {
                            miniButton(
                                icon: "goforward.10",
                                size: skipSize,
                                iconSize: skipIconSize,
                                id: "miniForward",
                                label: "Вперёд на 10 секунд"
                            ) {
                                vm.seek(by: 10)
                                pulse($seekForwardPulse)
                                scheduleAutoHideControls()
                            }
                            .scaleEffect(seekForwardPulse ? 0.84 : 1.0)
                            .animation(.spring(duration: 0.24, bounce: 0.35), value: seekForwardPulse)
                        }
                    }
                    .scaleEffect(visible ? 1.0 : 0.84)
                }
            }
        }
        .opacity(visible ? 1 : 0)
        .blur(radius: visible ? 0 : 12)
        .animation(hudAnim, value: visible)
        .allowsHitTesting(visible)
    }

    private func miniButton(
        icon: String,
        size: CGFloat,
        iconSize: CGFloat,
        id: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID(id, in: miniGlassNS)
        .accessibilityLabel(label)
    }

    private func pulse(_ flag: Binding<Bool>) {
        flag.wrappedValue = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            flag.wrappedValue = false
        }
    }

    // MARK: Действия

    private func handleTap() {
        guard !isClosing, !isPinching else { return }
        if let side = stashedSide {
            unstash(toLeading: side == .leading)
            return
        }
        showControls.toggle()
        if showControls {
            scheduleAutoHideControls()
        } else {
            hideControlsTask?.cancel()
        }
    }

    private func expand() {
        hideControlsTask?.cancel()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        manager.expand()
    }

    private func closeAnimated() {
        guard !isClosing else { return }
        hideControlsTask?.cancel()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation(.easeIn(duration: 0.22)) {
            isClosing = true
        }
        let targetVM = vm
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(210))
            if manager.isManaging(targetVM) {
                manager.close(leaveWatchParty: true)
            }
        }
    }

    private func unstash(toLeading: Bool) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        withAnimation(.spring(duration: 0.44, bounce: 0.16)) {
            storedCorner = MiniPlayerCorner.make(top: corner.isTop, leading: toLeading).rawValue
            stashedSide = nil
            dragTranslation = .zero
        }
        if !vm.isPlaying {
            showControls = true
        }
    }

    // MARK: Жесты (перетаскивание с инерцией + свободный ресайз щипком)

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { value in
                guard !isClosing, !isPinching else { return }
                if !isDragging {
                    hideControlsTask?.cancel()
                    withAnimation(.spring(duration: 0.26, bounce: 0.16)) {
                        isDragging = true
                    }
                }
                dragTranslation = value.translation

                guard stashedSide == nil else { return }
                let raw = rawCenter(value.translation)
                let distance = hypot(raw.x - closeTargetCenter.x, raw.y - closeTargetCenter.y)
                let threshold = isOverCloseTarget ? closeTargetRadius + 20 : closeTargetRadius
                let over = distance < threshold
                if over != isOverCloseTarget {
                    if over {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    } else {
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    withAnimation(.spring(duration: 0.34, bounce: 0.18)) {
                        isOverCloseTarget = over
                    }
                }
            }
            .onEnded { value in
                guard !isClosing, !isPinching else { return }
                handleDragEnd(value)
            }
    }

    private func handleDragEnd(_ value: DragGesture.Value) {
        let translation = value.translation
        let velocity = value.velocity
        let raw = rawCenter(translation)

        if isOverCloseTarget {
            isDragging = false
            closeAnimated()
            return
        }

        // Проекция по реальной скорости жеста (физическое замедление в стиле системного PiP)
        let projected = CGPoint(
            x: raw.x + velocity.width * 0.16,
            y: raw.y + velocity.height * 0.16
        )
        let goesTop = abs(projected.y - topBound) < abs(projected.y - bottomBound)

        var newStash: HorizontalEdge? = stashedSide
        var newLeading = corner.isLeading

        if let side = stashedSide {
            let inward = side == .leading ? translation.width : -translation.width
            let inwardVelocity = side == .leading ? velocity.width : -velocity.width
            if inward > 42 || inwardVelocity > 360 {
                newStash = nil
                newLeading = side == .leading
            }
        } else {
            let offLeft = max(0, leadingBound - raw.x)
            let offRight = max(0, raw.x - trailingBound)
            let stashThreshold = max(56, min(cardSize.width * 0.40, 96))
            let isHorizontalFlick = abs(velocity.width) > 680 && abs(velocity.width) > abs(velocity.height) * 1.65

            if offLeft >= stashThreshold || (offLeft > 22 && isHorizontalFlick && velocity.width < 0) {
                newStash = .leading
                newLeading = true
            } else if offRight >= stashThreshold || (offRight > 22 && isHorizontalFlick && velocity.width > 0) {
                newStash = .trailing
                newLeading = false
            } else {
                newLeading = abs(projected.x - leadingBound) < abs(projected.x - trailingBound)
            }
        }

        let newCorner = MiniPlayerCorner.make(top: goesTop, leading: newLeading)
        let changedStash = newStash != stashedSide
        let speed = hypot(velocity.width, velocity.height)
        let settleDuration: Double = speed > 900 ? 0.38 : 0.46
        let settleBounce: Double = speed > 900 ? 0.18 : 0.12

        if changedStash || newCorner != corner {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }

        withAnimation(.spring(duration: settleDuration, bounce: settleBounce)) {
            isDragging = false
            isOverCloseTarget = false
            stashedSide = newStash
            storedCorner = newCorner.rawValue
            dragTranslation = .zero
        }

        if newStash != nil {
            showControls = false
        } else if changedStash && !vm.isPlaying {
            showControls = true
        } else if showControls {
            scheduleAutoHideControls()
        }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard stashedSide == nil, !isClosing else { return }
                if !isPinching {
                    isPinching = true
                    hideControlsTask?.cancel()
                    if showControls {
                        showControls = false
                    }
                    if isDragging {
                        withAnimation(.spring(duration: 0.26, bounce: 0.14)) {
                            isDragging = false
                            isOverCloseTarget = false
                            dragTranslation = .zero
                        }
                    }
                }
                pinchScale = value.magnification

                let rawWidth = clampedStoredWidth * value.magnification
                let atBoundary = rawWidth <= minCardWidth || rawWidth >= maxCardWidth
                if atBoundary && !hitPinchBoundary {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                hitPinchBoundary = atBoundary
            }
            .onEnded { value in
                guard !isClosing else { return }
                let finalWidth = min(maxCardWidth, max(minCardWidth, clampedStoredWidth * value.magnification))
                hitPinchBoundary = false
                withAnimation(.spring(duration: 0.42, bounce: 0.16)) {
                    storedWidth = Double(finalWidth)
                    pinchScale = 1.0
                    isPinching = false
                }
            }
    }

    // MARK: Автоскрытие контролов

    private func scheduleAutoHideControls() {
        hideControlsTask?.cancel()
        guard vm.isPlaying, showControls else { return }
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if vm.isPlaying && !isDragging && !isPinching {
                showControls = false
            }
        }
    }
}

// MARK: - Изолированные подписчики на время (не перерисовывают видеослой)

private struct MiniPlayerControlsProgressBar: View {
    @ObservedObject var timeTracker: PlayerTimeTracker

    private var progress: Double {
        guard timeTracker.currentDuration > 0 else { return 0 }
        return min(1, max(0, timeTracker.currentTime / timeTracker.currentDuration))
    }

    private var buffered: Double {
        min(1, max(progress, timeTracker.bufferedProgress))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))

                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: geo.size.width * buffered)

                Capsule()
                    .fill(Color.white.opacity(0.90))
                    .frame(width: geo.size.width * progress)
            }
        }
        .frame(height: 3)
    }
}

private struct MiniPlayerRemainingLabel: View {
    @ObservedObject var timeTracker: PlayerTimeTracker
    var fontSize: CGFloat = 10.5

    private var text: String? {
        let duration = timeTracker.currentDuration
        guard duration.isFinite, duration > 0 else { return nil }
        let remaining = max(0, Int((duration - timeTracker.currentTime).rounded()))
        let h = remaining / 3600
        let m = (remaining % 3600) / 60
        let s = remaining % 60
        return h > 0
            ? String(format: "-%d:%02d:%02d", h, m, s)
            : String(format: "-%d:%02d", m, s)
    }

    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
        }
    }
}
