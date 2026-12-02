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

    private var portraitRestoreTask: Task<Void, Never>?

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
        restorePortraitAfterMinimize()
    }

    /// Сворачивает плеер обратно в миниатюру из развёрнутого состояния.
    func collapseFromExpanded() {
        guard activeViewModel != nil else { return }
        isExpandedPresented = false
        restorePortraitAfterMinimize()
    }

    /// Разворачивает мини-плеер обратно в полноэкранный режим без перебуферизации.
    func expand() {
        guard activeViewModel != nil else { return }
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil
        isExpandedPresented = true
    }

    /// Полностью закрывает мини-плеер и освобождает ресурсы.
    /// - Parameter leaveWatchParty: явное закрытие пользователем завершает совместный просмотр,
    ///   а служебная замена сессии (переход в новую WatchParty) — нет.
    func close(preserveSharedServices: Bool = false, leaveWatchParty: Bool = false) {
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil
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
        AppDelegate.lockToPortrait()
    }

    /// Закрывает предыдущую мини-сессию перед запуском нового фильма, не трогая общие аудио/прокси сервисы.
    func closeForReplacement(except incoming: PlayerViewModel) {
        guard let existing = activeViewModel, existing !== incoming else { return }
        close(preserveSharedServices: true)
    }

    /// Гарантирует возврат портретной ориентации после сворачивания fullScreenCover.
    private func restorePortraitAfterMinimize() {
        portraitRestoreTask?.cancel()
        AppDelegate.lockToPortrait()
        portraitRestoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(360))
            guard let self, !Task.isCancelled, !self.isExpandedPresented else { return }
            AppDelegate.lockToPortrait()
        }
    }
}

// MARK: - Плавающий мини-плеер (iOS PiP + Liquid Glass + Metal Genie и физическая инерция)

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

private struct MiniPlayerControlsTransitionModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 0 : 1)
            .scaleEffect(isActive ? 0.92 : 1.0)
            .blur(radius: isActive ? 9 : 0)
    }
}

/// Аналитическая 2D-пружина с реальной начальной скоростью броска (120Hz без дискретизации).
private struct MiniPlayerInertialSpring {
    let start: CGPoint
    let target: CGPoint
    let initialVelocity: CGSize
    let omega: Double
    let zeta: Double

    func evaluate(at t: Double) -> (position: CGPoint, velocity: CGSize) {
        let dt = max(0, t)
        let omegaD = omega * sqrt(max(0.01, 1.0 - zeta * zeta))
        let decay = exp(-zeta * omega * dt)
        let cosT = cos(omegaD * dt)
        let sinT = sin(omegaD * dt)

        let dx = Double(start.x - target.x)
        let dy = Double(start.y - target.y)
        let vx0 = Double(initialVelocity.width)
        let vy0 = Double(initialVelocity.height)

        let bx = (vx0 + zeta * omega * dx) / omegaD
        let by = (vy0 + zeta * omega * dy) / omegaD

        let x = Double(target.x) + decay * (dx * cosT + bx * sinT)
        let y = Double(target.y) + decay * (dy * cosT + by * sinT)

        let vx = decay * ((-zeta * omega * dx + omegaD * bx) * cosT + (-zeta * omega * bx - omegaD * dx) * sinT)
        let vy = decay * ((-zeta * omega * dy + omegaD * by) * cosT + (-zeta * omega * by - omegaD * dy) * sinT)

        return (CGPoint(x: x, y: y), CGSize(width: vx, height: vy))
    }
}

/// Зафиксированное состояние геометрии, скорости броска и кадра для 120fps Metal-схлопывания.
private struct MiniPlayerClosingSnapshot {
    let frame: UIImage?
    let cardCenter: CGPoint
    let cardSize: CGSize
    let cornerRadius: CGFloat
    let sinkPos: CGPoint
    let initialPull: CGFloat
    let releaseVelocity: CGSize
    let startDate: Date
    let duration: TimeInterval
    let showBottomOrb: Bool

    var spring: MiniPlayerInertialSpring {
        MiniPlayerInertialSpring(
            start: cardCenter,
            target: sinkPos,
            initialVelocity: releaseVelocity,
            omega: 14.2,
            zeta: 0.72
        )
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
    @AppStorage("miniPlayerWidth") private var storedWidth: Double = 228

    @State private var stashedSide: HorizontalEdge?
    @State private var dragTranslation: CGSize = .zero
    @State private var dragVelocity: CGSize = .zero
    @State private var isDragging = false
    @State private var pinchScale: CGFloat = 1.0
    @State private var isPinching = false
    @State private var hitPinchBoundary = false
    @State private var isOverCloseTarget = false
    @State private var reboundScale: CGFloat = 1.0
    @State private var liveVideoFrame: UIImage?
    @State private var closingSnapshot: MiniPlayerClosingSnapshot?
    @State private var showControls = false
    @State private var seekBackPulse = false
    @State private var seekForwardPulse = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var frameRefreshTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    // MARK: Геометрия и пропорции

    private let horizontalInset: CGFloat = 12
    private let topReserved: CGFloat = 56
    private let bottomReserved: CGFloat = 78
    private let stashPeek: CGFloat = 42
    private let closeTargetSize: CGFloat = 54
    private let closeTargetRadius: CGFloat = 78

    private var isClosing: Bool { closingSnapshot != nil }

    private var minCardWidth: CGFloat { 164 }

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
            return minCardWidth - rubberBand(minCardWidth - raw, limit: 20)
        } else if raw > maxCardWidth {
            return maxCardWidth + rubberBand(raw - maxCardWidth, limit: 24)
        }
        return raw
    }

    private var cardSize: CGSize {
        let w = liveCardWidth
        return CGSize(width: w, height: (w * 9.0 / 16.0).rounded())
    }

    /// Нормализованный коэффициент размера `0...1` для пропорциональной адаптации всех элементов.
    private var sizeRatio: CGFloat {
        let span = max(1, maxCardWidth - minCardWidth)
        return min(1, max(0, (liveCardWidth - minCardWidth) / span))
    }

    private var cardCornerRadius: CGFloat {
        16 + 8 * sizeRatio
    }

    private var corner: MiniPlayerCorner {
        MiniPlayerCorner(rawValue: storedCorner) ?? .bottomTrailing
    }

    private var topBound: CGFloat { topReserved + cardSize.height / 2 }
    private var bottomBound: CGFloat { max(topBound, containerSize.height - bottomReserved - cardSize.height / 2) }
    private var leadingBound: CGFloat { horizontalInset + cardSize.width / 2 }
    private var trailingBound: CGFloat { max(leadingBound, containerSize.width - horizontalInset - cardSize.width / 2) }

    /// Чистая позиция сферы «×» над плавающим таб-баром (никогда не наезжает на вкладки).
    private var closeTargetCenter: CGPoint {
        CGPoint(
            x: containerSize.width / 2,
            y: max(topBound + 48, containerSize.height - 108)
        )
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

    /// Непрерывная сила Genie-искажения и уменьшения `0...1` по мере приближения к крестику.
    private var liveGeniePull: CGFloat {
        guard showsCloseTarget else { return 0 }
        let raw = rawCenter(dragTranslation)
        let dist = hypot(raw.x - closeTargetCenter.x, raw.y - closeTargetCenter.y)
        let outer = closeTargetRadius * 2.6
        guard dist < outer else { return 0 }
        let linear = max(0, min(1, (outer - dist) / max(1, outer - closeTargetRadius * 0.45)))
        let smooth = linear * linear * (3 - 2 * linear)
        return isOverCloseTarget ? max(0.82, smooth) : smooth * 0.78
    }

    /// Пока карточка в зоне Genie-притяжения, её рисует GPU Metal-шейдер (уменьшение + сужение к крестику).
    private var isLiveMetalWarpActive: Bool {
        !isClosing && liveGeniePull > 0.015 && liveVideoFrame != nil
    }

    private var displayCenter: CGPoint {
        let raw = rawCenter(dragTranslation)
        var y = raw.y
        if y < topBound {
            y = topBound - rubberBand(topBound - y, limit: 52)
        }
        let maxY = containerSize.height - cardSize.height * 0.20
        if y > maxY {
            y = maxY + rubberBand(y - maxY, limit: 34)
        }
        var x = raw.x
        let minX = stashedX(.leading)
        let maxX = stashedX(.trailing)
        if x < minX {
            x = minX - rubberBand(minX - x, limit: 32)
        } else if x > maxX {
            x = maxX + rubberBand(x - maxX, limit: 32)
        }

        let clamped = CGPoint(x: x, y: y)
        if liveGeniePull > 0 {
            let tug = liveGeniePull * 0.24
            return CGPoint(
                x: clamped.x + (closeTargetCenter.x - clamped.x) * tug,
                y: clamped.y + (closeTargetCenter.y - clamped.y) * tug
            )
        }
        return clamped
    }

    /// Непрерывная степень «спрятанности» у бокового края (`0...1`).
    private var liveStashState: (side: HorizontalEdge?, progress: CGFloat) {
        if let side = stashedSide {
            guard isDragging else { return (side, 1.0) }
            let inward = side == .leading ? max(0, dragTranslation.width) : max(0, -dragTranslation.width)
            let span = max(56, min(cardSize.width * 0.48, 110))
            let progress = min(1, max(0, 1.0 - inward / span))
            return (side, progress)
        }

        guard isDragging, !isOverCloseTarget, !isPinching, liveGeniePull < 0.05 else { return (nil, 0) }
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

    private var episodeSubtitle: String? {
        guard !vm.isMovie, let season = vm.currentSeason, let episode = vm.currentEpisode else {
            return nil
        }
        if liveCardWidth < 215 {
            return "\(season) с · \(episode) сер"
        }
        return "\(season) сезон · \(episode) серия"
    }

    private var shouldShowStandaloneBuffering: Bool {
        !isControlsVisible && stashedSide == nil && !isPinching && !isLiveMetalWarpActive && !isClosing && (vm.isLoading || vm.isBuffering) && vm.error == nil
    }

    // MARK: Body

    var body: some View {
        ZStack(alignment: .top) {
            // 1. Обычная карточка (при активном Metal-слое остаётся в дереве с opacity 0.001, чтобы не рвать AVPlayer/PiP и жест)
            card
                .scaleEffect(reboundScale)
                .opacity((isLiveMetalWarpActive || isClosing) ? 0.001 : 1.0)
                .allowsHitTesting(!isClosing)
                .offset(
                    x: displayCenter.x - containerSize.width / 2,
                    y: displayCenter.y - cardSize.height / 2
                )

            // 2. Живой GPU Metal-слой Genie-искажения и уменьшения при подведении к крестику (без вращения)
            if isLiveMetalWarpActive, let frame = liveVideoFrame {
                MiniPlayerGenieSurface(
                    frame: frame,
                    fallbackLogoUrl: vm.displayLogoUrl,
                    containerSize: containerSize,
                    renderCenter: displayCenter,
                    cardSize: cardSize,
                    cornerRadius: cardCornerRadius,
                    sinkPos: closeTargetCenter,
                    pull: Float(liveGeniePull),
                    progress: 0,
                    velocity: dragVelocity
                )
                .allowsHitTesting(false)
            }

            // 3. Финальное 120fps инерционное Metal-втягивание с сохранением реальной скорости броска
            if let snapshot = closingSnapshot {
                MiniPlayerInertialCloseCanvas(
                    snapshot: snapshot,
                    fallbackLogoUrl: vm.displayLogoUrl,
                    containerSize: containerSize
                )
                .allowsHitTesting(false)
            }

            // 4. Чистая Liquid Glass сфера «×» с физической отдачей от удара брошенной миниатюры
            ZStack {
                if showsCloseTarget || (closingSnapshot?.showBottomOrb == true) {
                    closeTargetView
                        .transition(.opacity.combined(with: .scale(scale: 0.65)))
                }
            }
            .offset(
                x: closeTargetCenter.x - containerSize.width / 2,
                y: closeTargetCenter.y - closeTargetSize / 2
            )
            .animation(.spring(duration: 0.30, bounce: 0.14), value: showsCloseTarget)
            .allowsHitTesting(false)
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .top)
        .onAppear {
            vm.attachVideoOutputIfNeeded()
            if !vm.isPlaying {
                withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                    showControls = true
                }
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
            frameRefreshTask?.cancel()
            if !vm.isClipMode {
                vm.detachVideoOutput()
            }
        }
    }

    // MARK: Чистая Liquid Glass сфера закрытия с инерционной отдачей

    @ViewBuilder
    private var closeTargetView: some View {
        if let snapshot = closingSnapshot, snapshot.showBottomOrb {
            TimelineView(.animation) { timeline in
                let elapsed = timeline.date.timeIntervalSince(snapshot.startDate)
                let p = min(1.0, max(0.0, elapsed / max(0.01, snapshot.duration)))

                // Сфера принимает импульс броска: мягкий сдвиг по вектору скорости + пружинный возврат
                let impactWave = sin(min(1.0, p / 0.58) * .pi) * exp(-p * 2.0)
                let kickX = max(-10.0, min(10.0, Double(snapshot.releaseVelocity.width) * 0.012)) * impactWave
                let kickY = max(-8.0, min(12.0, Double(snapshot.releaseVelocity.height) * 0.012 + 3.0)) * impactWave

                let pulse = sin(min(1.0, p / 0.68) * .pi) * 0.16
                let fade = 1.0 - smoothstep(0.64, 1.0, p)
                let scale = (1.06 + pulse) * (0.55 + 0.45 * fade)

                liquidGlassCloseOrb(isCaptured: true)
                    .scaleEffect(scale)
                    .offset(x: kickX, y: kickY)
                    .opacity(fade)
                    .blur(radius: (1.0 - fade) * 7)
            }
        } else {
            let scale: CGFloat = isOverCloseTarget ? 1.14 : (1.0 + liveGeniePull * 0.08)
            liquidGlassCloseOrb(isCaptured: isOverCloseTarget)
                .scaleEffect(scale)
                .animation(.spring(duration: 0.30, bounce: 0.22), value: isOverCloseTarget)
        }
    }

    private func liquidGlassCloseOrb(isCaptured: Bool) -> some View {
        Image(systemName: "xmark")
            .font(.system(size: isCaptured ? 20 : 18, weight: .semibold))
            .foregroundStyle(isCaptured ? Color.white : Color.white.opacity(0.92))
            .glassForeground()
            .frame(width: closeTargetSize, height: closeTargetSize)
            .glassEffect(.regular, in: .circle)
            .shadow(color: .black.opacity(0.28), radius: 12, x: 0, y: 5)
            .environment(\.colorScheme, .dark)
            .accessibilityHidden(true)
    }

    private func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - edge0) / max(1e-5, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    // MARK: Карточка

    private var card: some View {
        let stash = liveStashState
        let stashProgress = stash.progress
        let shape = RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
        let videoBlur: CGFloat = stashProgress > 0.01 ? 14 * stashProgress : 0

        return ZStack {
            Color.black

            // 1. Видеослой — 0 GPU blur-проходов при обычном перетаскивании
            MiniPlayerVideoSurface(
                player: vm.player,
                pipController: $miniPipController,
                blurRadius: videoBlur,
                stashProgress: stashProgress
            )

            // 2. Индикатор WatchParty при скрытых контролах
            if watchPartyRepo.isConnected && !isControlsVisible && stashProgress < 0.2 {
                VStack {
                    HStack {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                            .shadow(color: .black.opacity(0.6), radius: 2, x: 0, y: 1)
                            .padding(10)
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

            // 4. Затемнение HUD отдельно от контролов — чистый fade без масштабирования
            if isControlsVisible {
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.56),
                        Color.black.opacity(0.14),
                        Color.black.opacity(0.58)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // 5. Сами контролы с мягким блюр-появлением
            if isControlsVisible {
                controlsContent
                    .transition(.asymmetric(
                        insertion: .modifier(
                            active: MiniPlayerControlsTransitionModifier(isActive: true),
                            identity: MiniPlayerControlsTransitionModifier(isActive: false)
                        ),
                        removal: .modifier(
                            active: MiniPlayerControlsTransitionModifier(isActive: true),
                            identity: MiniPlayerControlsTransitionModifier(isActive: false)
                        )
                    ))
            }

            // 6. Матовый Liquid Glass слой боковой полки — без обводок и иконки звука, только крупная стрелка
            if let side = stash.side, stashProgress > 0.01 {
                stashedGlassOverlay(side: side, progress: stashProgress, shape: shape)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.40), radius: 18, x: 0, y: 10)
        .shadow(color: .black.opacity(0.20), radius: 4, x: 0, y: 2)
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
                withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                    showControls = true
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Мини-плеер: \(vm.fallbackTitle)")
        .accessibilityAction(named: Text("Развернуть")) { expand() }
        .accessibilityAction(named: Text(vm.isPlaying ? "Пауза" : "Воспроизвести")) { vm.togglePlayPause() }
        .accessibilityAction(named: Text("Закрыть")) { closeFromButton() }
    }

    // MARK: Боковая полка (чистый матовый блюр + крупная стрелка возврата)

    private func stashedGlassOverlay(
        side: HorizontalEdge,
        progress: CGFloat,
        shape: RoundedRectangle
    ) -> some View {
        ZStack(alignment: side == .leading ? .trailing : .leading) {
            Color.black.opacity(0.24)
                .glassEffect(.regular, in: shape)

            Image(systemName: side == .leading ? "chevron.compact.right" : "chevron.compact.left")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .glassForeground()
                .frame(width: stashPeek)
                .scaleEffect(0.84 + 0.16 * progress)
                .blur(radius: progress < 0.98 ? (1 - progress) * 5 : 0)
        }
        .opacity(Double(progress))
        .allowsHitTesting(false)
    }

    // MARK: Контролы с логотипом сверху, увеличенными центральными кнопками и адаптивными отступами

    private var controlsContent: some View {
        let topEdgeInset = (7 + 5 * sizeRatio).rounded()
        let topBtnSize = (26 + 8 * sizeRatio).rounded()
        let topIconSize = 11 + 3 * sizeRatio
        let logoMaxHeight = (15 + 15 * sizeRatio).rounded()
        let logoHorizontalClearance = topBtnSize + topEdgeInset + 10

        let playSize = (42 + 20 * sizeRatio).rounded()
        let playIconSize = 19 + 8 * sizeRatio
        let skipSize = (34 + 14 * sizeRatio).rounded()
        let skipIconSize = 15 + 6 * sizeRatio
        let centerSpacing = 14 + 14 * sizeRatio
        let showSkipButtons = liveCardWidth >= 190

        let showFooterTimeRow = liveCardWidth >= 182
        let footerFontSize = 9.5 + 2.5 * sizeRatio
        let progressHorizontalInset = (16 + 8 * sizeRatio).rounded()
        let progressBottomInset = (10 + 6 * sizeRatio).rounded()
        let progressBarHeight: CGFloat = sizeRatio > 0.55 ? 3.5 : 3.0
        let showElapsedTime = liveCardWidth >= 214 && episodeSubtitle == nil

        return GlassEffectContainer(spacing: 12) {
            ZStack {
                VStack(spacing: 0) {
                    // Верхняя панель: [Развернуть]   [Логотип проекта]   [Закрыть]
                    ZStack {
                        MiniPlayerTopLogoView(
                            logoUrl: vm.displayLogoUrl,
                            fallbackTitle: vm.fallbackTitle,
                            maxHeight: logoMaxHeight,
                            fallbackFontSize: 11 + 2.5 * sizeRatio
                        )
                        .equatable()
                        .padding(.horizontal, logoHorizontalClearance)
                        .allowsHitTesting(false)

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
                                closeFromButton()
                            }
                        }
                        .padding(.horizontal, topEdgeInset)
                    }
                    .frame(height: topBtnSize)
                    .padding(.top, topEdgeInset)

                    Spacer(minLength: 0)

                    // Нижняя область: время / серия и полоса прогресса с увеличенными отступами
                    VStack(spacing: 5 + 2 * sizeRatio) {
                        if showFooterTimeRow {
                            HStack(spacing: 6) {
                                if watchPartyRepo.isConnected {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                }
                                if let episodeText = episodeSubtitle {
                                    Text(episodeText)
                                        .font(.system(size: footerFontSize, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.88))
                                        .lineLimit(1)
                                } else if showElapsedTime {
                                    MiniPlayerTimeLabel(
                                        timeTracker: vm.timeTracker,
                                        mode: .elapsed,
                                        fontSize: footerFontSize
                                    )
                                }
                                Spacer(minLength: 4)
                                MiniPlayerTimeLabel(
                                    timeTracker: vm.timeTracker,
                                    mode: .remaining,
                                    fontSize: footerFontSize
                                )
                            }
                        }

                        MiniPlayerControlsProgressBar(
                            timeTracker: vm.timeTracker,
                            height: progressBarHeight
                        )
                    }
                    .padding(.horizontal, progressHorizontalInset)
                    .padding(.bottom, progressBottomInset)
                    .allowsHitTesting(false)
                }

                // Центр: увеличенные [-10с]  [Play/Pause]  [+10с], иконка Play строго по центру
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
                                    .font(.system(size: playIconSize, weight: .bold))
                                    .foregroundStyle(.white)
                                    .glassForeground()
                                    .contentTransition(.symbolEffect(.replace))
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
            }
        }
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

    // MARK: Живой захват кадров для Metal-искажения

    private func startLiveFrameRefreshIfNeeded() {
        guard frameRefreshTask == nil else { return }
        if liveVideoFrame == nil {
            liveVideoFrame = vm.captureCurrentFrame(targetWidth: 640) ?? vm.latestCapturedFrame
        }
        frameRefreshTask = Task { @MainActor in
            while !Task.isCancelled {
                if let captured = vm.captureCurrentFrame(targetWidth: 640) {
                    liveVideoFrame = captured
                }
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    private func stopLiveFrameRefresh() {
        frameRefreshTask?.cancel()
        frameRefreshTask = nil
    }

    // MARK: Действия

    private func handleTap() {
        guard !isClosing, !isPinching else { return }
        if let side = stashedSide {
            unstash(toLeading: side == .leading)
            return
        }
        let nextVisible = !showControls
        let anim: Animation = nextVisible
            ? .spring(duration: 0.34, bounce: 0.08)
            : .easeOut(duration: 0.22)
        withAnimation(anim) {
            showControls = nextVisible
        }
        if nextVisible {
            scheduleAutoHideControls()
        } else {
            hideControlsTask?.cancel()
        }
    }

    private func expand() {
        hideControlsTask?.cancel()
        stopLiveFrameRefresh()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        manager.expand()
    }

    /// Закрытие по кнопке «×» в углу мини-плеера — чистое Genie-схлопывание в кнопку без вращения.
    private func closeFromButton() {
        guard !isClosing else { return }
        let topEdgeInset = (7 + 5 * sizeRatio).rounded()
        let topBtnSize = (26 + 8 * sizeRatio).rounded()
        let center = displayCenter
        let cornerButtonSink = CGPoint(
            x: center.x + cardSize.width / 2 - topEdgeInset - topBtnSize / 2,
            y: center.y - cardSize.height / 2 + topEdgeInset + topBtnSize / 2
        )
        triggerInertialMetalClose(
            sinkPos: cornerButtonSink,
            initialPull: 0.12,
            releaseVelocity: CGSize(width: 240, height: -180),
            duration: 0.32,
            showBottomOrb: false
        )
    }

    /// Закрытие перетаскиванием или броском в нижнюю сферу с сохранением реальной скорости.
    private func closeIntoBottomOrb(velocity: CGSize) {
        guard !isClosing else { return }
        let clampedVel = CGSize(
            width: max(-1600, min(1600, velocity.width)),
            height: max(-1200, min(1800, velocity.height))
        )
        let speed = hypot(clampedVel.width, clampedVel.height)
        let duration: TimeInterval = speed > 850 ? 0.34 : 0.40
        triggerInertialMetalClose(
            sinkPos: closeTargetCenter,
            initialPull: max(0.76, liveGeniePull),
            releaseVelocity: clampedVel,
            duration: duration,
            showBottomOrb: true
        )
    }

    private func triggerInertialMetalClose(
        sinkPos: CGPoint,
        initialPull: CGFloat,
        releaseVelocity: CGSize,
        duration: TimeInterval,
        showBottomOrb: Bool
    ) {
        hideControlsTask?.cancel()
        stopLiveFrameRefresh()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let captured = vm.captureCurrentFrame(targetWidth: 640) ?? liveVideoFrame ?? vm.latestCapturedFrame
        let center = displayCenter
        showControls = false
        isDragging = false
        isOverCloseTarget = false
        dragVelocity = .zero

        closingSnapshot = MiniPlayerClosingSnapshot(
            frame: captured,
            cardCenter: center,
            cardSize: cardSize,
            cornerRadius: cardCornerRadius,
            sinkPos: sinkPos,
            initialPull: initialPull,
            releaseVelocity: releaseVelocity,
            startDate: Date(),
            duration: duration,
            showBottomOrb: showBottomOrb
        )

        let targetVM = vm
        let delayMs = Int((duration * 1000).rounded()) + 20
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMs))
            if manager.isManaging(targetVM) {
                manager.close(leaveWatchParty: true)
            }
        }
    }

    private func unstash(toLeading: Bool) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        withAnimation(.spring(duration: 0.46, bounce: 0.14)) {
            storedCorner = MiniPlayerCorner.make(top: corner.isTop, leading: toLeading).rawValue
            stashedSide = nil
            dragTranslation = .zero
        }
        if !vm.isPlaying {
            withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                showControls = true
            }
        }
    }

    // MARK: Жесты (плавное 120fps перетаскивание + инерционный бросок + свободный ресайз щипком)

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard !isClosing, !isPinching else { return }
                if !isDragging {
                    hideControlsTask?.cancel()
                    if showControls {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showControls = false
                        }
                    }
                    isDragging = true
                }
                dragTranslation = value.translation
                let vx = max(-1800, min(1800, value.velocity.width))
                let vy = max(-1800, min(1800, value.velocity.height))
                dragVelocity = CGSize(
                    width: dragVelocity.width * 0.5 + vx * 0.5,
                    height: dragVelocity.height * 0.5 + vy * 0.5
                )

                guard stashedSide == nil else { return }
                let raw = rawCenter(value.translation)
                let distance = hypot(raw.x - closeTargetCenter.x, raw.y - closeTargetCenter.y)
                let outerZone = closeTargetRadius * 2.6

                if distance < outerZone {
                    startLiveFrameRefreshIfNeeded()
                } else {
                    stopLiveFrameRefresh()
                }

                let threshold = isOverCloseTarget ? closeTargetRadius + 22 : closeTargetRadius
                let over = distance < threshold
                if over != isOverCloseTarget {
                    if over {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    } else {
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    withAnimation(.spring(duration: 0.30, bounce: 0.18)) {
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
        let vx = max(-1800, min(1800, value.velocity.width))
        let vy = max(-1800, min(1800, value.velocity.height))
        let raw = rawCenter(translation)

        // Закрываем либо при отпускании внутри сферы, либо при чётком инерционном броске прямо в неё
        let tossedIntoOrb: Bool = {
            guard stashedSide == nil, vy > 480, raw.y > containerSize.height * 0.52 else { return false }
            let projected = CGPoint(x: raw.x + vx * 0.13, y: raw.y + vy * 0.13)
            return hypot(projected.x - closeTargetCenter.x, projected.y - closeTargetCenter.y) < closeTargetRadius * 1.15
        }()

        if isOverCloseTarget || tossedIntoOrb {
            closeIntoBottomOrb(velocity: CGSize(width: vx, height: vy))
            return
        }

        // Если отпустили в зоне притяжения (отмена закрытия) — плавно отпружиниваем масштаб обратно к 1.0
        let prevPull = liveGeniePull
        stopLiveFrameRefresh()
        dragVelocity = .zero

        let projected = CGPoint(
            x: raw.x + vx * 0.15,
            y: raw.y + vy * 0.15
        )
        let goesTop = abs(projected.y - topBound) < abs(projected.y - bottomBound)

        var newStash: HorizontalEdge? = stashedSide
        var newLeading = corner.isLeading

        if let side = stashedSide {
            let inward = side == .leading ? translation.width : -translation.width
            let inwardVelocity = side == .leading ? vx : -vx
            if inward > 42 || inwardVelocity > 360 {
                newStash = nil
                newLeading = side == .leading
            }
        } else {
            let offLeft = max(0, leadingBound - raw.x)
            let offRight = max(0, raw.x - trailingBound)
            let stashThreshold = max(56, min(cardSize.width * 0.40, 96))
            let isHorizontalFlick = abs(vx) > 680 && abs(vx) > abs(vy) * 1.65

            if offLeft >= stashThreshold || (offLeft > 22 && isHorizontalFlick && vx < 0) {
                newStash = .leading
                newLeading = true
            } else if offRight >= stashThreshold || (offRight > 22 && isHorizontalFlick && vx > 0) {
                newStash = .trailing
                newLeading = false
            } else {
                newLeading = abs(projected.x - leadingBound) < abs(projected.x - trailingBound)
            }
        }

        let newCorner = MiniPlayerCorner.make(top: goesTop, leading: newLeading)
        let changedStash = newStash != stashedSide
        let speed = hypot(vx, vy)
        let settleDuration: Double = speed > 1000 ? 0.42 : 0.50
        let settleBounce: Double = prevPull > 0.05 ? 0.18 : (speed > 1000 ? 0.14 : 0.10)

        if changedStash || newCorner != corner {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }

        if prevPull > 0.05 {
            reboundScale = max(0.58, 1.0 - prevPull * 0.42)
        }

        withAnimation(.spring(duration: settleDuration, bounce: settleBounce)) {
            isDragging = false
            isOverCloseTarget = false
            reboundScale = 1.0
            stashedSide = newStash
            storedCorner = newCorner.rawValue
            dragTranslation = .zero
        }

        if newStash != nil {
            showControls = false
        } else if changedStash && !vm.isPlaying {
            withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                showControls = true
            }
        }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard stashedSide == nil, !isClosing else { return }
                if !isPinching {
                    isPinching = true
                    stopLiveFrameRefresh()
                    dragVelocity = .zero
                    hideControlsTask?.cancel()
                    if showControls {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showControls = false
                        }
                    }
                    if isDragging {
                        withAnimation(.spring(duration: 0.28, bounce: 0.12)) {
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
                withAnimation(.spring(duration: 0.44, bounce: 0.14)) {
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
                withAnimation(.easeOut(duration: 0.22)) {
                    showControls = false
                }
            }
        }
    }
}

// MARK: - GPU Metal-холсты (живое Genie-искажение + 120fps инерционное втягивание)

private struct MiniPlayerInertialCloseCanvas: View {
    let snapshot: MiniPlayerClosingSnapshot
    let fallbackLogoUrl: URL?
    let containerSize: CGSize

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(snapshot.startDate))
            let rawProgress = min(1.0, elapsed / max(0.01, snapshot.duration))
            let state = snapshot.spring.evaluate(at: elapsed)

            MiniPlayerGenieSurface(
                frame: snapshot.frame,
                fallbackLogoUrl: fallbackLogoUrl,
                containerSize: containerSize,
                renderCenter: state.position,
                cardSize: snapshot.cardSize,
                cornerRadius: snapshot.cornerRadius,
                sinkPos: snapshot.sinkPos,
                pull: Float(snapshot.initialPull),
                progress: Float(rawProgress),
                velocity: state.velocity
            )
        }
    }
}

private struct MiniPlayerGenieSurface: View {
    let frame: UIImage?
    let fallbackLogoUrl: URL?
    let containerSize: CGSize
    let renderCenter: CGPoint
    let cardSize: CGSize
    let cornerRadius: CGFloat
    let sinkPos: CGPoint
    let pull: Float
    let progress: Float
    let velocity: CGSize

    var body: some View {
        let shader = ShaderLibrary.miniPlayerGenieEffect(
            .float2(renderCenter),
            .float2(renderCenter),
            .float2(cardSize),
            .float2(sinkPos),
            .float(Float(cornerRadius)),
            .float(pull),
            .float(progress),
            .float2(velocity)
        )

        ZStack(alignment: .topLeading) {
            Color.clear

            Group {
                if let frame {
                    Image(uiImage: frame)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        Color(white: 0.10)
                        if let logoUrl = fallbackLogoUrl {
                            AsyncCachedImage(url: logoUrl) {
                                Color.clear
                            } content: { img in
                                Image(uiImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxHeight: 28)
                                    .padding(.horizontal, 20)
                            } fallback: {
                                Color.clear
                            }
                        }
                    }
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipped()
            .offset(
                x: renderCenter.x - cardSize.width / 2,
                y: renderCenter.y - cardSize.height / 2
            )
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
        .layerEffect(shader, maxSampleOffset: CGSize(width: 190, height: 190))
        .shadow(color: .black.opacity(0.32 * Double(1.0 - progress)), radius: 14, x: 0, y: 8)
    }
}

// MARK: - Изолированные сабвью мини-плеера

private struct MiniPlayerVideoSurface: View {
    let player: AVPlayer?
    @Binding var pipController: AVPictureInPictureController?
    let blurRadius: CGFloat
    let stashProgress: CGFloat

    var body: some View {
        VideoLayerView(
            player: player,
            pipController: $pipController,
            videoGravity: .resizeAspectFill
        )
        .scaleEffect(stashProgress > 0.01 ? 1.0 + 0.08 * stashProgress : 1.0)
        .blur(radius: blurRadius)
        .saturation(stashProgress > 0.01 ? 1.0 + 0.24 * Double(stashProgress) : 1.0)
        .allowsHitTesting(false)
    }
}

private struct MiniPlayerTopLogoView: View, Equatable {
    let logoUrl: URL?
    let fallbackTitle: String
    let maxHeight: CGFloat
    let fallbackFontSize: CGFloat

    var body: some View {
        Group {
            if let logoUrl {
                AsyncCachedImage(url: logoUrl) {
                    fallbackTextView
                } content: { image in
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: maxHeight)
                        .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
                } fallback: {
                    fallbackTextView
                }
            } else {
                fallbackTextView
            }
        }
    }

    private var fallbackTextView: some View {
        Text(fallbackTitle)
            .font(.system(size: fallbackFontSize, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
    }
}

private struct MiniPlayerControlsProgressBar: View {
    @ObservedObject var timeTracker: PlayerTimeTracker
    let height: CGFloat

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
                    .fill(Color.white.opacity(0.92))
                    .frame(width: geo.size.width * progress)
            }
        }
        .frame(height: height)
    }
}

private struct MiniPlayerTimeLabel: View {
    enum Mode {
        case elapsed
        case remaining
    }

    @ObservedObject var timeTracker: PlayerTimeTracker
    let mode: Mode
    var fontSize: CGFloat = 10.5

    private var text: String? {
        let duration = timeTracker.currentDuration
        guard duration.isFinite, duration > 0 else { return nil }
        let seconds: Int
        let prefix: String
        switch mode {
        case .elapsed:
            seconds = max(0, Int(timeTracker.currentTime.rounded()))
            prefix = ""
        case .remaining:
            seconds = max(0, Int((duration - timeTracker.currentTime).rounded()))
            prefix = "-"
        }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return h > 0
            ? String(format: "%@%d:%02d:%02d", prefix, h, m, s)
            : String(format: "%@%d:%02d", prefix, m, s)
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
