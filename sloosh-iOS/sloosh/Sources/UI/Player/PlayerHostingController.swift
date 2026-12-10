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
        if isDismissingOrMinimizing {
            return .portrait
        }
        if startsFromMiniPlayer && !hasAppearedFromMiniPlayer {
            return .portrait
        }
        return .landscape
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
        startsFromMiniPlayer ? .portrait : .landscapeRight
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
        if !startsFromMiniPlayer {
            AppDelegate.lockToLandscape()
        }
    }

    func hideTopModalForMorph() {
        var current: UIViewController = self
        while let parentVC = current.parent, current.presentingViewController == nil {
            current = parentVC
        }
        if current.presentingViewController != nil {
            current.view.isHidden = true
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if startsFromMiniPlayer && !hasAppearedFromMiniPlayer {
            hasAppearedFromMiniPlayer = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                PlayerMiniSessionManager.shared.finishExpandHandoff()
                AppDelegate.lockToLandscape()
            }
        } else if !isDismissingOrMinimizing {
            AppDelegate.lockToLandscape()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isLeavingHierarchy {
            isDismissingOrMinimizing = true
            AppDelegate.lockToPortrait()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isLeavingHierarchy {
            isDismissingOrMinimizing = true
            AppDelegate.lockToPortrait()
            onDismissed?()
        }
    }
}
