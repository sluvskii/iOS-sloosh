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
    @Published private(set) var isPortalMorphHidingCard: Bool = false

    private var skipNextAppearAnimation: Bool = false
    private var portraitRestoreTask: Task<Void, Never>?
    private weak var expandedHostingController: PlayerHostingController<PlayerContainerView>?

    private init() {}

    var isMiniVisible: Bool {
        activeViewModel != nil && !isExpandedPresented
    }

    func isManaging(_ vm: PlayerViewModel) -> Bool {
        activeViewModel === vm
    }

    func consumeSkipAppearAnimation() -> Bool {
        let shouldSkip = skipNextAppearAnimation
        skipNextAppearAnimation = false
        return shouldSkip
    }

    /// Сворачивает активный плеер в плавающий мини-плеер поверх интерфейса приложения.
    func minimize(vm: PlayerViewModel) {
        dismissExpandedControllerIfNeeded(animated: true)
        prepareMiniSession(vm: vm)
        isExpandedPresented = false
        restorePortraitAfterMinimize()
    }

    /// Бесшовно перетягивает единый видеослой из полноэкранного плеера в угол портретного мини-плеера.
    /// `dismissSourceModal` обязан мгновенно закрыть исходный модал (`animated: false`) и вызвать переданный `done()`
    /// до запуска системного переворота `lockToPortrait(animated: false)`.
    func minimizeWithMorph(
        vm: PlayerViewModel,
        isZoomedToFill: Bool,
        dismissSourceModal: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void
    ) {
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil

        let cornerRaw = UserDefaults.standard.string(forKey: "miniPlayerCorner") ?? MiniPlayerCorner.bottomTrailing.rawValue
        let storedW = UserDefaults.standard.object(forKey: "miniPlayerWidth") as? Double ?? FloatingMiniPlayerGeometry.defaultWidth
        let safeW = storedW > 0 ? storedW : FloatingMiniPlayerGeometry.defaultWidth

        MiniPlayerMorphCoordinator.shared.morphFromFullscreenToMini(
            player: vm.player,
            isZoomedToFill: isZoomedToFill,
            cornerRaw: cornerRaw,
            storedWidth: safeW,
            onPortalVisible: { [weak self] proceedToRotate in
                guard let self else {
                    proceedToRotate()
                    return
                }
                self.skipNextAppearAnimation = true
                self.isPortalMorphHidingCard = true
                self.prepareMiniSession(vm: vm)
                dismissSourceModal { [weak self] in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        self?.isExpandedPresented = false
                    }
                    proceedToRotate()
                }
            },
            onCompleted: { [weak self] in
                self?.isPortalMorphHidingCard = false
                AppDelegate.lockToPortrait()
            }
        )
    }

    /// Сворачивает плеер обратно в миниатюру из развёрнутого состояния.
    func collapseFromExpanded() {
        guard activeViewModel != nil else { return }
        dismissExpandedControllerIfNeeded(animated: true)
        if isExpandedPresented {
            isExpandedPresented = false
            restorePortraitAfterMinimize()
        }
    }

    /// Разворачивает мини-плеер обратно в полноэкранный режим без перебуферизации.
    func expand() {
        guard let vm = activeViewModel else { return }
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil
        presentExpandedController(for: vm, animated: true, startsFromMiniPlayer: false)
    }

    /// Бесшовно разворачивает живой мини-плеер из его текущего прямоугольника в полноэкранный landscape.
    func expandWithMorph(fromRect: CGRect, fromCornerRadius: CGFloat) {
        guard let vm = activeViewModel, !MiniPlayerMorphCoordinator.shared.isMorphing else { return }
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil

        MiniPlayerMorphCoordinator.shared.morphFromMiniToFullscreen(
            player: vm.player,
            fromRect: fromRect,
            fromCornerRadius: fromCornerRadius,
            onPortalVisible: { [weak self] in
                self?.isPortalMorphHidingCard = true
            },
            onReadyForFullscreenCover: { [weak self] in
                guard let self, self.activeViewModel === vm else {
                    MiniPlayerMorphCoordinator.shared.finishExpandPortal()
                    return
                }
                self.presentExpandedController(for: vm, animated: false, startsFromMiniPlayer: true)
            }
        )
    }

    func finishExpandHandoff() {
        isPortalMorphHidingCard = false
        MiniPlayerMorphCoordinator.shared.finishExpandPortal()
    }

    /// Полностью закрывает мини-плеер и освобождает ресурсы.
    /// - Parameter leaveWatchParty: явное закрытие пользователем завершает совместный просмотр,
    ///   а служебная замена сессии (переход в новую WatchParty) — нет.
    func close(preserveSharedServices: Bool = false, leaveWatchParty: Bool = false) {
        portraitRestoreTask?.cancel()
        portraitRestoreTask = nil
        skipNextAppearAnimation = false
        isPortalMorphHidingCard = false
        MiniPlayerMorphCoordinator.shared.cancelImmediately()
        dismissExpandedControllerIfNeeded(animated: !preserveSharedServices)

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

    private func presentExpandedController(
        for vm: PlayerViewModel,
        animated: Bool,
        startsFromMiniPlayer: Bool
    ) {
        if let existing = expandedHostingController, existing.presentingViewController != nil {
            isExpandedPresented = true
            if startsFromMiniPlayer {
                finishExpandHandoff()
            }
            return
        }

        guard let presenter = topmostPresentingViewController() else {
            if startsFromMiniPlayer {
                finishExpandHandoff()
            }
            return
        }

        vm.acquirePlaybackFocus()

        let container = PlayerContainerView(
            vm: vm,
            onDismiss: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.expandedHostingController?.isDismissingOrMinimizing = true
                    self.close(leaveWatchParty: true)
                }
            },
            onMinimize: { [weak self] isZoomedToFill in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.minimizeWithMorph(vm: vm, isZoomedToFill: isZoomedToFill) { [weak self] done in
                        let hc = self?.expandedHostingController
                        self?.expandedHostingController = nil
                        if let hc {
                            hc.dismissTopModalWithoutAnimation {
                                done()
                            }
                        } else {
                            done()
                        }
                    }
                }
            },
            startsWithControlsHidden: startsFromMiniPlayer
        )

        let hc = PlayerHostingController(rootView: container)
        hc.startsFromMiniPlayer = startsFromMiniPlayer
        hc.modalPresentationStyle = .fullScreen
        hc.overrideUserInterfaceStyle = .dark
        hc.onDismissed = { [weak self, weak hc] in
            Task { @MainActor [weak self, weak hc] in
                guard let self, let hc, self.expandedHostingController === hc else { return }
                self.expandedHostingController = nil
                self.isExpandedPresented = false
            }
        }

        self.expandedHostingController = hc
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            self.isExpandedPresented = true
        }

        if animated {
            presenter.present(hc, animated: true)
        } else {
            UIView.performWithoutAnimation {
                presenter.present(hc, animated: false)
            }
        }
    }

    private func dismissExpandedControllerIfNeeded(animated: Bool) {
        guard let hc = expandedHostingController else { return }
        expandedHostingController = nil
        hc.isDismissingOrMinimizing = true
        guard let presenter = hc.presentingViewController else { return }
        if animated {
            presenter.dismiss(animated: true)
        } else {
            UIView.performWithoutAnimation {
                presenter.dismiss(animated: false)
            }
        }
    }

    private func topmostPresentingViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let primaryWindow = scene.windows.first(where: {
            $0.isKeyWindow && !$0.isHidden && $0.windowLevel == .normal
        }) ?? scene.windows.first(where: {
            !$0.isHidden && $0.windowLevel == .normal
        })
        guard var top = primaryWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private func prepareMiniSession(vm: PlayerViewModel) {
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

// MARK: - Плавающий мини-плеер (iOS PiP + Liquid Glass + Zero-Copy Metal Genie)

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

private struct MiniPlayerControlsTransitionModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 0 : 1)
            .scaleEffect(isActive ? 0.92 : 1.0)
    }
}

struct FloatingMiniPlayerView: View {
    @ObservedObject var manager: PlayerMiniSessionManager
    let containerSize: CGSize
    var safeAreaInsets: EdgeInsets = EdgeInsets()

    var body: some View {
        if let vm = manager.activeViewModel,
           manager.isMiniVisible,
           containerSize.width > 1,
           containerSize.height > 1 {
            FloatingMiniPlayerOverlay(
                vm: vm,
                manager: manager,
                containerSize: containerSize,
                safeAreaInsets: safeAreaInsets
            )
            .id(ObjectIdentifier(vm))
        }
    }
}

private struct FloatingMiniPlayerOverlay: View {
    @ObservedObject var vm: PlayerViewModel
    @ObservedObject var manager: PlayerMiniSessionManager
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared

    let containerSize: CGSize
    let safeAreaInsets: EdgeInsets

    @AppStorage("miniPlayerCorner") private var storedCorner: String = MiniPlayerCorner.bottomTrailing.rawValue
    @AppStorage("miniPlayerWidth") private var storedWidth: Double = 228

    @StateObject private var genieDirector = MiniPlayerGenieDirector()
    @GestureState private var isGestureActive = false

    @State private var stashedSide: HorizontalEdge?
    @State private var activeStashSide: HorizontalEdge = .trailing
    @State private var dragBaseOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero
    @State private var dragVelocity: CGSize = .zero
    @State private var isDragging = false
    @State private var pinchScale: CGFloat = 1.0
    @State private var isPinching = false
    @State private var hitPinchBoundary = false

    @State private var isOverCloseTarget = false
    @State private var isClosing = false
    @State private var closingIntoOrb = false
    @State private var appearProgress: CGFloat = 0
    @State private var buttonCloseProgress: CGFloat = 0
    @State private var orbPullOffset: CGSize = .zero
    @State private var orbKickOffset: CGSize = .zero
    @State private var orbSwallowScale: CGFloat = 1.0
    @State private var orbOpacity: Double = 1.0

    @State private var showControls = false
    @State private var seekBackPulse = false
    @State private var seekForwardPulse = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    // MARK: Геометрия и пропорции (в полноэкранных координатах без обрезаний safe area)

    private var horizontalInset: CGFloat { FloatingMiniPlayerGeometry.horizontalInset }
    private let stashPeek: CGFloat = 42
    private let closeTargetSize: CGFloat = 60
    private let closeTargetRadius: CGFloat = 64
    private let approachOuterRadius: CGFloat = 172

    private var topReserved: CGFloat {
        FloatingMiniPlayerGeometry.topReserved(safeTop: safeAreaInsets.top)
    }

    private var bottomReserved: CGFloat {
        FloatingMiniPlayerGeometry.bottomReserved(safeBottom: safeAreaInsets.bottom)
    }

    private var minCardWidth: CGFloat { FloatingMiniPlayerGeometry.minCardWidth }

    private var maxCardWidth: CGFloat {
        max(minCardWidth, containerSize.width - horizontalInset * 2)
    }

    private var clampedStoredWidth: CGFloat {
        FloatingMiniPlayerGeometry.clampedWidth(storedWidth: storedWidth, containerWidth: containerSize.width)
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
        FloatingMiniPlayerGeometry.sizeRatio(cardWidth: liveCardWidth, containerWidth: containerSize.width)
    }

    private var cardCornerRadius: CGFloat {
        FloatingMiniPlayerGeometry.cornerRadius(cardWidth: liveCardWidth, containerWidth: containerSize.width)
    }

    private var corner: MiniPlayerCorner {
        MiniPlayerCorner(rawValue: storedCorner) ?? .bottomTrailing
    }

    private var topBound: CGFloat { topReserved + cardSize.height / 2 }
    private var bottomBound: CGFloat { max(topBound, containerSize.height - bottomReserved - cardSize.height / 2) }
    private var leadingBound: CGFloat { horizontalInset + cardSize.width / 2 }
    private var trailingBound: CGFloat { max(leadingBound, containerSize.width - horizontalInset - cardSize.width / 2) }

    /// Позиция сферы «×» с увеличенным отступом над плавающим таб-баром.
    private var closeTargetCenter: CGPoint {
        CGPoint(
            x: containerSize.width / 2,
            y: max(topBound + 48, containerSize.height - max(safeAreaInsets.bottom + 108, 128))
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

    /// Координата центра карточки под пальцем с мягкой резинкой у краёв и гравитационным «слипанием» у сферы `×`.
    private var fingerClampedCenter: CGPoint {
        let raw = rawCenter(dragTranslation)
        var y = raw.y
        if y < topBound {
            y = topBound - rubberBand(topBound - y, limit: 52)
        }
        let maxY = containerSize.height - safeAreaInsets.bottom * 0.35 - cardSize.height * 0.25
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

        if showsCloseTarget && !isPinching && !isClosing {
            let dragTravel = hypot(dragTranslation.width, dragTranslation.height)
            let d = hypot(x - closeTargetCenter.x, y - closeTargetCenter.y)
            let rOuter: CGFloat = 104
            let rInner: CGFloat = 16
            let prox = max(0, min(1, (rOuter - d) / (rOuter - rInner)))
            let smooth = prox * prox * prox * (prox * (prox * 6 - 15) + 10)
            let travel = max(0, min(1, (dragTravel - 20) / 36))
            let pull = 0.28 * smooth * travel
            x += (closeTargetCenter.x - x) * pull
            y += (closeTargetCenter.y - y) * pull
        }

        return CGPoint(x: x, y: y)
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

        guard isDragging, !isOverCloseTarget, !isPinching, !genieDirector.isMetalVisible else { return (nil, 0) }
        let raw = rawCenter(dragTranslation)
        let offLeft = max(0, leadingBound - raw.x)
        let offRight = max(0, raw.x - trailingBound)
        let triggerSpan = max(48, min(cardSize.width * 0.36, 84))

        if offLeft > 2 {
            return (.leading, min(1, (offLeft - 2) / triggerSpan))
        }
        if offRight > 2 {
            return (.trailing, min(1, (offRight - 2) / triggerSpan))
        }
        return (nil, 0)
    }

    private func rubberBand(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0 else { return 0 }
        return limit * (1 - 1 / (distance / limit * 0.55 + 1))
    }

    private var showsCloseTarget: Bool {
        isDragging && !isPinching && stashedSide == nil && hypot(dragTranslation.width, dragTranslation.height) > 18
    }

    private var isOrbVisible: Bool {
        showsCloseTarget || (isClosing && closingIntoOrb)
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
        !isControlsVisible && stashedSide == nil && !isPinching && !genieDirector.isMetalVisible && !isClosing && (vm.isLoading || vm.isBuffering) && vm.error == nil
    }

    /// Плавное гашение тени при появлении, уходе в Metal, портал морфинга и закрытии.
    private var cardShadowFade: Double {
        if genieDirector.isMetalVisible || genieDirector.didFinishSuctionClose || isClosing || manager.isPortalMorphHidingCard { return 0 }
        let lifecycleFade = Double(appearProgress) * (1.0 - Double(buttonCloseProgress))
        guard showsCloseTarget else { return lifecycleFade }
        let dragTravel = hypot(dragTranslation.width, dragTranslation.height)
        return lifecycleFade * Double(min(1, max(0, 1.0 - (dragTravel - 18.0) / 28.0)))
    }

    // MARK: Body

    var body: some View {
        let currentCenter = fingerClampedCenter
        let hideForPortal = manager.isPortalMorphHidingCard
        let hideCardForMetal = genieDirector.isMetalVisible
            || genieDirector.didFinishSuctionClose
            || buttonCloseProgress >= 0.99

        ZStack(alignment: .top) {
            // 1. Живая карточка плеера (при работе морфинг-портала и после закрытия скрыта без вспышки)
            card
                .modifier(MiniPlayerLifecycleBlurModifier(
                    appearProgress: appearProgress,
                    closeProgress: buttonCloseProgress,
                    cornerRadius: cardCornerRadius
                ))
                .opacity((hideForPortal || hideCardForMetal) ? ((isClosing || hideForPortal) ? 0.0 : 0.001) : 1.0)
                .allowsHitTesting(!isClosing && !hideForPortal)
                .offset(
                    x: currentCenter.x - containerSize.width / 2,
                    y: currentCenter.y - cardSize.height / 2
                )

            // 2. Лёгкий неблокирующий CAMetalLayer (32×44 сетка Apple Genie до 120fps)
            MiniPlayerGenieCanvasView(
                director: genieDirector,
                containerSize: containerSize
            )
            .allowsHitTesting(false)

            // 3. Полупрозрачная Liquid Glass сфера «×» с чистым подъёмом из-под таб-бара и красной индикацией
            ZStack {
                if isOrbVisible {
                    closeTargetOrb
                        .transition(.asymmetric(
                            insertion: .opacity
                                .combined(with: .scale(scale: 0.72, anchor: .center))
                                .combined(with: .offset(y: 22)),
                            removal: .opacity
                                .combined(with: .scale(scale: 0.78, anchor: .center))
                        ))
                }
            }
            .frame(width: closeTargetSize * 1.6, height: closeTargetSize * 1.6)
            .position(
                x: closeTargetCenter.x + orbPullOffset.width + orbKickOffset.width,
                y: closeTargetCenter.y + orbPullOffset.height + orbKickOffset.height
            )
            .animation(.spring(response: 0.34, dampingFraction: 0.80), value: isOrbVisible)
            .allowsHitTesting(false)
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .top)
        .onAppear {
            if manager.consumeSkipAppearAnimation() {
                appearProgress = 1.0
            } else {
                withAnimation(.spring(duration: 0.36, bounce: 0.12)) {
                    appearProgress = 1.0
                }
            }
            if !vm.isPlaying {
                withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                    showControls = true
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(550))
                MiniPlayerGenieGPUContext.shared.warmUp()
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
            genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)
        }
        .onChange(of: isGestureActive) { _, active in
            guard !active else { return }
            Task { @MainActor in
                await Task.yield()
                if !isGestureActive && isDragging && !isClosing {
                    handleInterruptedDrag()
                }
            }
        }
        .onChange(of: liveStashState.side) { _, newSide in
            if let newSide {
                activeStashSide = newSide
            }
        }
    }

    // MARK: Сфера закрытия «×» (Liquid Glass + красная индикация и тяга к карточке)

    private var closeTargetOrb: some View {
        let orbScale: CGFloat = isOverCloseTarget ? 1.22 : 1.0

        return ZStack {
            Circle()
                .fill(Color.red.opacity(isOverCloseTarget ? 0.56 : 0.0))

            Image(systemName: "xmark")
                .font(.system(size: isOverCloseTarget ? 22 : 18, weight: .semibold))
                .foregroundStyle(isOverCloseTarget ? Color.white : Color.white.opacity(0.92))
                .glassForeground()
        }
        .frame(width: closeTargetSize, height: closeTargetSize)
        .glassEffect(.regular, in: .circle)
        .shadow(
            color: isOverCloseTarget ? Color.red.opacity(0.42) : Color.black.opacity(0.28),
            radius: isOverCloseTarget ? 18 : 12,
            x: 0,
            y: isOverCloseTarget ? 4 : 5
        )
        .scaleEffect(orbScale * orbSwallowScale)
        .opacity(orbOpacity)
        .animation(.spring(response: 0.26, dampingFraction: 0.70), value: isOverCloseTarget)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }

    // MARK: Карточка

    private var card: some View {
        let stash = liveStashState
        let stashProgress = stash.progress
        let stashVisualSide = stash.side ?? activeStashSide
        let shape = RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
        let shadowAlpha = 0.38 * cardShadowFade

        return ZStack {
            Color.black

            // 1. Живой аппаратный видеослой + покадрово-интерполируемый блюр в обе стороны
            MiniPlayerVideoSurface(
                player: vm.player,
                pipController: $miniPipController
            )
            .modifier(MiniPlayerStashVideoModifier(progress: stashProgress))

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
                    .transition(.opacity)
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

            // 5. Сами контролы с мягким появлением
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

            // 6. Матовый Liquid Glass слой боковой полки (покадровая Animatable-интерполяция при входе и выходе)
            Color.clear
                .modifier(MiniPlayerStashGlassOverlayModifier(
                    progress: stashProgress,
                    side: stashVisualSide,
                    cornerRadius: cardCornerRadius,
                    stashPeek: stashPeek
                ))
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(shape)
        .shadow(
            color: shadowAlpha > 0.01 ? .black.opacity(shadowAlpha) : .clear,
            radius: shadowAlpha > 0.01 ? 14 : 0,
            x: 0,
            y: shadowAlpha > 0.01 ? 8 : 0
        )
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
                                icon: "xmark",
                                size: topBtnSize,
                                iconSize: topIconSize,
                                id: "miniClose",
                                label: "Закрыть мини-плеер"
                            ) {
                                closeFromButton()
                            }

                            Spacer()

                            miniButton(
                                icon: "arrow.up.left.and.arrow.down.right",
                                size: topBtnSize,
                                iconSize: topIconSize,
                                id: "miniExpand",
                                label: "Развернуть на весь экран"
                            ) {
                                expand()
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
        guard !isClosing, !manager.isPortalMorphHidingCard else { return }
        hideControlsTask?.cancel()
        genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)
        showControls = false

        let center = fingerClampedCenter
        let currentRect = CGRect(
            x: center.x - cardSize.width / 2,
            y: center.y - cardSize.height / 2,
            width: cardSize.width,
            height: cardSize.height
        )
        manager.expandWithMorph(fromRect: currentRect, fromCornerRadius: cardCornerRadius)
    }

    /// Закрытие по кнопке «×» в углу мини-плеера: мягкое расфокусирование с матовым блюром и растворением.
    private func closeFromButton() {
        guard !isClosing else { return }
        hideControlsTask?.cancel()
        genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)

        isClosing = true
        closingIntoOrb = false
        withAnimation(.easeOut(duration: 0.10)) {
            showControls = false
        }
        withAnimation(.easeInOut(duration: 0.28)) {
            buttonCloseProgress = 1.0
        }

        let targetVM = vm
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(290))
            if manager.isManaging(targetVM) {
                manager.close(leaveWatchParty: true)
            }
        }
    }

    /// 120fps zero-copy Metal Genie всасывание в сферу «×» с реальной инерцией броска и отдачей сферы.
    private func closeIntoBottomOrb(velocity: CGSize) {
        guard !isClosing else { return }
        hideControlsTask?.cancel()
        SlooshHaptics.destructive()

        isClosing = true
        closingIntoOrb = true
        isDragging = false
        showControls = false

        let speed = hypot(velocity.width, velocity.height)
        let duration: TimeInterval = speed > 800 ? 0.30 : 0.38

        // Сфера физически принимает импульс броска («глоток» + упругий сдвиг по вектору скорости)
        let kickX = max(-9, min(9, velocity.width * 0.011))
        let kickY = max(-6, min(11, velocity.height * 0.011 + 3.0))
        withAnimation(.spring(response: 0.20, dampingFraction: 0.56)) {
            orbKickOffset = CGSize(width: kickX, height: kickY)
            orbSwallowScale = 1.18
        }

        let targetVM = vm
        genieDirector.beginSuctionClose(
            vm: vm,
            viewportSize: containerSize,
            cardCenter: fingerClampedCenter,
            cardSize: cardSize,
            cornerRadius: cardCornerRadius,
            sinkPos: closeTargetCenter,
            velocity: velocity,
            isTopSink: false,
            duration: duration
        ) {
            if manager.isManaging(targetVM) {
                manager.close(leaveWatchParty: true)
            }
        }

        let fadeDelayMs = max(90, Int((duration * 440).rounded()))
        let fadeDuration = max(0.14, duration * 0.52)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(fadeDelayMs))
            withAnimation(.easeInOut(duration: fadeDuration)) {
                orbPullOffset = .zero
                orbKickOffset = .zero
                orbSwallowScale = 0.34
                orbOpacity = 0
            }
        }
    }

    private func unstash(toLeading: Bool) {
        SlooshHaptics.land()
        withAnimation(.spring(duration: 0.46, bounce: 0.14)) {
            storedCorner = MiniPlayerCorner.make(top: corner.isTop, leading: toLeading).rawValue
            stashedSide = nil
            dragBaseOffset = .zero
            dragTranslation = .zero
        }
        if !vm.isPlaying {
            withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                showControls = true
            }
        }
    }

    // MARK: Жесты (100% плавное отслеживание без пороговых скачков)

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($isGestureActive) { _, state, _ in
                state = true
            }
            .onChanged { value in
                guard !isClosing, !isPinching else { return }

                if !isDragging {
                    hideControlsTask?.cancel()
                    if showControls {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showControls = false
                        }
                    }
                    // Ленивое подключение захвата кадра только на время жеста — в простое 0% нагрузки на декодер
                    vm.attachVideoOutputIfNeeded()
                    if genieDirector.mode == .springReturn {
                        // Перехват окна на лету при новом касании во время возврата в угол
                        let activeCenter = genieDirector.cardCenter
                        genieDirector.stopImmediately(detachVideoOutput: false)
                        dragBaseOffset = CGSize(
                            width: activeCenter.x - restingCenter.x - value.translation.width,
                            height: activeCenter.y - restingCenter.y - value.translation.height
                        )
                    } else {
                        dragBaseOffset = .zero
                    }
                    isDragging = true
                }

                dragTranslation = CGSize(
                    width: dragBaseOffset.width + value.translation.width,
                    height: dragBaseOffset.height + value.translation.height
                )
                let vx = max(-1800, min(1800, value.velocity.width))
                let vy = max(-1800, min(1800, value.velocity.height))
                dragVelocity = CGSize(
                    width: dragVelocity.width * 0.5 + vx * 0.5,
                    height: dragVelocity.height * 0.5 + vy * 0.5
                )

                guard stashedSide == nil else {
                    if genieDirector.mode == .trackingDrag {
                        genieDirector.stopImmediately(detachVideoOutput: false)
                    }
                    return
                }

                let current = fingerClampedCenter
                let distance = hypot(current.x - closeTargetCenter.x, current.y - closeTargetCenter.y)
                let dragTravel = hypot(dragTranslation.width, dragTranslation.height)
                let stashingHorizontally = liveStashState.side != nil

                // Лёгкий тактильный щелчок и пульс сферы «×» (требуется путь > 26pt, чтобы не срабатывать от угла на месте)
                let threshold = isOverCloseTarget ? closeTargetRadius + 18 : closeTargetRadius
                let over = !stashingHorizontally && dragTravel > 26 && distance < threshold
                if over != isOverCloseTarget {
                    if over {
                        SlooshHaptics.boundary()
                        let dx = current.x - closeTargetCenter.x
                        let dy = current.y - closeTargetCenter.y
                        let len = max(1, hypot(dx, dy))
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.68)) {
                            orbPullOffset = CGSize(width: (dx / len) * 6.0, height: (dy / len) * 6.0)
                        }
                    } else {
                        SlooshHaptics.selection()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) {
                            orbPullOffset = .zero
                        }
                    }
                    isOverCloseTarget = over
                }

                // Начинаем плоский Metal-пререндер чуть заранее (208pt), чтобы сам изгиб начинался с 0.000 плавно
                if showsCloseTarget && distance < (approachOuterRadius + 36) && !stashingHorizontally {
                    genieDirector.activateApproachIfNeeded(
                        vm: vm,
                        viewportSize: containerSize,
                        cardCenter: current,
                        cardSize: cardSize,
                        cornerRadius: cardCornerRadius,
                        sinkPos: closeTargetCenter,
                        dragTravel: dragTravel,
                        outerRadius: approachOuterRadius,
                        isOverCloseTarget: isOverCloseTarget,
                        velocity: dragVelocity
                    )
                } else if genieDirector.mode == .trackingDrag {
                    // Плавно распрямляем воронку обратно к прямоугольнику перед возвратом к VideoLayerView
                    genieDirector.updateDrag(
                        cardCenter: current,
                        cardSize: cardSize,
                        cornerRadius: cardCornerRadius,
                        sinkPos: closeTargetCenter,
                        dragTravel: stashingHorizontally ? 0 : dragTravel,
                        outerRadius: approachOuterRadius,
                        isOverCloseTarget: false,
                        velocity: dragVelocity
                    )
                    if (distance > approachOuterRadius + 46 || stashingHorizontally) && genieDirector.curveProgress < 0.008 && genieDirector.slideProgress < 0.008 {
                        genieDirector.stopImmediately(detachVideoOutput: false)
                    }
                }
            }
            .onEnded { value in
                guard !isClosing, !isPinching else { return }
                handleDragEnd(value)
            }
    }

    /// Страховка от зависания при системной отмене жеста (например, скриншот или шторка уведомлений).
    private func handleInterruptedDrag() {
        let speed = dragVelocity
        dragBaseOffset = .zero
        dragVelocity = .zero
        isOverCloseTarget = false
        orbPullOffset = .zero

        if stashedSide == nil && genieDirector.mode == .trackingDrag {
            let targetCenter = centerPoint(for: corner)
            isDragging = false
            dragTranslation = .zero
            genieDirector.beginSpringReturn(to: targetCenter, velocity: speed) {}
            return
        }

        genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)
        withAnimation(.spring(duration: 0.42, bounce: 0.12)) {
            isDragging = false
            dragTranslation = .zero
        }
    }

    private func handleDragEnd(_ value: DragGesture.Value) {
        let translation = dragTranslation
        let vx = max(-1800, min(1800, value.velocity.width))
        let vy = max(-1800, min(1800, value.velocity.height))
        let raw = rawCenter(translation)
        dragBaseOffset = .zero
        dragVelocity = .zero

        // Закрываем при отпускании внутри сферы либо при чётком броске прямо в неё
        let tossedIntoOrb: Bool = {
            guard stashedSide == nil, vy > 440, raw.y > containerSize.height * 0.46 else { return false }
            let projected = CGPoint(x: raw.x + vx * 0.14, y: raw.y + vy * 0.14)
            return hypot(projected.x - closeTargetCenter.x, projected.y - closeTargetCenter.y) < closeTargetRadius * 1.18
        }()

        if isOverCloseTarget || tossedIntoOrb {
            closeIntoBottomOrb(velocity: CGSize(width: vx, height: vy))
            return
        }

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

        if changedStash || newCorner != corner {
            SlooshHaptics.land()
        }

        // Если окно было деформировано у сферы и возвращается в угол (без боковой полки) —
        // доводим весь возврат и распрямление воронки на 120Hz Metal-пружине без единого скачка.
        if newStash == nil && genieDirector.mode == .trackingDrag {
            let targetCornerCenter = centerPoint(for: newCorner)
            isDragging = false
            isOverCloseTarget = false
            orbPullOffset = .zero
            stashedSide = nil
            storedCorner = newCorner.rawValue
            dragTranslation = .zero
            genieDirector.beginSpringReturn(
                to: targetCornerCenter,
                velocity: CGSize(width: vx, height: vy)
            ) {}
            return
        }

        if let newStash {
            activeStashSide = newStash
        }
        genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)
        let speed = hypot(vx, vy)
        let settleDuration: Double = speed > 1000 ? 0.42 : 0.50
        let settleBounce: Double = speed > 1000 ? 0.14 : 0.10

        withAnimation(.spring(duration: settleDuration, bounce: settleBounce)) {
            isDragging = false
            isOverCloseTarget = false
            orbPullOffset = .zero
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
                    genieDirector.stopImmediately(detachVideoOutput: !vm.isClipMode)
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
                            dragBaseOffset = .zero
                            dragTranslation = .zero
                        }
                    }
                }
                pinchScale = value.magnification

                let rawWidth = clampedStoredWidth * value.magnification
                let atBoundary = rawWidth <= minCardWidth || rawWidth >= maxCardWidth
                if atBoundary && !hitPinchBoundary {
                    SlooshHaptics.boundary()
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

// MARK: - Изолированные сабвью мини-плеера

private struct MiniPlayerVideoSurface: View {
    let player: AVPlayer?
    @Binding var pipController: AVPictureInPictureController?

    var body: some View {
        VideoLayerView(
            player: player,
            pipController: $pipController,
            videoGravity: .resizeAspectFill
        )
        .allowsHitTesting(false)
    }
}

private struct MiniPlayerStashVideoModifier: ViewModifier, Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, progress))
        content
            .scaleEffect(p > 0.002 ? 1.0 + 0.08 * p : 1.0)
            .blur(radius: p > 0.002 ? 14 * p : 0)
            .saturation(p > 0.002 ? 1.0 + 0.24 * Double(p) : 1.0)
    }
}

private struct MiniPlayerStashGlassOverlayModifier: ViewModifier, Animatable {
    var progress: CGFloat
    let side: HorizontalEdge
    let cornerRadius: CGFloat
    let stashPeek: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, progress))
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            content
            if p > 0.002 {
                ZStack(alignment: side == .leading ? .trailing : .leading) {
                    Color.black.opacity(0.24)
                        .glassEffect(.regular, in: shape)

                    Image(systemName: side == .leading ? "chevron.compact.right" : "chevron.compact.left")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .glassForeground()
                        .frame(width: stashPeek)
                        .scaleEffect(0.84 + 0.16 * p)
                }
                .opacity(Double(p))
                .allowsHitTesting(false)
            }
        }
    }
}

private struct MiniPlayerLifecycleBlurModifier: ViewModifier, Animatable {
    var appearProgress: CGFloat
    var closeProgress: CGFloat
    let cornerRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(appearProgress, closeProgress) }
        set {
            appearProgress = newValue.first
            closeProgress = newValue.second
        }
    }

    func body(content: Content) -> some View {
        let a = min(1, max(0, appearProgress))
        let c = min(1, max(0, closeProgress))

        if a >= 0.998 && c <= 0.002 {
            content
        } else {
            let appearBlur = (1.0 - a) * 10.0
            let closeBlur = c * 22.0
            let totalBlur = max(appearBlur, closeBlur)

            let scale = (0.88 + 0.12 * a) * (1.0 - 0.16 * c)
            let alpha = Double(a) * Double(max(0, 1.0 - pow(c, 1.25)))
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

            content
                .overlay {
                    if c > 0.002 {
                        Color.black.opacity(0.20 * Double(c))
                            .glassEffect(.regular, in: shape)
                            .opacity(Double(min(1, c * 1.35)))
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(shape)
                .blur(radius: totalBlur)
                .scaleEffect(scale)
                .opacity(alpha)
        }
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
            seconds = PlayerTimeSafety.wholeSeconds(timeTracker.currentTime.rounded()) ?? 0
            prefix = ""
        case .remaining:
            seconds = PlayerTimeSafety.wholeSeconds((duration - timeTracker.currentTime).rounded()) ?? 0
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
