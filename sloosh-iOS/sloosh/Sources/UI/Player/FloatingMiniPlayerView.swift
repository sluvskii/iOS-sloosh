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

// MARK: - Плавающий мини-плеер (поведение системного PiP)
//
// • Перетаскивание с инерцией и магнитной привязкой к 4 углам (угол запоминается).
// • Смахивание к краю НЕ закрывает фильм, а прячет окно за край («полка», как в iOS PiP):
//   видео продолжает играть, вернуть — тапом по язычку или жестом обратно.
// • Закрыть можно только осознанно: крестиком в контролах или перетащив окно на цель «×»,
//   которая появляется внизу экрана во время перетаскивания.
// • Pinch — два размера окна (запоминается). Одиночный тап — контролы без задержки.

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
                insertion: .scale(scale: 0.6).combined(with: .opacity),
                removal: .scale(scale: 0.85).combined(with: .opacity)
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
    @AppStorage("miniPlayerLargeSize") private var isLargeSize = false

    @State private var stashedSide: HorizontalEdge?
    @State private var dragTranslation: CGSize = .zero
    @State private var isDragging = false
    @State private var isOverCloseTarget = false
    @State private var isClosing = false
    @State private var showControls = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    // MARK: Геометрия

    private let horizontalInset: CGFloat = 12
    private let topReserved: CGFloat = 56      // не перекрываем кнопки навигационной панели
    private let bottomReserved: CGFloat = 78   // не перекрываем плавающий таб-бар
    private let stashPeek: CGFloat = 30        // видимая часть окна, спрятанного за край
    private let closeTargetSize: CGFloat = 64
    private let closeTargetRadius: CGFloat = 72

    private var corner: MiniPlayerCorner {
        MiniPlayerCorner(rawValue: storedCorner) ?? .bottomTrailing
    }

    private var cardSize: CGSize {
        let maxAllowedWidth = max(160, containerSize.width - horizontalInset * 2)
        let targetWidth: CGFloat = isLargeSize ? min(276, maxAllowedWidth) : min(200, maxAllowedWidth)
        return CGSize(width: targetWidth, height: (targetWidth * 9.0 / 16.0).rounded())
    }

    private var topBound: CGFloat { topReserved + cardSize.height / 2 }
    private var bottomBound: CGFloat { max(topBound, containerSize.height - bottomReserved - cardSize.height / 2) }
    private var leadingBound: CGFloat { horizontalInset + cardSize.width / 2 }
    private var trailingBound: CGFloat { max(leadingBound, containerSize.width - horizontalInset - cardSize.width / 2) }

    private var closeTargetCenter: CGPoint {
        CGPoint(x: containerSize.width / 2, y: containerSize.height - 34)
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

    /// Точка покоя без учёта текущего жеста.
    private var restingCenter: CGPoint {
        let base = centerPoint(for: corner)
        if let stashedSide {
            return CGPoint(x: stashedX(stashedSide), y: base.y)
        }
        return base
    }

    /// Сырой центр под пальцем (без резинки) — используется для логики целей.
    private func rawCenter(_ translation: CGSize) -> CGPoint {
        CGPoint(x: restingCenter.x + translation.width, y: restingCenter.y + translation.height)
    }

    /// Визуальный центр: резиновое сопротивление у верхней границы и за пределами экрана.
    private var displayCenter: CGPoint {
        if isOverCloseTarget || isClosing {
            return closeTargetCenter
        }
        let raw = rawCenter(dragTranslation)
        var y = raw.y
        if y < topBound {
            y = topBound - rubberBand(topBound - y, limit: 60)
        }
        let maxY = containerSize.height - cardSize.height * 0.25
        if y > maxY {
            y = maxY + rubberBand(y - maxY, limit: 40)
        }
        var x = raw.x
        let minX = stashedX(.leading)
        let maxX = stashedX(.trailing)
        if x < minX {
            x = minX - rubberBand(minX - x, limit: 40)
        } else if x > maxX {
            x = maxX + rubberBand(x - maxX, limit: 40)
        }
        return CGPoint(x: x, y: y)
    }

    private func rubberBand(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0 else { return 0 }
        return limit * (1 - 1 / (distance / limit * 0.55 + 1))
    }

    private var showsCloseTarget: Bool {
        isDragging && stashedSide == nil && hypot(dragTranslation.width, dragTranslation.height) > 18
    }

    private var cardScale: CGFloat {
        if isClosing { return 0.2 }
        if isOverCloseTarget { return 0.55 }
        if isDragging { return 1.03 }
        return 1.0
    }

    private var compactSubtitle: String? {
        if !vm.isMovie, let season = vm.currentSeason, let episode = vm.currentEpisode {
            return "\(season) сезон · \(episode) серия"
        }
        return vm.fallbackTitle.isEmpty ? nil : vm.fallbackTitle
    }

    private var shouldShowStandaloneBuffering: Bool {
        !showControls && stashedSide == nil && (vm.isLoading || vm.isBuffering) && vm.error == nil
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

            // Цель «×» поверх карточки: окно визуально «затягивается» под неё.
            closeTarget
                .offset(
                    x: closeTargetCenter.x - containerSize.width / 2,
                    y: closeTargetCenter.y - closeTargetSize / 2
                )
                .allowsHitTesting(false)
        }
        .onAppear {
            if !vm.isPlaying {
                showControls = true
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
        }
    }

    // MARK: Цель закрытия

    private var closeTarget: some View {
        Image(systemName: "xmark")
            .font(.system(size: isOverCloseTarget ? 22 : 19, weight: .bold))
            .foregroundStyle(isOverCloseTarget ? Color.white : Color.white.opacity(0.9))
            .frame(width: closeTargetSize, height: closeTargetSize)
            .background {
                Circle()
                    .fill(Color.red.opacity(isOverCloseTarget ? 0.85 : 0))
            }
            .glassEffect(.regular, in: .circle)
            .scaleEffect(isOverCloseTarget ? 1.18 : (showsCloseTarget ? 1 : 0.6))
            .opacity(showsCloseTarget || isClosing ? 1 : 0)
            .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 4)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isOverCloseTarget)
            .animation(.easeInOut(duration: 0.2), value: showsCloseTarget)
            .environment(\.colorScheme, .dark)
            .accessibilityHidden(true)
    }

    // MARK: Карточка

    private var card: some View {
        ZStack {
            Color.black

            VideoLayerView(
                player: vm.player,
                pipController: $miniPipController,
                videoGravity: .resizeAspectFill
            )
            .allowsHitTesting(false)

            if watchPartyRepo.isConnected && !showControls && stashedSide == nil {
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
            }

            if shouldShowStandaloneBuffering {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white.opacity(0.85))
                    .frame(width: 38, height: 38)
                    .glassEffect(.regular, in: .circle)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }

            if showControls && stashedSide == nil && !isDragging {
                controlsOverlay
                    .transition(.opacity)
            }

            if let stashedSide {
                stashHandle(side: stashedSide)
                    .transition(.opacity)
            }

            VStack {
                Spacer()
                MiniPlayerProgressBar(timeTracker: vm.timeTracker)
            }
            .opacity(stashedSide == nil ? 1 : 0)
            .allowsHitTesting(false)
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(isDragging ? 0.5 : 0.4), radius: isDragging ? 26 : 18, x: 0, y: isDragging ? 14 : 8)
        .shadow(color: .black.opacity(0.2), radius: 3, x: 0, y: 1)
        .scaleEffect(cardScale)
        .opacity(isClosing ? 0 : 1)
        .environment(\.colorScheme, .dark)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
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
                withAnimation(.easeInOut(duration: 0.18)) {
                    showControls = true
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Мини-плеер: \(vm.fallbackTitle)")
        .accessibilityAction(named: Text("Развернуть")) { expand() }
        .accessibilityAction(named: Text(vm.isPlaying ? "Пауза" : "Воспроизвести")) { vm.togglePlayPause() }
        .accessibilityAction(named: Text("Закрыть")) { closeAnimated() }
    }

    // MARK: Язычок спрятанного окна

    private func stashHandle(side: HorizontalEdge) -> some View {
        ZStack(alignment: side == .leading ? .trailing : .leading) {
            Color.black.opacity(0.35)
                .allowsHitTesting(false)

            Image(systemName: side == .leading ? "chevron.compact.right" : "chevron.compact.left")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: stashPeek - 6, height: 52)
                .glassEffect(.regular, in: .capsule)
                .padding(side == .leading ? .trailing : .leading, 3)
                .allowsHitTesting(false)
        }
    }

    // MARK: Контролы

    private var controlsOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [Color.black.opacity(0.45), Color.black.opacity(0.15), Color.black.opacity(0.5)],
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
                                size: 30,
                                iconSize: 12,
                                id: "miniExpand",
                                label: "Развернуть на весь экран"
                            ) {
                                expand()
                            }

                            Spacer()

                            miniButton(
                                icon: "xmark",
                                size: 30,
                                iconSize: 12,
                                id: "miniClose",
                                label: "Закрыть мини-плеер"
                            ) {
                                closeAnimated()
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 8)

                        Spacer(minLength: 0)

                        HStack(spacing: 6) {
                            if watchPartyRepo.isConnected {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                            }
                            if let subtitle = compactSubtitle {
                                Text(subtitle)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            MiniPlayerRemainingLabel(timeTracker: vm.timeTracker)
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                    }

                    HStack(spacing: isLargeSize ? 20 : 12) {
                        miniButton(
                            icon: "gobackward.10",
                            size: 32,
                            iconSize: 13,
                            id: "miniBack",
                            label: "Назад на 10 секунд"
                        ) {
                            vm.seek(by: -10)
                            scheduleAutoHideControls()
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
                                        .tint(.white.opacity(0.85))
                                } else {
                                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .glassForeground()
                                        .contentTransition(.symbolEffect(.replace))
                                        .offset(x: vm.isPlaying ? 0 : 1)
                                }
                            }
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                        }
                        .buttonStyle(.glassPress)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .glassEffectID("miniPlay", in: miniGlassNS)
                        .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")

                        miniButton(
                            icon: "goforward.10",
                            size: 32,
                            iconSize: 13,
                            id: "miniForward",
                            label: "Вперёд на 10 секунд"
                        ) {
                            vm.seek(by: 10)
                            scheduleAutoHideControls()
                        }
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

    // MARK: Действия

    private func handleTap() {
        guard !isClosing else { return }
        if stashedSide != nil {
            unstash(toLeading: stashedSide == .leading)
            return
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            showControls.toggle()
        }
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
        withAnimation(.easeIn(duration: 0.2)) {
            isClosing = true
        }
        let targetVM = vm
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            if manager.isManaging(targetVM) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    manager.close(leaveWatchParty: true)
                }
            }
        }
    }

    private func unstash(toLeading: Bool) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
            storedCorner = MiniPlayerCorner.make(top: corner.isTop, leading: toLeading).rawValue
            stashedSide = nil
            dragTranslation = .zero
        }
        if !vm.isPlaying {
            withAnimation(.easeInOut(duration: 0.18)) { showControls = true }
        }
    }

    // MARK: Жесты

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { value in
                guard !isClosing else { return }
                if !isDragging {
                    isDragging = true
                    hideControlsTask?.cancel()
                }
                dragTranslation = value.translation

                guard stashedSide == nil else { return }
                let raw = rawCenter(value.translation)
                let distance = hypot(raw.x - closeTargetCenter.x, raw.y - closeTargetCenter.y)
                // Гистерезис: войти сложнее, чем выйти — без дребезга на границе.
                let threshold = isOverCloseTarget ? closeTargetRadius + 18 : closeTargetRadius
                let over = distance < threshold
                if over != isOverCloseTarget {
                    if over {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    } else {
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                        isOverCloseTarget = over
                    }
                }
            }
            .onEnded { value in
                guard !isClosing else { return }
                handleDragEnd(value)
            }
    }

    private func handleDragEnd(_ value: DragGesture.Value) {
        let translation = value.translation
        let predicted = value.predictedEndTranslation
        let raw = rawCenter(translation)

        if isOverCloseTarget {
            isDragging = false
            closeAnimated()
            return
        }

        // Умеренная инерция: учитываем бросок, но не даём ему улететь слишком далеко.
        let projected = CGPoint(
            x: raw.x + (predicted.width - translation.width) * 0.55,
            y: raw.y + (predicted.height - translation.height) * 0.55
        )
        let goesTop = abs(projected.y - topBound) < abs(projected.y - bottomBound)

        var newStash: HorizontalEdge? = stashedSide
        var newLeading = corner.isLeading

        if let side = stashedSide {
            // Из «полки» возвращаем только явным движением внутрь экрана.
            let inward = side == .leading ? translation.width : -translation.width
            let projectedInward = side == .leading
                ? predicted.width
                : -predicted.width
            if inward > 44 || projectedInward > 140 {
                newStash = nil
                newLeading = side == .leading
            }
        } else {
            let width = cardSize.width
            let offLeft = max(0, (width / 2 - raw.x) / width)
            let offRight = max(0, (raw.x + width / 2 - containerSize.width) / width)
            let flingLeft = projected.x < leadingBound - width * 0.9 && abs(predicted.width) > abs(predicted.height) * 1.4
            let flingRight = projected.x > trailingBound + width * 0.9 && abs(predicted.width) > abs(predicted.height) * 1.4

            if offLeft > 0.4 || flingLeft {
                newStash = .leading
                newLeading = true
            } else if offRight > 0.4 || flingRight {
                newStash = .trailing
                newLeading = false
            } else {
                newLeading = abs(projected.x - leadingBound) < abs(projected.x - trailingBound)
            }
        }

        let newCorner = MiniPlayerCorner.make(top: goesTop, leading: newLeading)
        let changedStash = newStash != stashedSide

        if changedStash || newCorner != corner {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }

        withAnimation(.spring(response: 0.42, dampingFraction: 0.8)) {
            isDragging = false
            stashedSide = newStash
            storedCorner = newCorner.rawValue
            dragTranslation = .zero
        }

        if newStash != nil {
            withAnimation(.easeInOut(duration: 0.18)) { showControls = false }
        } else if changedStash && !vm.isPlaying {
            withAnimation(.easeInOut(duration: 0.18)) { showControls = true }
        } else if showControls {
            scheduleAutoHideControls()
        }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onEnded { value in
                guard stashedSide == nil, !isClosing else { return }
                if !isLargeSize && value.magnification > 1.12 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                        isLargeSize = true
                    }
                } else if isLargeSize && value.magnification < 0.88 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                        isLargeSize = false
                    }
                }
            }
    }

    // MARK: Автоскрытие контролов

    private func scheduleAutoHideControls() {
        hideControlsTask?.cancel()
        guard vm.isPlaying, showControls else { return }
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            if vm.isPlaying && !isDragging {
                withAnimation(.easeInOut(duration: 0.22)) {
                    showControls = false
                }
            }
        }
    }
}

// MARK: - Изолированные подписчики на время (не перерисовывают видеослой)

private struct MiniPlayerProgressBar: View {
    @ObservedObject var timeTracker: PlayerTimeTracker

    private var progress: Double {
        guard timeTracker.currentDuration > 0 else { return 0 }
        return min(1, max(0, timeTracker.currentTime / timeTracker.currentDuration))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.2))

                Rectangle()
                    .fill(Color.slooshAccent)
                    .frame(width: geo.size.width * progress)
            }
        }
        .frame(height: 2.5)
    }
}

private struct MiniPlayerRemainingLabel: View {
    @ObservedObject var timeTracker: PlayerTimeTracker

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
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
        }
    }
}
