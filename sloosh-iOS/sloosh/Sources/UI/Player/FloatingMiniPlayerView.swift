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

    /// Разворачивает мини-плеер обратно в полноэкранный режим с 0ms задержки.
    func expand() {
        guard activeViewModel != nil else { return }
        isExpandedPresented = true
    }

    /// Полностью закрывает мини-плеер и освобождает ресурсы.
    func close(preserveSharedServices: Bool = false) {
        guard let vm = activeViewModel else {
            isExpandedPresented = false
            return
        }
        isExpandedPresented = false
        activeViewModel = nil
        vm.prepareForDismiss()
        vm.cleanup(preserveSharedServices: preserveSharedServices)
    }

    /// Закрывает предыдущую мини-сессию перед запуском нового фильма, не трогая общие аудио/прокси сервисы.
    func closeForReplacement(except incoming: PlayerViewModel) {
        guard let existing = activeViewModel, existing !== incoming else { return }
        close(preserveSharedServices: true)
    }
}

// MARK: - Плавающий мини-плеер в стиле YouTube / iOS PiP

private enum MiniPlayerCorner: CaseIterable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing
}

struct FloatingMiniPlayerView: View {
    @ObservedObject var manager: PlayerMiniSessionManager
    let containerSize: CGSize

    var body: some View {
        if let vm = manager.activeViewModel, manager.isMiniVisible {
            FloatingMiniPlayerCard(
                vm: vm,
                manager: manager,
                containerSize: containerSize
            )
            .transition(.asymmetric(
                insertion: .scale(scale: 0.84).combined(with: .opacity),
                removal: .scale(scale: 0.88).combined(with: .opacity)
            ))
        }
    }
}

private struct FloatingMiniPlayerCard: View {
    @ObservedObject var vm: PlayerViewModel
    @ObservedObject var manager: PlayerMiniSessionManager
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared

    let containerSize: CGSize

    @State private var corner: MiniPlayerCorner = .bottomTrailing
    @State private var isLargeSize = false
    @State private var dragTranslation: CGSize = .zero
    @State private var isDragging = false
    @State private var isDismissing = false
    @State private var dismissOffsetX: CGFloat = 0
    @State private var showControls = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var miniPipController: AVPictureInPictureController?
    @Namespace private var miniGlassNS

    private let horizontalInset: CGFloat = 12

    private var cardSize: CGSize {
        let maxAllowedWidth = max(168, containerSize.width - horizontalInset * 2)
        let targetWidth: CGFloat = isLargeSize ? min(256, maxAllowedWidth) : min(196, maxAllowedWidth)
        return CGSize(width: targetWidth, height: targetWidth * 9.0 / 16.0)
    }

    // containerSize уже учитывает системные safe area insets (GeometryReader внутри ContentView)
    private var topBound: CGFloat {
        52 + cardSize.height / 2
    }

    private var bottomBound: CGFloat {
        max(topBound, containerSize.height - 64 - cardSize.height / 2)
    }

    private var leadingBound: CGFloat {
        horizontalInset + cardSize.width / 2
    }

    private var trailingBound: CGFloat {
        max(leadingBound, containerSize.width - horizontalInset - cardSize.width / 2)
    }

    private func centerPoint(for targetCorner: MiniPlayerCorner) -> CGPoint {
        switch targetCorner {
        case .topLeading:
            return CGPoint(x: leadingBound, y: topBound)
        case .topTrailing:
            return CGPoint(x: trailingBound, y: topBound)
        case .bottomLeading:
            return CGPoint(x: leadingBound, y: bottomBound)
        case .bottomTrailing:
            return CGPoint(x: trailingBound, y: bottomBound)
        }
    }

    private var currentCenter: CGPoint {
        let base = centerPoint(for: corner)
        return CGPoint(
            x: base.x + dragTranslation.width + dismissOffsetX,
            y: base.y + dragTranslation.height
        )
    }

    private var horizontalOvershoot: CGFloat {
        let x = currentCenter.x
        if x < leadingBound {
            return leadingBound - x
        } else if x > trailingBound {
            return x - trailingBound
        }
        return 0
    }

    private var dragDismissProgress: CGFloat {
        min(1, max(0, (horizontalOvershoot - 20) / 110))
    }

    private var shouldShowStandaloneBuffering: Bool {
        !showControls && (vm.isLoading || vm.isBuffering) && vm.error == nil
    }

    private var compactSubtitle: String? {
        if !vm.isMovie, let season = vm.currentSeason, let episode = vm.currentEpisode {
            return "\(season) сезон, \(episode) серия"
        }
        return vm.fallbackTitle.isEmpty ? nil : vm.fallbackTitle
    }

    var body: some View {
        ZStack {
            // 1. Чёрная подложка и живой видеослой (тот же AVPlayer без перебуферизации)
            Color.black

            VideoLayerView(
                player: vm.player,
                pipController: $miniPipController,
                videoGravity: .resizeAspectFill
            )
            .allowsHitTesting(false)

            // 2. Индикатор WatchParty при скрытых контролах
            if watchPartyRepo.isConnected && !showControls {
                VStack {
                    HStack {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                            .shadow(color: .black.opacity(0.6), radius: 2, x: 0, y: 1)
                            .padding(8)
                        Spacer()
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            // 3. Индикатор буферизации при скрытом оверлее контролов
            if shouldShowStandaloneBuffering {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white.opacity(0.85))
                    .scaleEffect(0.95)
                    .frame(width: 38, height: 38)
                    .glassEffect(.regular, in: .circle)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }

            // 4. Оверлей управления по тапу (Liquid Glass)
            if showControls {
                controlsOverlay
                    .transition(.opacity)
            }

            // 5. Тонкая полоска прогресса у нижнего края
            VStack {
                Spacer()
                MiniPlayerProgressBar(timeTracker: vm.timeTracker)
            }
            .allowsHitTesting(false)
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.42), radius: 18, x: 0, y: 8)
        .shadow(color: .black.opacity(0.22), radius: 4, x: 0, y: 2)
        .scaleEffect(isDismissing ? 0.82 : (1.0 - dragDismissProgress * 0.08))
        .opacity(isDismissing ? 0 : Double(1.0 - dragDismissProgress * 0.55))
        .environment(\.colorScheme, .dark)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(count: 2) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            hideControlsTask?.cancel()
            manager.expand()
        }
        .onTapGesture(count: 1) {
            toggleControlsOverlay()
        }
        .gesture(dragGesture)
        .simultaneousGesture(magnifyGesture)
        // ZStack(alignment: .top): базовый центр карточки — (containerSize.width / 2, cardSize.height / 2).
        // Используем .offset вместо .position, чтобы карточка никогда не расширяла свой hit-test на весь экран.
        .offset(
            x: currentCenter.x - containerSize.width / 2,
            y: currentCenter.y - cardSize.height / 2
        )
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
            hideControlsTask?.cancel()
            if let pip = miniPipController, vm.pipController === pip {
                vm.pipController = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Мини-плеер: \(vm.fallbackTitle)")
    }

    // MARK: - Оверлей кнопок управления

    private var controlsOverlay: some View {
        ZStack {
            Color.black.opacity(0.34)
                .allowsHitTesting(false)

            GlassEffectContainer(spacing: 8) {
                ZStack {
                    VStack(spacing: 0) {
                        HStack {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                hideControlsTask?.cancel()
                                manager.expand()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .glassForeground()
                                    .frame(width: 30, height: 30)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.glassPress)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .glassEffectID("miniExpand", in: miniGlassNS)
                            .accessibilityLabel("Развернуть на весь экран")

                            Spacer()

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                hideControlsTask?.cancel()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    manager.close()
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .glassForeground()
                                    .frame(width: 30, height: 30)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.glassPress)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .glassEffectID("miniClose", in: miniGlassNS)
                            .accessibilityLabel("Закрыть мини-плеер")
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 8)

                        Spacer(minLength: 0)

                        if let subtitle = compactSubtitle {
                            HStack(spacing: 5) {
                                if watchPartyRepo.isConnected {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                }
                                Text(subtitle)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.bottom, 7)
                            .allowsHitTesting(false)
                        }
                    }

                    // Центральная кнопка Play/Pause или спиннер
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
                                    .scaleEffect(0.95)
                            } else {
                                Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .glassForeground()
                                    .offset(x: vm.isPlaying ? 0 : 1)
                            }
                        }
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.glassPress)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("miniPlay", in: miniGlassNS)
                    .accessibilityLabel(vm.isPlaying ? "Пауза" : "Воспроизвести")
                }
            }
        }
    }

    // MARK: - Жесты перетаскивания, смахивания и масштабирования

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard !isDismissing else { return }
                isDragging = true
                dragTranslation = value.translation
            }
            .onEnded { value in
                guard !isDismissing else { return }
                isDragging = false

                let base = centerPoint(for: corner)
                let endX = base.x + value.translation.width
                let predictedX = base.x + value.predictedEndTranslation.width
                let predictedY = base.y + value.predictedEndTranslation.height

                // Смахивание за левый или правый край экрана закрывает мини-плеер
                let leftOvershoot = leadingBound - endX
                let rightOvershoot = endX - trailingBound
                let predictedLeftOvershoot = leadingBound - predictedX
                let predictedRightOvershoot = predictedX - trailingBound

                let shouldDismissLeft = leftOvershoot > 68 || (leftOvershoot > 28 && predictedLeftOvershoot > 130)
                let shouldDismissRight = rightOvershoot > 68 || (rightOvershoot > 28 && predictedRightOvershoot > 130)

                if shouldDismissLeft || shouldDismissRight {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let direction: CGFloat = shouldDismissLeft ? -1 : 1
                    withAnimation(.easeOut(duration: 0.2)) {
                        isDismissing = true
                        dismissOffsetX = direction * (cardSize.width + 60)
                    }
                    let targetVM = vm
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 190_000_000)
                        if manager.isManaging(targetVM) {
                            manager.close()
                        }
                    }
                    return
                }

                // Магнитное притяжение к ближайшему из 4 углов с учётом инерции
                let targetPoint = CGPoint(x: predictedX, y: predictedY)
                let nearestCorner = MiniPlayerCorner.allCases.min { lhs, rhs in
                    let p1 = centerPoint(for: lhs)
                    let p2 = centerPoint(for: rhs)
                    let d1 = hypot(p1.x - targetPoint.x, p1.y - targetPoint.y)
                    let d2 = hypot(p2.x - targetPoint.x, p2.y - targetPoint.y)
                    return d1 < d2
                } ?? corner

                withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                    corner = nearestCorner
                    dragTranslation = .zero
                }
            }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onEnded { value in
                if !isLargeSize && value.magnification > 1.15 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        isLargeSize = true
                    }
                } else if isLargeSize && value.magnification < 0.85 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        isLargeSize = false
                    }
                }
            }
    }

    // MARK: - Автоскрытие оверлея контролов

    private func toggleControlsOverlay() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showControls.toggle()
        }
        if showControls {
            scheduleAutoHideControls()
        } else {
            hideControlsTask?.cancel()
        }
    }

    private func scheduleAutoHideControls() {
        hideControlsTask?.cancel()
        guard vm.isPlaying else { return }
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            if vm.isPlaying && !isDragging {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showControls = false
                }
            }
        }
    }
}

// MARK: - Изолированная полоска прогресса (не перерисовывает видеослой при обновлении времени)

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
