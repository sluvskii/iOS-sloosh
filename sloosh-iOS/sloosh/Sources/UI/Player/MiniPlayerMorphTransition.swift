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

// MARK: - Живой AVPlayerLayer-слой как backing layer UIView (100% синхронный 120Hz морфинг без рассинхрона sublayer)

private final class MorphVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        guard let layer = layer as? AVPlayerLayer else {
            fatalError("MorphVideoView: expected AVPlayerLayer as backing layer")
        }
        return layer
    }
}

private final class MorphRootViewController: UIViewController {
    var hideStatusBar: Bool = true
    var onWillTransition: ((CGSize, UIViewControllerTransitionCoordinator) -> Void)?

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

/// Управляет единым живым `AVPlayerLayer` поверх окон во время переходов Полный экран ↔ Мини-плеер,
/// синхронизируя поворот экрана и морфинг в одно непрерывное движение без пауз, рывков и вспышек.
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

    private init() {}

    var isMorphing: Bool {
        morphWindow != nil
    }

    /// Единое бесшовное перетекание из полноэкранного (landscape) плеера прямо в угол портретного мини-плеера
    /// синхронно с поворотом экрана через `viewWillTransition(to:with:)`.
    func morphFromFullscreenToMini(
        player: AVPlayer?,
        isZoomedToFill: Bool,
        cornerRaw: String,
        storedWidth: Double,
        onPortalVisible: @escaping @MainActor () -> Void,
        onCompleted: @escaping @MainActor () -> Void
    ) {
        cancelImmediately()

        guard let scene = activeWindowScene() else {
            onPortalVisible()
            AppDelegate.lockToPortrait()
            onCompleted()
            return
        }

        let currentBounds = scene.coordinateSpace.bounds
        let currentInsets = primarySafeAreaInsets(in: scene)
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
        ) { [weak self] rootVC, backdropView, shadowView, videoView in
            guard let self else { return }

            var didStartMorph = false

            let finishMorph: @MainActor () -> Void = { [weak self] in
                onCompleted()
                Task { @MainActor [weak self] in
                    // Даём SwiftUI 2 кадра для подхвата живой карточки мини-плеера под окном морфинга (0 мигания)
                    try? await Task.sleep(for: .milliseconds(34))
                    self?.cancelImmediately()
                }
            }

            let computeTarget: @MainActor (CGSize) -> (frame: CGRect, cornerRadius: CGFloat) = { targetSize in
                let effectivePortrait = CGSize(
                    width: min(targetSize.width, targetSize.height),
                    height: max(targetSize.width, targetSize.height)
                )
                let insets = self.resolvedPortraitSafeArea(in: scene, currentBounds: CGRect(origin: .zero, size: effectivePortrait))
                return FloatingMiniPlayerGeometry.restingFrame(
                    containerSize: effectivePortrait,
                    safeTop: insets.top,
                    safeBottom: insets.bottom,
                    cornerRaw: cornerRaw,
                    storedWidth: storedWidth
                )
            }

            // Ловим системный поворот landscape → portrait и сжимаем видео прямо ВНУТРИ его анимации (1 непрерывное движение)
            rootVC.onWillTransition = { [weak self, weak rootVC, weak backdropView, weak shadowView, weak videoView] newSize, coordinator in
                guard !didStartMorph,
                      let self,
                      let rootVC,
                      let backdropView,
                      let shadowView,
                      let videoView,
                      newSize.height > newSize.width else { return }

                didStartMorph = true
                self.transitionFallbackTask?.cancel()
                self.transitionFallbackTask = nil
                rootVC.onWillTransition = nil

                let target = computeTarget(newSize)
                rootVC.hideStatusBar = false
                rootVC.setNeedsStatusBarAppearanceUpdate()

                coordinator.animate(alongsideTransition: { _ in
                    backdropView.frame = CGRect(origin: .zero, size: newSize)
                    backdropView.alpha = 0.0
                    shadowView.frame = target.frame
                    shadowView.layer.cornerRadius = target.cornerRadius
                    shadowView.alpha = 1.0
                    videoView.frame = target.frame
                    videoView.layer.cornerRadius = target.cornerRadius
                }, completion: { _ in
                    Task { @MainActor in
                        finishMorph()
                    }
                })
            }

            // Портал уже на экране с живым кадром и чёрным фоном: тихо убираем fullScreenCover под ним
            onPortalVisible()
            AppDelegate.lockToPortrait()

            // Если устройство уже было в портрете (или поворот не пришёл за 190мс) — плавный spring-перелёт без ожидания
            let fallbackDelayMs: Int = isCurrentlyLandscape ? 190 : 0
            self.transitionFallbackTask = Task { @MainActor [weak self, weak rootVC, weak backdropView, weak shadowView, weak videoView] in
                if fallbackDelayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(fallbackDelayMs))
                }
                guard !Task.isCancelled, !didStartMorph, let self,
                      let rootVC, let backdropView, let shadowView, let videoView else { return }

                didStartMorph = true
                rootVC.onWillTransition = nil
                rootVC.hideStatusBar = false
                rootVC.setNeedsStatusBarAppearanceUpdate()

                let target = FloatingMiniPlayerGeometry.restingFrame(
                    containerSize: portraitSize,
                    safeTop: portraitInsets.top,
                    safeBottom: portraitInsets.bottom,
                    cornerRaw: cornerRaw,
                    storedWidth: storedWidth
                )

                let anim = UIViewPropertyAnimator(duration: 0.42, dampingRatio: 0.88) {
                    shadowView.frame = target.frame
                    shadowView.layer.cornerRadius = target.cornerRadius
                    shadowView.alpha = 1.0
                    videoView.frame = target.frame
                    videoView.layer.cornerRadius = target.cornerRadius
                    backdropView.alpha = 0.0
                }
                anim.addCompletion { _ in
                    Task { @MainActor in
                        finishMorph()
                    }
                }
                self.animator = anim
                anim.startAnimation()
            }
        }
    }

    /// Единое бесшовное перетекание из мини-плеера (portrait) прямо в полноэкранный landscape
    /// синхронно с поворотом экрана, без двойного прыжка.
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
        let presentationSize = player?.currentItem?.presentationSize ?? .zero
        let portraitInsets = resolvedPortraitSafeArea(in: scene, currentBounds: currentBounds)
        let estimatedLandscapeHorizontalInset: CGFloat = portraitInsets.top >= 44 ? portraitInsets.top : 0
        let isCurrentlyPortrait = currentBounds.height > currentBounds.width

        mountPortalWindow(
            in: scene,
            bounds: currentBounds,
            player: player,
            initialRect: fromRect,
            initialCornerRadius: fromCornerRadius,
            initialBackdropAlpha: 0.0,
            initialShadowAlpha: 1.0,
            hideStatusBar: false
        ) { [weak self] rootVC, backdropView, shadowView, videoView in
            guard let self else { return }

            var didStartMorph = false

            let presentFullscreenCover: @MainActor () -> Void = { [weak self] in
                onReadyForFullscreenCover()
                // Страховка: если viewDidAppear не вызвал finishExpandPortal за 550мс, мягко убираем портал
                self?.handoffFailsafeTask?.cancel()
                self?.handoffFailsafeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled else { return }
                    self?.cancelImmediately()
                }
            }

            rootVC.onWillTransition = { [weak self, weak rootVC, weak backdropView, weak shadowView, weak videoView] newSize, coordinator in
                guard !didStartMorph,
                      let self,
                      let rootVC,
                      let backdropView,
                      let shadowView,
                      let videoView,
                      newSize.width > newSize.height else { return }

                didStartMorph = true
                self.transitionFallbackTask?.cancel()
                self.transitionFallbackTask = nil
                rootVC.onWillTransition = nil

                let landscapeSafe = UIEdgeInsets(
                    top: 0,
                    left: estimatedLandscapeHorizontalInset,
                    bottom: 0,
                    right: estimatedLandscapeHorizontalInset
                )
                let targetRect = FloatingMiniPlayerGeometry.videoFrame(
                    in: newSize,
                    safeAreaInsets: landscapeSafe,
                    presentationSize: presentationSize,
                    isZoomedToFill: false
                )

                rootVC.hideStatusBar = true
                rootVC.setNeedsStatusBarAppearanceUpdate()

                coordinator.animate(alongsideTransition: { _ in
                    backdropView.frame = CGRect(origin: .zero, size: newSize)
                    backdropView.alpha = 1.0
                    shadowView.frame = targetRect
                    shadowView.layer.cornerRadius = 0
                    shadowView.alpha = 0.0
                    videoView.frame = targetRect
                    videoView.layer.cornerRadius = 0
                }, completion: { _ in
                    Task { @MainActor in
                        presentFullscreenCover()
                    }
                })
            }

            onPortalVisible()
            AppDelegate.lockToLandscape()

            let fallbackDelayMs: Int = isCurrentlyPortrait ? 260 : 0
            self.transitionFallbackTask = Task { @MainActor [weak self, weak rootVC, weak backdropView, weak shadowView, weak videoView] in
                if fallbackDelayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(fallbackDelayMs))
                }
                guard !Task.isCancelled, !didStartMorph, let self,
                      let rootVC, let backdropView, let shadowView, let videoView else { return }

                didStartMorph = true
                rootVC.onWillTransition = nil
                rootVC.hideStatusBar = true
                rootVC.setNeedsStatusBarAppearanceUpdate()

                let liveBounds = scene.coordinateSpace.bounds
                let targetRect = FloatingMiniPlayerGeometry.videoFrame(
                    in: liveBounds.size,
                    safeAreaInsets: self.primarySafeAreaInsets(in: scene),
                    presentationSize: presentationSize,
                    isZoomedToFill: false
                )

                let anim = UIViewPropertyAnimator(duration: 0.36, dampingRatio: 0.90) {
                    shadowView.frame = targetRect
                    shadowView.layer.cornerRadius = 0
                    shadowView.alpha = 0.0
                    videoView.frame = targetRect
                    videoView.layer.cornerRadius = 0
                    backdropView.alpha = 1.0
                }
                anim.addCompletion { _ in
                    Task { @MainActor in
                        presentFullscreenCover()
                    }
                }
                self.animator = anim
                anim.startAnimation()
            }
        }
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
        onReadyToAnimate: @escaping @MainActor (MorphRootViewController, UIView, UIView, MorphVideoView) -> Void
    ) {
        let rootVC = MorphRootViewController()
        rootVC.hideStatusBar = hideStatusBar
        let rootView = rootVC.view!
        rootView.frame = bounds

        let backdropView = UIView(frame: bounds)
        backdropView.backgroundColor = .black
        backdropView.alpha = initialBackdropAlpha
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rootView.addSubview(backdropView)

        let shadowView = UIView(frame: initialRect)
        shadowView.backgroundColor = .black
        shadowView.layer.cornerCurve = .continuous
        shadowView.layer.cornerRadius = initialCornerRadius
        shadowView.layer.shadowColor = UIColor.black.cgColor
        shadowView.layer.shadowOpacity = 0.38
        shadowView.layer.shadowRadius = 14
        shadowView.layer.shadowOffset = CGSize(width: 0, height: 8)
        shadowView.alpha = initialShadowAlpha
        rootView.addSubview(shadowView)

        let videoView = MorphVideoView(frame: initialRect)
        videoView.backgroundColor = .black
        videoView.clipsToBounds = true
        videoView.layer.cornerCurve = .continuous
        videoView.layer.cornerRadius = initialCornerRadius
        videoView.playerLayer.videoGravity = .resizeAspectFill
        videoView.playerLayer.player = player
        rootView.addSubview(videoView)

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
            onReadyToAnimate(rootVC, backdropView, shadowView, videoView)
        }

        readyObservation = videoView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            if layer.isReadyForDisplay {
                Task { @MainActor in
                    fireReady()
                }
            }
        }

        fallbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(65))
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
