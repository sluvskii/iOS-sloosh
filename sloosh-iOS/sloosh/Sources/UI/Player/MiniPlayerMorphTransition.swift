import SwiftUI
import UIKit
import AVFoundation

// MARK: - Единая геометрия мини-плеера (используется и в SwiftUI-карточке, и в морф-портале)

enum FloatingMiniPlayerGeometry {
    static let horizontalInset: CGFloat = 12
    static let minCardWidth: CGFloat = 164
    static let defaultWidth: Double = 228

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

    /// Портретный прямоугольник видео внутри полноэкранного плеера (до или после переворота).
    static func portraitVideoFrame(
        in boundsSize: CGSize,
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
        let w = boundsSize.width
        let h = min(boundsSize.height, (w / aspect).rounded())
        return CGRect(
            x: 0,
            y: ((boundsSize.height - h) / 2).rounded(),
            width: w,
            height: h
        )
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

private final class PortraitMorphRootViewController: UIViewController {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isOpaque = false
        overrideUserInterfaceStyle = .dark
    }
}

/// Управляет единым живым `AVPlayerLayer` поверх окон во время переходов Полный экран ↔ Мини-плеер,
/// физически перетягивая фильм из центра в угол (и обратно) без дублирования и вспышек.
@MainActor
final class MiniPlayerMorphCoordinator {
    static let shared = MiniPlayerMorphCoordinator()

    private var morphWindow: UIWindow?
    private var readyObservation: NSKeyValueObservation?
    private var fallbackTask: Task<Void, Never>?
    private var animator: UIViewPropertyAnimator?

    private init() {}

    var isMorphing: Bool {
        morphWindow != nil
    }

    /// Перетекание из уже повёрнутого в портрет полноэкранного плеера в угол мини-плеера.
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
            onCompleted()
            return
        }

        let bounds = portraitBounds(for: scene)
        let insets = primarySafeAreaInsets(in: scene)
        let presentationSize = player?.currentItem?.presentationSize ?? .zero
        let startRect = FloatingMiniPlayerGeometry.portraitVideoFrame(
            in: bounds.size,
            presentationSize: presentationSize,
            isZoomedToFill: isZoomedToFill
        )
        let target = FloatingMiniPlayerGeometry.restingFrame(
            containerSize: bounds.size,
            safeTop: insets.top,
            safeBottom: insets.bottom,
            cornerRaw: cornerRaw,
            storedWidth: storedWidth
        )

        mountPortalWindow(
            in: scene,
            bounds: bounds,
            player: player,
            initialRect: startRect,
            initialCornerRadius: 0,
            initialBackdropAlpha: 1.0,
            initialShadowAlpha: 0.0
        ) { [weak self] backdropView, shadowView, videoView in
            onPortalVisible()

            let anim = UIViewPropertyAnimator(duration: 0.42, dampingRatio: 0.88) {
                shadowView.frame = target.frame
                shadowView.layer.cornerRadius = target.cornerRadius
                shadowView.alpha = 1.0
                videoView.frame = target.frame
                videoView.layer.cornerRadius = target.cornerRadius
                backdropView.alpha = 0.0
            }
            anim.addCompletion { _ in
                Task { @MainActor [weak self] in
                    onCompleted()
                    // Даём SwiftUI 1–2 кадра для подхвата мини-плеера под окном морфинга (0 мигания)
                    try? await Task.sleep(for: .milliseconds(32))
                    self?.cancelImmediately()
                }
            }
            self?.animator = anim
            anim.startAnimation()
        }
    }

    /// Перетекание из мини-плеера в центр экрана перед разворотом в альбомный режим.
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
            onReadyForFullscreenCover()
            return
        }

        let bounds = portraitBounds(for: scene)
        let presentationSize = player?.currentItem?.presentationSize ?? .zero
        let targetRect = FloatingMiniPlayerGeometry.portraitVideoFrame(
            in: bounds.size,
            presentationSize: presentationSize,
            isZoomedToFill: false
        )

        mountPortalWindow(
            in: scene,
            bounds: bounds,
            player: player,
            initialRect: fromRect,
            initialCornerRadius: fromCornerRadius,
            initialBackdropAlpha: 0.0,
            initialShadowAlpha: 1.0
        ) { [weak self] backdropView, shadowView, videoView in
            onPortalVisible()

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
                    onReadyForFullscreenCover()
                }
            }
            self?.animator = anim
            anim.startAnimation()
        }
    }

    func finishExpandPortal() {
        cancelImmediately()
    }

    func cancelImmediately() {
        fallbackTask?.cancel()
        fallbackTask = nil
        readyObservation?.invalidate()
        readyObservation = nil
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
        onReadyToAnimate: @escaping @MainActor (UIView, UIView, MorphVideoView) -> Void
    ) {
        let rootVC = PortraitMorphRootViewController()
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

        var triggered = false
        let fireReady: @MainActor () -> Void = { [weak self] in
            guard !triggered, let self, self.morphWindow === win else { return }
            triggered = true
            self.fallbackTask?.cancel()
            self.fallbackTask = nil
            self.readyObservation?.invalidate()
            self.readyObservation = nil
            win.alpha = 1.0
            onReadyToAnimate(backdropView, shadowView, videoView)
        }

        readyObservation = videoView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            if layer.isReadyForDisplay {
                Task { @MainActor in
                    fireReady()
                }
            }
        }

        fallbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(75))
            fireReady()
        }
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private func portraitBounds(for scene: UIWindowScene) -> CGRect {
        let raw = scene.coordinateSpace.bounds
        let w = min(raw.width, raw.height)
        let h = max(raw.width, raw.height)
        return CGRect(x: 0, y: 0, width: w, height: h)
    }

    private func primarySafeAreaInsets(in scene: UIWindowScene) -> UIEdgeInsets {
        let keyWin = scene.windows.first(where: { $0.isKeyWindow && $0 !== morphWindow })
            ?? scene.windows.first(where: { $0 !== morphWindow })
        return keyWin?.safeAreaInsets ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
    }
}
