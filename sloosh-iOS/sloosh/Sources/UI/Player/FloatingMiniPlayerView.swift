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

// MARK: - Плавающий мини-плеер (120fps CoreAnimation + iOS Liquid Glass)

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

    func body(content: Content) -> some View {
        content
            .scaleEffect(isActive ? scale : 1.0)
            .opacity(isActive ? 0 : 1)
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

/// Аппаратный 120Hz `Animatable` модификатор притяжения и плавного всасывания в сферу `×`:
/// - Без 3D-перекосов и перерисовки снимков кадров — чистые CoreAnimation-преобразования живого `AVPlayerLayer`;
/// - При приближении (`proximity` 0 → 1) плавно уменьшает карточку и мягко подтягивает её к сфере;
/// - При захвате (`capture` 0 ↔ 1) усаживает миниатюру прямо под полупрозрачную стеклянную сферу `×`;
/// - При отпускании (`closeProgress` 0 → 1) втягивает окно в центр сферы с сохранением инерции броска.
private struct MiniPlayerSuctionTransformModifier: ViewModifier, Animatable {
    var capture: CGFloat
    var closeProgress: CGFloat
    var fingerCenter: CGPoint
    let isSuctionActive: Bool
    let isDragging: Bool
    let sinkPos: CGPoint
    let cardSize: CGSize
    let containerSize: CGSize
    let baseCornerRadius: CGFloat

    var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<CGFloat, CGFloat>
    > {
        get {
            AnimatablePair(
                AnimatablePair(capture, closeProgress),
                AnimatablePair(fingerCenter.x, fingerCenter.y)
            )
        }
        set {
            capture = newValue.first.first
            closeProgress = newValue.first.second
            fingerCenter = CGPoint(x: newValue.second.first, y: newValue.second.second)
        }
    }

    func body(content: Content) -> some View {
        let clampedCap = max(0, min(1.15, capture))
        let closeBlend = max(0, min(1, closeProgress))

        // Гладкая C²-близость к сфере закрытия (1.0 прямо у границы сферы)
        let proximity: CGFloat = {
            guard isSuctionActive else { return 0 }
            let d = hypot(fingerCenter.x - sinkPos.x, fingerCenter.y - sinkPos.y)
            let outer: CGFloat = 215
            let inner: CGFloat = 70
            guard d < outer else { return 0 }
            let t = max(0, min(1, (outer - d) / (outer - inner)))
            return t * t * t * (t * (t * 6 - 15) + 10)
        }()

        // 1. Магнитная тяга: лёгкая на подходе (18%), мягкая привязка в центре сферы при захвате (78%)
        let pullWeight = max(0, min(1, proximity * 0.18 + clampedCap * 0.60))
        let tetheredCenter = CGPoint(
            x: fingerCenter.x + (sinkPos.x - fingerCenter.x) * pullWeight,
            y: fingerCenter.y + (sinkPos.y - fingerCenter.y) * pullWeight
        )
        let effectiveCenter = CGPoint(
            x: tetheredCenter.x + (sinkPos.x - tetheredCenter.x) * closeBlend,
            y: tetheredCenter.y + (sinkPos.y - tetheredCenter.y) * closeBlend
        )

        // 2. Плавное уменьшение: тактильный lift 1.02 при перетаскивании -> 0.56 на подходе -> 0.23 под сферой -> 0.015 внутри
        let dragLift: CGFloat = isDragging ? 1.02 : 1.0
        let proxScale = dragLift - proximity * (dragLift - 0.56)
        let capScale = proxScale + (0.23 - proxScale) * clampedCap
        let finalScale = max(0.015, capScale * (1.0 - closeBlend * 0.94))

        // 3. Скругление плавно переходит в мягкую каплю под сферой (не обрезая тень)
        let morphT = max(0, min(1, clampedCap * 0.85 + closeBlend * 0.45))
        let targetPillRadius = min(cardSize.width, cardSize.height) * 0.5
        let cornerRadius = baseCornerRadius + (targetPillRadius - baseCornerRadius) * morphT

        // 4. Видео остаётся живым до входа внутрь сферы, затем растворяется за 45% до конца
        let fadeOut = Double(1.0 - smoothstep(0.42, 0.94, closeBlend))
        let shadowAlpha = 0.38 * Double(max(0, 1.0 - clampedCap * 0.65 - closeBlend))

        content
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .shadow(color: .black.opacity(shadowAlpha), radius: 18, x: 0, y: 10)
            .shadow(color: .black.opacity(shadowAlpha * 0.5), radius: 4, x: 0, y: 2)
            .scaleEffect(finalScale)
            .opacity(max(0, min(1, fadeOut)))
            .offset(
                x: effectiveCenter.x - containerSize.width / 2,
                y: effectiveCenter.y - cardSize.height / 2
            )
    }

    private func smoothstep(_ e0: CGFloat, _ e1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = max(0, min(1, (x - e0) / max(0.0001, e1 - e0)))
        return t * t * (3 - 2 * t)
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
                    active: MiniPlayerAppearModifier(isActive: true, scale: 0.80),
                    identity: MiniPlayerAppearModifier(isActive: false, scale: 1.0)
                ),
                removal: .modifier(
                    active: MiniPlayerAppearModifier(isActive: true, scale: 0.86),
                    identity: MiniPlayerAppearModifier(isActive: false, scale: 1.0)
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
    @State private var isDragging = false
    @State private var pinchScale: CGFloat = 1.0
    @State private var isPinching = false
    @State private var hitPinchBoundary = false

    // Состояния плавного 120fps всасывания в сферу «×»
    @State private var isOverCloseTarget = false
    @State private var captureAmount: CGFloat = 0
    @State private var closeProgress: CGFloat = 0
    @State private var isClosing = false
    @State private var closingIntoOrb = false
    @State private var buttonCloseScale: CGFloat = 1.0
    @State private var buttonCloseOpacity: Double = 1.0
    @State private var orbKickOffset: CGSize = .zero
    @State private var orbSwallowScale: CGFloat = 1.0
    @State private var orbOpacity: Double = 1.0

    @State private var showControls = false
    @State private var seekBackPulse = false
    @State private var seekForwardPulse = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    // MARK: Геометрия и пропорции

    private let horizontalInset: CGFloat = 12
    private let topReserved: CGFloat = 56
    private let bottomReserved: CGFloat = 78
    private let stashPeek: CGFloat = 42
    private let closeTargetSize: CGFloat = 58
    private let closeTargetRadius: CGFloat = 76

    private var isClosingNow: Bool { isClosing }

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

    /// Позиция сферы «×» над плавающим таб-баром (никогда не перекрывает вкладки).
    private var closeTargetCenter: CGPoint {
        CGPoint(
            x: containerSize.width / 2,
            y: max(topBound + 48, containerSize.height - 110)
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

    /// Координата центра карточки непосредственно за пальцем с мягкой резинкой у краёв.
    private var fingerClampedCenter: CGPoint {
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
        return CGPoint(x: x, y: y)
    }

    private var orbProximity: CGFloat {
        if isClosing && closingIntoOrb { return 1 }
        guard showsCloseTarget else { return 0 }
        let dist = hypot(
            fingerClampedCenter.x - closeTargetCenter.x,
            fingerClampedCenter.y - closeTargetCenter.y
        )
        let outer: CGFloat = 215
        let inner: CGFloat = 70
        guard dist < outer else { return 0 }
        let t = max(0, min(1, (outer - dist) / (outer - inner)))
        return t * t * t * (t * (t * 6 - 15) + 10)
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

        guard isDragging, !isOverCloseTarget, !isPinching, orbProximity < 0.08 else { return (nil, 0) }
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
        isDragging && !isPinching && stashedSide == nil && hypot(dragTranslation.width, dragTranslation.height) > 18
    }

    private var isSuctionLayerVisible: Bool {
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
        !isControlsVisible && stashedSide == nil && !isPinching && !isOverCloseTarget && !isClosing && (vm.isLoading || vm.isBuffering) && vm.error == nil
    }

    // MARK: Body

    var body: some View {
        let currentFingerCenter = fingerClampedCenter

        ZStack(alignment: .top) {
            // 1. Живая видеокарточка с чистыми CoreAnimation-преобразованиями
            card
                .scaleEffect(buttonCloseScale)
                .opacity(buttonCloseOpacity)
                .modifier(
                    MiniPlayerSuctionTransformModifier(
                        capture: captureAmount,
                        closeProgress: closeProgress,
                        fingerCenter: currentFingerCenter,
                        isSuctionActive: isSuctionLayerVisible,
                        isDragging: isDragging,
                        sinkPos: closeTargetCenter,
                        cardSize: cardSize,
                        containerSize: containerSize,
                        baseCornerRadius: cardCornerRadius
                    )
                )
                .allowsHitTesting(!isClosingNow)

            // 2. Полупрозрачная Liquid Glass сфера «×» поверх видео: при втягивании
            //    видео мягко проходит под матовым стеклом и исчезает внутри неё
            ZStack {
                if isSuctionLayerVisible {
                    closeTargetOrb(proximity: orbProximity)
                        .offset(
                            x: closeTargetCenter.x - containerSize.width / 2 + orbKickOffset.width,
                            y: closeTargetCenter.y - closeTargetSize / 2 + orbKickOffset.height
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.62)))
                }
            }
            .animation(.spring(response: 0.30, dampingFraction: 0.78), value: isSuctionLayerVisible)
            .allowsHitTesting(false)
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .top)
        .onAppear {
            if !vm.isPlaying {
                withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                    showControls = true
                }
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
        }
    }

    // MARK: Сфера закрытия «×» (Liquid Glass + инерционная отдача)

    private func closeTargetOrb(proximity: CGFloat) -> some View {
        let baseScale: CGFloat = isOverCloseTarget ? 1.18 : (1.0 + proximity * 0.08)
        return Image(systemName: "xmark")
            .font(.system(size: isOverCloseTarget ? 21 : 18, weight: .semibold))
            .foregroundStyle(isOverCloseTarget ? Color.white : Color.white.opacity(0.92))
            .glassForeground()
            .frame(width: closeTargetSize, height: closeTargetSize)
            .glassEffect(.regular, in: .circle)
            .shadow(color: .black.opacity(0.28), radius: 12, x: 0, y: 5)
            .scaleEffect(baseScale * orbSwallowScale)
            .opacity(orbOpacity)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: isOverCloseTarget)
            .environment(\.colorScheme, .dark)
            .accessibilityHidden(true)
    }

    // MARK: Карточка

    private var card: some View {
        let stash = liveStashState
        let stashProgress = stash.progress
        let shape = RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
        let videoBlur: CGFloat = stashProgress > 0.01 ? 14 * stashProgress : 0

        return ZStack {
            Color.black

            // 1. Живой аппаратный видеослой
            MiniPlayerVideoSurface(
                player: vm.player,
                pipController: $miniPipController,
                blurRadius: videoBlur,
                stashProgress: stashProgress
            )

            // 2. Индикатор WatchParty при скрытых контролах
            if watchPartyRepo.isConnected && !isControlsVisible && stashProgress < 0.2 && captureAmount < 0.3 {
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

            // 6. Матовый Liquid Glass слой боковой полки — без обводок и иконки звука, только крупная стрелка
            if let side = stash.side, stashProgress > 0.01 {
                stashedGlassOverlay(side: side, progress: stashProgress, shape: shape)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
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
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        manager.expand()
    }

    /// Закрытие по кнопке «×» в углу мини-плеера — мягкое пружинное схлопывание на месте.
    private func closeFromButton() {
        guard !isClosing else { return }
        hideControlsTask?.cancel()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isClosing = true
        closingIntoOrb = false
        showControls = false

        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            buttonCloseScale = 0.72
            buttonCloseOpacity = 0
        }

        let targetVM = vm
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            if manager.isManaging(targetVM) {
                manager.close(leaveWatchParty: true)
            }
        }
    }

    /// 120fps аппаратное всасывание в сферу «×» с точным сохранением скорости броска.
    private func closeIntoBottomOrb(velocity: CGSize) {
        guard !isClosing else { return }
        hideControlsTask?.cancel()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        isClosing = true
        closingIntoOrb = true
        isDragging = false
        showControls = false

        let currentPos = fingerClampedCenter
        let toSink = CGPoint(
            x: closeTargetCenter.x - currentPos.x,
            y: closeTargetCenter.y - currentPos.y
        )
        let dist = max(1, hypot(toSink.x, toSink.y))
        let speedTowardSink = max(0, (velocity.width * toSink.x + velocity.height * toSink.y) / dist)
        let normalizedVel = Double(max(0.5, min(7.0, speedTowardSink / max(45, dist))))

        // 1. Втягиваем миниатюру прямо внутрь сферы «×» (инерционная пружина без отскока назад)
        withAnimation(.interpolatingSpring(mass: 0.68, stiffness: 320, damping: 26, initialVelocity: normalizedVel)) {
            captureAmount = 1.0
            closeProgress = 1.0
            dragTranslation = CGSize(
                width: closeTargetCenter.x - restingCenter.x,
                height: closeTargetCenter.y - restingCenter.y
            )
        }

        // 2. Сфера физически принимает импульс («глоток» + упругий сдвиг по вектору броска)
        let kickX = max(-9, min(9, velocity.width * 0.010))
        let kickY = max(-6, min(11, velocity.height * 0.010 + 3.5))
        withAnimation(.spring(response: 0.19, dampingFraction: 0.56)) {
            orbKickOffset = CGSize(width: kickX, height: kickY)
            orbSwallowScale = 1.18
        }

        let targetVM = vm
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            withAnimation(.spring(response: 0.26, dampingFraction: 0.80)) {
                orbKickOffset = .zero
                orbSwallowScale = 0.45
                orbOpacity = 0
            }

            try? await Task.sleep(for: .milliseconds(210))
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

    // MARK: Жесты (100% 120fps без блокировки главного потока)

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
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                        isDragging = true
                    }
                }
                dragTranslation = value.translation

                guard stashedSide == nil else { return }
                let current = fingerClampedCenter
                let distance = hypot(current.x - closeTargetCenter.x, current.y - closeTargetCenter.y)
                let threshold = isOverCloseTarget ? closeTargetRadius + 22 : closeTargetRadius
                let over = distance < threshold
                if over != isOverCloseTarget {
                    if over {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            isOverCloseTarget = true
                            captureAmount = 1.0
                        }
                    } else {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.74)) {
                            isOverCloseTarget = false
                            captureAmount = 0
                        }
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

        // Закрываем либо при отпускании внутри сферы, либо при прицельном броске вниз прямо в неё
        let tossedIntoOrb: Bool = {
            guard stashedSide == nil, vy > 460, raw.y > containerSize.height * 0.48 else { return false }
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
        let speed = hypot(vx, vy)
        let settleDuration: Double = speed > 1000 ? 0.42 : 0.50
        let settleBounce: Double = speed > 1000 ? 0.14 : 0.10

        if changedStash || newCorner != corner {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }

        withAnimation(.spring(duration: settleDuration, bounce: settleBounce)) {
            isDragging = false
            isOverCloseTarget = false
            captureAmount = 0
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
                            captureAmount = 0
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
