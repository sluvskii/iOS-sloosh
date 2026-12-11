import SwiftUI
import UIKit
import AVFoundation

// MARK: - Единая геометрия мини-плеера (используется и в SwiftUI-карточке, и в морф-портале)

enum FloatingMiniPlayerGeometry {
    static let horizontalInset: CGFloat = 12
    static let minCardWidth: CGFloat = 164
    static let defaultWidth: Double = 228

    /// Последние реальные портретные safeAreaInsets приложения (обновляются из ContentView в портрете),
    /// чтобы целевой кадр морфа совпадал с FloatingMiniPlayerView с точностью до пикселя даже при старте из landscape.
    @MainActor private(set) static var lastKnownPortraitSafeArea: UIEdgeInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

    @MainActor
    static func recordPortraitSafeArea(size: CGSize, insets: EdgeInsets) {
        guard size.height > size.width, size.width > 1 else { return }
        lastKnownPortraitSafeArea = UIEdgeInsets(
            top: insets.top,
            left: insets.leading,
            bottom: insets.bottom,
            right: insets.trailing
        )
    }

    static func clampedWidth(storedWidth: Double, containerWidth: CGFloat) -> CGFloat {
        let maxW = max(minCardWidth, containerWidth - horizontalInset * 2)
        return min(maxW, max(minCardWidth, CGFloat(storedWidth)))
    }

    static func cardSize(storedWidth: Double, containerWidth: CGFloat) -> CGSize {
        let w = clampedWidth(storedWidth: storedWidth, containerWidth: containerWidth)
        return CGSize(width: w, height: (w * 9.0 / 16.0).rounded())
    }

    static func sizeRatio(cardWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let maxW = max(minCardWidth, containerWidth - horizontalInset * 2)
        let span = max(1, maxW - minCardWidth)
        return min(1, max(0, (cardWidth - minCardWidth) / span))
    }

    static func cornerRadius(cardWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        16 + 8 * sizeRatio(cardWidth: cardWidth, containerWidth: containerWidth)
    }

    static func topReserved(safeTop: CGFloat) -> CGFloat {
        max(safeTop + 8, 56)
    }

    static func bottomReserved(safeBottom: CGFloat) -> CGFloat {
        max(safeBottom + 76, 86)
    }

    static func restingFrame(
        containerSize: CGSize,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        cornerRaw: String,
        storedWidth: Double
    ) -> (frame: CGRect, cornerRadius: CGFloat) {
        let size = cardSize(storedWidth: storedWidth, containerWidth: containerSize.width)
        let radius = cornerRadius(cardWidth: size.width, containerWidth: containerSize.width)

        let topBound = topReserved(safeTop: safeTop) + size.height / 2
        let bottomBound = max(topBound, containerSize.height - bottomReserved(safeBottom: safeBottom) - size.height / 2)
        let leadingBound = horizontalInset + size.width / 2
        let trailingBound = max(leadingBound, containerSize.width - horizontalInset - size.width / 2)

        let isLeading = cornerRaw == "topLeading" || cornerRaw == "bottomLeading"
        let isTop = cornerRaw == "topLeading" || cornerRaw == "topTrailing"

        let center = CGPoint(
            x: isLeading ? leadingBound : trailingBound,
            y: isTop ? topBound : bottomBound
        )
        let frame = CGRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        return (frame, radius)
    }

    /// Точный прямоугольник видео внутри полноэкранного плеера в текущей ориентации (landscape или portrait),
    /// совпадающий с VideoLayerView(...).ignoresSafeArea(edges: isZoomedToFill ? .all : .vertical).
    static func videoFrame(
        in boundsSize: CGSize,
        safeAreaInsets: UIEdgeInsets = .zero,
        presentationSize: CGSize,
        isZoomedToFill: Bool
    ) -> CGRect {
        if isZoomedToFill {
            return CGRect(origin: .zero, size: boundsSize)
        }
        let aspect: CGFloat = {
            if presentationSize.width > 1, presentationSize.height > 1 {
                return min(2.6, max(0.55, presentationSize.width / presentationSize.height))
            }
            return 16.0 / 9.0
        }()

        let horizontalInsetLeft = boundsSize.width > boundsSize.height ? safeAreaInsets.left : 0
        let horizontalInsetRight = boundsSize.width > boundsSize.height ? safeAreaInsets.right : 0
        let availableWidth = max(1, boundsSize.width - horizontalInsetLeft - horizontalInsetRight)
        let availableHeight = max(1, boundsSize.height)
        let containerAspect = availableWidth / availableHeight

        let w: CGFloat
        let h: CGFloat
        if aspect > containerAspect {
            w = availableWidth
            h = min(availableHeight, (w / aspect).rounded())
        } else {
            h = availableHeight
            w = min(availableWidth, (h * aspect).rounded())
        }

        let x = horizontalInsetLeft + ((availableWidth - w) / 2).rounded()
        let y = ((availableHeight - h) / 2).rounded()
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - Живой AVPlayerLayer-слой внутри стандартного UIView-контейнера (гладкий 120Hz cornerRadius + bounds морфинг)

private final class MorphVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        guard let layer = layer as? AVPlayerLayer else {
            fatalError("MorphVideoView: expected AVPlayerLayer as backing layer")
        }
        return layer
    }
}

/// Единая карточка портала: внешний контейнер хранит непрерывную тень, внутренний `clipView` (обычный CALayer)
/// плавно интерполирует `cornerRadius` на 120Hz и клипует живой `AVPlayerLayer` без рывков.
private final class MorphCardView: UIView {
    let shadowView = UIView()
    let clipView = UIView()
    let videoView = MorphVideoView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false

        shadowView.backgroundColor = .black
        shadowView.layer.cornerCurve = .continuous
        shadowView.layer.shadowColor = UIColor.black.cgColor
        shadowView.layer.shadowOpacity = 0.38
        shadowView.layer.shadowRadius = 14
        shadowView.layer.shadowOffset = CGSize(width: 0, height: 8)
        shadowView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shadowView.frame = bounds
        addSubview(shadowView)

        clipView.backgroundColor = .black
        clipView.clipsToBounds = true
        clipView.layer.cornerCurve = .continuous
        clipView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipView.frame = bounds
        addSubview(clipView)

        videoView.backgroundColor = .black
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        videoView.frame = clipView.bounds
        videoView.playerLayer.videoGravity = .resizeAspectFill
        clipView.addSubview(videoView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCornerRadius(_ radius: CGFloat) {
        shadowView.layer.cornerRadius = radius
        clipView.layer.cornerRadius = radius
    }
}

private final class MorphRootViewController: UIViewController {
    var hideStatusBar: Bool = true
    var onWillTransition: (@MainActor (CGSize, UIViewControllerTransitionCoordinator) -> Void)?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }

    override var prefersStatusBarHidden: Bool { hideStatusBar }
    override var prefersHomeIndicatorAutoHidden: Bool { hideStatusBar }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isOpaque = false
        overrideUserInterfaceStyle = .dark
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        onWillTransition?(size, coordinator)
    }
}

@MainActor
private final class MorphTransitionFlags {
    var didStartSpring = false
    var didHandleRotation = false
}

/// Управляет единым живым `AVPlayerLayer` поверх окон во время переходов Полный экран ↔ Мини-плеер.
///
/// Архитектура zero-jank (как в нативных видеоплеерах Apple / Telegram / YouTube):
/// - Нативное `dismiss(animated: false)` / `present(animated: false)` под непрозрачной чёрной завесой
///   исключает 350мс-конфликт SwiftUI `.fullScreenCover` с `UIWindowScene.requestGeometryUpdate`.
/// - Смена системной ориентации всегда происходит под непрозрачной чёрной завесой с точной
///   математической контр-ротацией `±π/2`, поэтому пользователь НИКОГДА не видит перевёрнутый
///   или прыгающий `HomeView`/`DetailsView`/`TabBar`.
/// - Сам перелёт и разворот видеокарточки (90° ↔ 0°, масштаб, скругление, тень, растворение фона)
///   выполняются чистым 120Hz `UIViewPropertyAnimator` с Apple spring-физикой в стабильных портретных координатах.
@MainActor
final class MiniPlayerMorphCoordinator {
    static let shared = MiniPlayerMorphCoordinator()

    private var morphWindow: UIWindow?
    private weak var morphRootVC: MorphRootViewController?
    private var readyObservation: NSKeyValueObservation?
    private var fallbackTask: Task<Void, Never>?
    private var transitionFallbackTask: Task<Void, Never>?
    private var handoffFailsafeTask: Task<Void, Never>?
    private var animator: UIViewPropertyAnimator?
    private var backdropAnimator: UIViewPropertyAnimator?

    private init() {}

    var isMorphing: Bool {
        morphWindow != nil
    }

    private static func counterRotationAngle(for orientation: UIInterfaceOrientation) -> CGFloat {
        switch orientation {
        case .landscapeRight:
            return .pi / 2
        case .landscapeLeft:
            return -.pi / 2
        default:
            return 0
        }
    }

    /// Бесшовное сворачивание: Fullscreen (landscape) → Мини-плеер (портретный угол).
    func morphFromFullscreenToMini(
        player: AVPlayer?,
        isZoomedToFill: Bool,
        cornerRaw: String,
        storedWidth: Double,
        onPortalVisible: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
        onCompleted: @escaping @MainActor () -> Void
    ) {
        cancelImmediately()

        guard let scene = activeWindowScene() else {
            onPortalVisible {
                AppDelegate.lockToPortrait()
                onCompleted()
            }
            return
        }

        let currentBounds = scene.coordinateSpace.bounds
        let currentInsets = primarySafeAreaInsets(in: scene)
        let startOrientation = scene.interfaceOrientation
        let counterAngle = Self.counterRotationAngle(for: startOrientation)
        let presentationSize = player?.currentItem?.presentationSize ?? .zero
        let startRect = FloatingMiniPlayerGeometry.videoFrame(
            in: currentBounds.size,
            safeAreaInsets: currentInsets,
            presentationSize: presentationSize,
            isZoomedToFill: isZoomedToFill
        )
        let portraitSize = CGSize(
            width: min(currentBounds.width, currentBounds.height),
            height: max(currentBounds.width, currentBounds.height)
        )
        let portraitInsets = resolvedPortraitSafeArea(in: scene, currentBounds: currentBounds)
        let isCurrentlyLandscape = currentBounds.width > currentBounds.height

        mountPortalWindow(
            in: scene,
            bounds: currentBounds,
            player: player,
            initialRect: startRect,
            initialCornerRadius: 0,
            initialBackdropAlpha: 1.0,
            initialShadowAlpha: 0.0,
            hideStatusBar: true
        ) { [weak self] rootVC, backdropView, cardView in
            guard let self else { return }

            let flags = MorphTransitionFlags()

            let finishMorph: @MainActor () -> Void = { [weak self, weak cardView] in
                // Гасим тень портала синхронно с передачей под SwiftUI-карточку,
                // чтобы не накладывались две полупрозрачные тени на эти 24мс (0 моргания тени).
                cardView?.shadowView.isHidden = true
                onCompleted()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(24))
                    self?.cancelImmediately()
                }
            }

            let runPortraitSpringToCorner: @MainActor (CGSize, Bool) -> Void = { [weak self, weak rootVC, weak backdropView, weak cardView] targetPortraitSize, lifted in
                guard !flags.didStartSpring,
                      let self,
                      let rootVC,
                      let backdropView,
                      let cardView else { return }

                // Критично: UIViewPropertyAnimator нельзя стартовать внутри UIView.performWithoutAnimation
                // (иначе UIKit мгновенно телепортирует слой за 0мс без единого кадра анимации).
                guard UIView.areAnimationsEnabled else {
                    DispatchQueue.main.async { [weak self, weak rootVC, weak backdropView, weak cardView] in
                        guard !flags.didStartSpring,
                              let self,
                              let rootVC,
                              let backdropView,
                              let cardView else { return }
                        flags.didStartSpring = true
                        self.transitionFallbackTask?.cancel()
                        self.transitionFallbackTask = nil
                        rootVC.onWillTransition = nil
                        self.startMinimizeSpring(
                            in: scene,
                            rootVC: rootVC,
                            backdropView: backdropView,
                            cardView: cardView,
                            targetPortraitSize: targetPortraitSize,
                            cornerRaw: cornerRaw,
                            storedWidth: storedWidth,
                            lifted: lifted,
                            onFinished: finishMorph
                        )
                    }
                    return
                }

                flags.didStartSpring = true
                self.transitionFallbackTask?.cancel()
                self.transitionFallbackTask = nil
                rootVC.onWillTransition = nil
                self.startMinimizeSpring(
                    in: scene,
                    rootVC: rootVC,
                    backdropView: backdropView,
                    cardView: cardView,
                    targetPortraitSize: targetPortraitSize,
                    cornerRaw: cornerRaw,
                    storedWidth: storedWidth,
                    lifted: lifted,
                    onFinished: finishMorph
                )
            }

            // 1. Ловим системный переворот landscape → portrait под непрозрачной чёрной завесой:
            //    контр-ротация удерживает видео неподвижным на физическом стекле, пока приложение
            //    тихо перестраивается в портрет позади чёрного фона — 0 искажений и дёрганий!
            rootVC.onWillTransition = { [weak self, weak rootVC, weak backdropView, weak cardView] newSize, coordinator in
                guard !flags.didHandleRotation,
                      let self,
                      let rootVC,
                      let backdropView,
                      let cardView,
                      newSize.height > newSize.width else { return }

                flags.didHandleRotation = true
                self.transitionFallbackTask?.cancel()
                self.transitionFallbackTask = nil
                rootVC.onWillTransition = nil

                let portraitCenter = CGPoint(x: newSize.width / 2, y: newSize.height / 2)

                if !coordinator.isAnimated {
                    // Мгновенный системный переворот без анимации:
                    // 1) фиксируем стартовую контр-позу (+90°/-90°) и сбрасываем транзакцию в CoreAnimation (CATransaction.flush),
                    //    чтобы CA гарантированно зафиксировал кадр 0 на GPU и не схлопнул 0° → ±90° → 0° в no-op;
                    // 2) запускаем 120Hz пружину через 1 VSync (18мс), уже ПОСЛЕ выхода из UIView.performWithoutAnimation!
                    UIView.performWithoutAnimation {
                        rootVC.view.frame = CGRect(origin: .zero, size: newSize)
                        backdropView.center = portraitCenter
                        backdropView.alpha = 1.0
                        cardView.transform = .identity
                        cardView.bounds = CGRect(origin: .zero, size: startRect.size)
                        cardView.center = portraitCenter
                        cardView.transform = CGAffineTransform(rotationAngle: counterAngle)
                        cardView.setCornerRadius(0)
                        cardView.shadowView.alpha = 0.0
                        rootVC.view.layoutIfNeeded()
                        cardView.layoutIfNeeded()
                    }
                    CATransaction.flush()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.018) {
                        runPortraitSpringToCorner(newSize, false)
                    }
                    return
                }

                // Если iOS всё же анимирует поворот сцены (~0.25с): держим чёрную завесу 100% непрозрачной,
                // компенсируем поворот контр-ротацией с мягким начальным «отрывом» карточки (0мс отклика),
                // и сразу по завершении поворота плавно запускаем 120Hz пружину в угол над уже стабильным портретным UI.
                let liftTransform = CGAffineTransform(rotationAngle: counterAngle).scaledBy(x: 0.94, y: 0.94)
                coordinator.animate(alongsideTransition: { _ in
                    backdropView.center = portraitCenter
                    backdropView.alpha = 1.0
                    cardView.bounds = CGRect(origin: .zero, size: startRect.size)
                    cardView.center = portraitCenter
                    cardView.transform = liftTransform
                    cardView.setCornerRadius(14)
                    cardView.layoutIfNeeded()
                }, completion: { _ in
                    DispatchQueue.main.async {
                        runPortraitSpringToCorner(newSize, true)
                    }
                })
            }

            // 2. Портал уже на экране с живым видео на чёрном фоне:
            //    сначала мгновенно (animated: false, 0мс) закрываем модал плеера, затем сразу переводим сцену в портрет!
            onPortalVisible { [weak self] in
                guard let self else { return }
                AppDelegate.lockToPortrait(animated: false)

                // Страховка, если устройство уже было в портрете или viewWillTransition не пришёл
                let fallbackDelayMs: Int = isCurrentlyLandscape ? 260 : 0
                self.transitionFallbackTask = Task { @MainActor [weak self, weak rootVC, weak backdropView, weak cardView] in
                    if fallbackDelayMs > 0 {
                        try? await Task.sleep(for: .milliseconds(fallbackDelayMs))
                    }
                    guard !Task.isCancelled, !flags.didHandleRotation, !flags.didStartSpring,
                          let self, let rootVC, let backdropView, let cardView else { return }

                    let liveBounds = scene.coordinateSpace.bounds
                    let effectivePortrait = CGSize(
                        width: min(liveBounds.width, liveBounds.height),
                        height: max(liveBounds.width, liveBounds.height)
                    )
                    if liveBounds.height > liveBounds.width {
                        let center = CGPoint(x: effectivePortrait.width / 2, y: effectivePortrait.height / 2)
                        UIView.performWithoutAnimation {
                            rootVC.view.frame = CGRect(origin: .zero, size: effectivePortrait)
                            backdropView.center = center
                            if counterAngle != 0 {
                                cardView.transform = .identity
                                cardView.bounds = CGRect(origin: .zero, size: startRect.size)
                                cardView.center = center
                                cardView.transform = CGAffineTransform(rotationAngle: counterAngle)
                                rootVC.view.layoutIfNeeded()
                                cardView.layoutIfNeeded()
                            }
                        }
                        CATransaction.flush()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.018) {
                        runPortraitSpringToCorner(portraitSize, false)
                    }
                }
            }
        }
    }

    /// Бесшовное разворачивание: Мини-плеер (портрет) → Fullscreen (landscape).
    /// Сначала 120Hz пружина разворачивает и поворачивает карточку на +90° над неподвижным портретным приложением,
    /// затем под непрозрачным чёрным фоном сцена тихо переключается в landscape с контр-ротацией (0 рывков) и
    /// мгновенно (`animated: false`) передаёт управление `PlayerHostingController`.
    func morphFromMiniToFullscreen(
        player: AVPlayer?,
        fromRect: CGRect,
        fromCornerRadius: CGFloat,
        onPortalVisible: @escaping @MainActor () -> Void,
        onReadyForFullscreenCover: @escaping @MainActor () -> Void
    ) {
        cancelImmediately()

        guard let scene = activeWindowScene() else {
            onPortalVisible()
            AppDelegate.lockToLandscape()
            onReadyForFullscreenCover()
            return
        }

        let currentBounds = scene.coordinateSpace.bounds
        let portraitSize = CGSize(
            width: min(currentBounds.width, currentBounds.height),
            height: max(currentBounds.width, currentBounds.height)
        )
        let landscapeSize = CGSize(
            width: max(currentBounds.width, currentBounds.height),
            height: min(currentBounds.width, currentBounds.height)
        )
        let presentationSize = player?.currentItem?.presentationSize ?? .zero
        let portraitInsets = resolvedPortraitSafeArea(in: scene, currentBounds: currentBounds)
        let landscapeHorizontalInset: CGFloat = portraitInsets.top >= 44 ? portraitInsets.top : 0
        let targetLandscapeRect = FloatingMiniPlayerGeometry.videoFrame(
            in: landscapeSize,
            safeAreaInsets: UIEdgeInsets(top: 0, left: landscapeHorizontalInset, bottom: 0, right: landscapeHorizontalInset),
            presentationSize: presentationSize,
            isZoomedToFill: false
        )

        mountPortalWindow(
            in: scene,
            bounds: currentBounds,
            player: player,
            initialRect: fromRect,
            initialCornerRadius: fromCornerRadius,
            initialBackdropAlpha: 0.0,
            initialShadowAlpha: 0.0,
            hideStatusBar: false
        ) { [weak self] rootVC, backdropView, cardView in
            guard let self else { return }

            onPortalVisible()
            UIView.performWithoutAnimation {
                cardView.shadowView.alpha = 1.0
            }

            let presentFullscreenCover: @MainActor () -> Void = { [weak self] in
                onReadyForFullscreenCover()
                self?.handoffFailsafeTask?.cancel()
                self?.handoffFailsafeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled else { return }
                    self?.cancelImmediately()
                }
            }

            let portraitCenter = CGPoint(x: portraitSize.width / 2, y: portraitSize.height / 2)
            let isAlreadyLandscape = currentBounds.width > currentBounds.height

            let startLandscapeHandoff: @MainActor () -> Void = { [weak self, weak rootVC, weak backdropView, weak cardView] in
                guard let self, let rootVC, let backdropView, let cardView else { return }

                UIView.animate(withDuration: 0.20) {
                    rootVC.hideStatusBar = true
                    rootVC.setNeedsStatusBarAppearanceUpdate()
                }

                if isAlreadyLandscape || scene.interfaceOrientation.isLandscape {
                    presentFullscreenCover()
                    return
                }

                let flags = MorphTransitionFlags()
                rootVC.onWillTransition = { [weak self, weak rootVC, weak backdropView, weak cardView] newSize, coordinator in
                    guard !flags.didHandleRotation,
                          let self,
                          let rootVC,
                          let backdropView,
                          let cardView,
                          newSize.width > newSize.height else { return }

                    flags.didHandleRotation = true
                    self.transitionFallbackTask?.cancel()
                    self.transitionFallbackTask = nil
                    rootVC.onWillTransition = nil

                    let newCenter = CGPoint(x: newSize.width / 2, y: newSize.height / 2)
                    let liveSafe = UIEdgeInsets(top: 0, left: landscapeHorizontalInset, bottom: 0, right: landscapeHorizontalInset)
                    let finalLandscapeRect = FloatingMiniPlayerGeometry.videoFrame(
                        in: newSize,
                        safeAreaInsets: liveSafe,
                        presentationSize: presentationSize,
                        isZoomedToFill: false
                    )

                    if !coordinator.isAnimated {
                        UIView.performWithoutAnimation {
                            rootVC.view.frame = CGRect(origin: .zero, size: newSize)
                            backdropView.center = newCenter
                            cardView.transform = .identity
                            cardView.bounds = CGRect(origin: .zero, size: finalLandscapeRect.size)
                            cardView.center = CGPoint(x: finalLandscapeRect.midX, y: finalLandscapeRect.midY)
                            rootVC.view.layoutIfNeeded()
                            cardView.layoutIfNeeded()
                        }
                        CATransaction.flush()
                        DispatchQueue.main.async {
                            presentFullscreenCover()
                        }
                        return
                    }

                    // Синхронно раскручиваем +90° → 0° пока окно поворачивается 0° → +90°:
                    // видео на экране остаётся абсолютно неподвижным!
                    coordinator.animate(alongsideTransition: { _ in
                        backdropView.center = newCenter
                        cardView.transform = .identity
                        cardView.bounds = CGRect(origin: .zero, size: finalLandscapeRect.size)
                        cardView.center = CGPoint(x: finalLandscapeRect.midX, y: finalLandscapeRect.midY)
                        cardView.layoutIfNeeded()
                    }, completion: { _ in
                        Task { @MainActor in
                            presentFullscreenCover()
                        }
                    })
                }

                AppDelegate.lockToLandscape(animated: false)

                self.transitionFallbackTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(320))
                    guard !Task.isCancelled, !flags.didHandleRotation else { return }
                    flags.didHandleRotation = true
                    presentFullscreenCover()
                }
            }

            // Этап 1: Чистая 120Hz пружина прямо в портретном окне (фоновое приложение остаётся идеально статичным!)
            let timing = UISpringTimingParameters(duration: 0.44, bounce: 0.08)
            let anim = UIViewPropertyAnimator(duration: 0, timingParameters: timing)
            anim.addAnimations {
                if isAlreadyLandscape {
                    cardView.transform = .identity
                    cardView.bounds = CGRect(origin: .zero, size: targetLandscapeRect.size)
                    cardView.center = CGPoint(x: targetLandscapeRect.midX, y: targetLandscapeRect.midY)
                } else {
                    cardView.transform = CGAffineTransform(rotationAngle: .pi / 2)
                    cardView.bounds = CGRect(origin: .zero, size: targetLandscapeRect.size)
                    cardView.center = portraitCenter
                }
                cardView.setCornerRadius(0)
                cardView.shadowView.alpha = 0.0
                backdropView.alpha = 1.0
                cardView.layoutIfNeeded()
            }
            anim.addCompletion { _ in
                Task { @MainActor in
                    startLandscapeHandoff()
                }
            }
            self.animator = anim
            anim.startAnimation()
        }
    }

    private func startMinimizeSpring(
        in scene: UIWindowScene,
        rootVC: MorphRootViewController,
        backdropView: UIView,
        cardView: MorphCardView,
        targetPortraitSize: CGSize,
        cornerRaw: String,
        storedWidth: Double,
        lifted: Bool,
        onFinished: @escaping @MainActor () -> Void
    ) {
        let effectivePortrait = CGSize(
            width: min(targetPortraitSize.width, targetPortraitSize.height),
            height: max(targetPortraitSize.width, targetPortraitSize.height)
        )
        let insets = resolvedPortraitSafeArea(
            in: scene,
            currentBounds: CGRect(origin: .zero, size: effectivePortrait)
        )
        let target = FloatingMiniPlayerGeometry.restingFrame(
            containerSize: effectivePortrait,
            safeTop: insets.top,
            safeBottom: insets.bottom,
            cornerRaw: cornerRaw,
            storedWidth: storedWidth
        )

        UIView.animate(withDuration: 0.28) {
            rootVC.hideStatusBar = false
            rootVC.setNeedsStatusBarAppearanceUpdate()
        }

        let timing = UISpringTimingParameters(duration: lifted ? 0.42 : 0.48, bounce: 0.10)
        let cardAnim = UIViewPropertyAnimator(duration: 0, timingParameters: timing)
        cardAnim.addAnimations {
            cardView.transform = .identity
            cardView.bounds = CGRect(origin: .zero, size: target.frame.size)
            cardView.center = CGPoint(x: target.frame.midX, y: target.frame.midY)
            cardView.setCornerRadius(target.cornerRadius)
            cardView.shadowView.alpha = 1.0
            cardView.layoutIfNeeded()
        }
        cardAnim.addCompletion { _ in
            Task { @MainActor in
                onFinished()
            }
        }

        // Чёрный фон мягко растворяется чуть быстрее посадки карточки (как в системном PiP),
        // сразу открывая идеально неподвижный портретный интерфейс приложения.
        let fadeAnim = UIViewPropertyAnimator(duration: lifted ? 0.28 : 0.34, curve: .easeOut) {
            backdropView.alpha = 0.0
        }

        self.animator = cardAnim
        self.backdropAnimator = fadeAnim
        cardAnim.startAnimation()
        fadeAnim.startAnimation()
    }

    func finishExpandPortal() {
        cancelImmediately()
    }

    func cancelImmediately() {
        fallbackTask?.cancel()
        fallbackTask = nil
        transitionFallbackTask?.cancel()
        transitionFallbackTask = nil
        handoffFailsafeTask?.cancel()
        handoffFailsafeTask = nil
        readyObservation?.invalidate()
        readyObservation = nil
        morphRootVC?.onWillTransition = nil
        morphRootVC = nil
        animator?.stopAnimation(true)
        animator = nil
        backdropAnimator?.stopAnimation(true)
        backdropAnimator = nil
        if let win = morphWindow {
            win.isHidden = true
            win.rootViewController = nil
            morphWindow = nil
        }
    }

    // MARK: Внутренний монтаж портала с ожиданием 1-го готового видеокадра

    private func mountPortalWindow(
        in scene: UIWindowScene,
        bounds: CGRect,
        player: AVPlayer?,
        initialRect: CGRect,
        initialCornerRadius: CGFloat,
        initialBackdropAlpha: CGFloat,
        initialShadowAlpha: CGFloat,
        hideStatusBar: Bool,
        onReadyToAnimate: @escaping @MainActor (MorphRootViewController, UIView, MorphCardView) -> Void
    ) {
        let rootVC = MorphRootViewController()
        rootVC.hideStatusBar = hideStatusBar
        let rootView = rootVC.view!
        rootView.frame = bounds

        // Увеличенный квадратный чёрный фон гарантирует отсутствие просветов по углам даже в пике 45° поворота
        let coverSide = max(bounds.width, bounds.height) * 2.0
        let backdropView = UIView(frame: CGRect(x: 0, y: 0, width: coverSide, height: coverSide))
        backdropView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        backdropView.backgroundColor = .black
        backdropView.alpha = initialBackdropAlpha
        rootView.addSubview(backdropView)

        let cardView = MorphCardView(frame: initialRect)
        cardView.setCornerRadius(initialCornerRadius)
        cardView.shadowView.alpha = initialShadowAlpha
        cardView.videoView.playerLayer.player = player
        rootView.addSubview(cardView)

        let win = UIWindow(windowScene: scene)
        win.frame = bounds
        win.windowLevel = UIWindow.Level.statusBar - 1
        win.backgroundColor = .clear
        win.isOpaque = false
        win.isUserInteractionEnabled = false
        win.rootViewController = rootVC
        // Показываем на 0.005, чтобы CoreAnimation гарантированно прорисовал 1-й кадр видеослоя до подмены
        win.alpha = 0.005
        win.isHidden = false
        self.morphWindow = win
        self.morphRootVC = rootVC

        var triggered = false
        let fireReady: @MainActor () -> Void = { [weak self] in
            guard !triggered, let self, self.morphWindow === win else { return }
            triggered = true
            self.fallbackTask?.cancel()
            self.fallbackTask = nil
            self.readyObservation?.invalidate()
            self.readyObservation = nil
            win.alpha = 1.0
            onReadyToAnimate(rootVC, backdropView, cardView)
        }

        if cardView.videoView.playerLayer.isReadyForDisplay {
            fireReady()
            return
        }

        readyObservation = cardView.videoView.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { layer, _ in
            if layer.isReadyForDisplay {
                Task { @MainActor in
                    fireReady()
                }
            }
        }

        fallbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(25))
            fireReady()
        }
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private func resolvedPortraitSafeArea(in scene: UIWindowScene, currentBounds: CGRect) -> UIEdgeInsets {
        if currentBounds.height > currentBounds.width {
            let live = primarySafeAreaInsets(in: scene)
            if live.top > 0 || live.bottom > 0 {
                return live
            }
        }
        return FloatingMiniPlayerGeometry.lastKnownPortraitSafeArea
    }

    private func primarySafeAreaInsets(in scene: UIWindowScene) -> UIEdgeInsets {
        let keyWin = scene.windows.first(where: { $0.isKeyWindow && $0 !== morphWindow && !$0.isHidden })
            ?? scene.windows.first(where: { $0 !== morphWindow && !$0.isHidden })
        return keyWin?.safeAreaInsets ?? FloatingMiniPlayerGeometry.lastKnownPortraitSafeArea
    }
}
