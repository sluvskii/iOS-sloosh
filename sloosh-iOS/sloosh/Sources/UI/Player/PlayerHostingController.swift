import SwiftUI
import UIKit

// MARK: - UIHostingController, который принудительно держит landscape
// и при закрытии/сворачивании возвращает портрет без конфликта с переходом модального окна.

final class PlayerHostingController<Content: View>: UIHostingController<Content> {

    var onDismissed: (() -> Void)?
    var isDismissingOrMinimizing: Bool = false
    var startsFromMiniPlayer: Bool = false
    private var hasAppearedFromMiniPlayer: Bool = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        isDismissingOrMinimizing ? .portrait : .landscape
    }

    private var isLeavingHierarchy: Bool {
        isDismissingOrMinimizing
            || isBeingDismissed
            || isMovingFromParent
            || (parent?.isBeingDismissed ?? false)
            || (parent?.isMovingFromParent ?? false)
            || (navigationController?.isBeingDismissed ?? false)
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        .landscapeRight
    }

    override var shouldAutorotate: Bool { true }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override init(rootView: Content) {
        super.init(rootView: rootView)
        overrideUserInterfaceStyle = .dark
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        overrideUserInterfaceStyle = .dark
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black
        view.tintColor = .white
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isDismissingOrMinimizing = false
        overrideUserInterfaceStyle = .dark
        view.tintColor = .white
        AppDelegate.lockToLandscape()
    }

    /// Мгновенно (0мс, без UIKit slide-down анимации) закрывает верхний модал под непрозрачным порталом морфа,
    /// чтобы `UIWindowScene.requestGeometryUpdate` не отклонялся из-за активного модального перехода.
    func dismissTopModalWithoutAnimation(completion: @escaping @MainActor () -> Void) {
        isDismissingOrMinimizing = true
        var topModal: UIViewController = self
        while let parentVC = topModal.parent, topModal.presentingViewController == nil {
            topModal = parentVC
        }
        topModal.view.isHidden = true
        guard let presenter = topModal.presentingViewController else {
            completion()
            return
        }
        UIView.performWithoutAnimation {
            presenter.dismiss(animated: false) {
                Task { @MainActor in
                    completion()
                }
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if startsFromMiniPlayer && !hasAppearedFromMiniPlayer {
            hasAppearedFromMiniPlayer = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                PlayerMiniSessionManager.shared.finishExpandHandoff()
                if self?.isDismissingOrMinimizing != true {
                    AppDelegate.lockToLandscape()
                }
            }
        } else if !isDismissingOrMinimizing {
            AppDelegate.lockToLandscape()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isLeavingHierarchy {
            isDismissingOrMinimizing = true
            if !MiniPlayerMorphCoordinator.shared.isMorphing {
                AppDelegate.lockToPortrait()
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isLeavingHierarchy {
            isDismissingOrMinimizing = true
            if !MiniPlayerMorphCoordinator.shared.isMorphing {
                AppDelegate.lockToPortrait()
            }
            onDismissed?()
        }
    }
}
