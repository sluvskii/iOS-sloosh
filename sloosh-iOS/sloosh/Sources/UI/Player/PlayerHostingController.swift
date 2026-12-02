import SwiftUI
import UIKit

// MARK: - UIHostingController, который принудительно держит landscape
// и при закрытии возвращает портрет через AppDelegate.orientationLock.

final class PlayerHostingController<Content: View>: UIHostingController<Content> {

    var onDismissed: (() -> Void)?
    var isDismissingOrMinimizing: Bool = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        (isDismissingOrMinimizing || AppDelegate.orientationLock == .portrait) ? .portrait : .landscape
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

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        prepareCrossDissolvePresentation()
    }

    func prepareCrossDissolvePresentation() {
        var current: UIViewController = self
        while let parentVC = current.parent, current.presentingViewController == nil {
            current = parentVC
        }
        current.modalTransitionStyle = .crossDissolve
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isDismissingOrMinimizing = false
        overrideUserInterfaceStyle = .dark
        view.tintColor = .white
        prepareCrossDissolvePresentation()
        AppDelegate.lockToLandscape()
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
