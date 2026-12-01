import SwiftUI
import UIKit

/// Explicitly tells UIKit which VERTICAL scroll view drives the native bar effects.
/// Without this registration a nested horizontal pager can be picked by UIKit's
/// heuristic instead. This uses UIViewController's public content-scroll-view API;
/// it does not change bar appearances, backgrounds, gestures, offsets or filters.
/// Each nested vertical root explicitly opts into UIKit safe-area inset adjustment.
struct NativeGalleryScrollOwner: UIViewRepresentable {
    let isActive: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.onResolve = { [weak coordinator = context.coordinator] anchor in
            coordinator?.resolve(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.resolve(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        uiView.onResolve = nil
        coordinator.releaseOwnership()
    }

    final class AnchorView: UIView {
        var onResolve: ((AnchorView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onResolve?(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onResolve?(self)
        }
    }

    final class Coordinator {
        var isActive = false
        private weak var scrollView: UIScrollView?
        private weak var owner: UIViewController?
        private var originalInsetAdjustment: UIScrollView.ContentInsetAdjustmentBehavior?

        func resolve(from anchor: UIView) {
            var ancestor = anchor.superview
            var enclosingScroll: UIScrollView?
            while let view = ancestor {
                if let candidate = view as? UIScrollView {
                    enclosingScroll = candidate
                    break
                }
                ancestor = view.superview
            }
            guard let enclosingScroll else { return }
            if scrollView !== enclosingScroll {
                releaseOwnership()
                scrollView = enclosingScroll
                originalInsetAdjustment = enclosingScroll.contentInsetAdjustmentBehavior
            }
            // `.automatic` can skip a vertical scroll view nested in a horizontal
            // pager. Opt EVERY page in, including offscreen/short pages, so its first
            // row starts below the bars before it becomes the active edge owner.
            // UIKit computes the actual insets; do not add a guessed toolbar height
            // or move contentOffset when switching categories.
            if enclosingScroll.contentInsetAdjustmentBehavior != .always {
                enclosingScroll.contentInsetAdjustmentBehavior = .always
            }
            enclosingScroll.scrollsToTop = isActive && anchor.window != nil
            guard isActive, anchor.window != nil else {
                releaseBarEdges()
                return
            }

            var responder: UIResponder? = anchor
            while let current = responder, !(current is UIViewController) {
                responder = current.next
            }
            guard var controller = responder as? UIViewController else { return }
            // Register the content controller of THIS navigation entry, never the
            // navigation controller's current top entry (which may be Details).
            while let parent = controller.parent,
                  !(parent is UINavigationController), !(parent is UITabBarController) {
                controller = parent
            }
            guard controller.parent is UINavigationController else { return }
            if owner !== controller {
                releaseBarEdges()
                owner = controller
            }
            if controller.contentScrollView(for: .top) !== enclosingScroll {
                controller.setContentScrollView(enclosingScroll, for: .top)
            }
            if controller.contentScrollView(for: .bottom) !== enclosingScroll {
                controller.setContentScrollView(enclosingScroll, for: .bottom)
            }
        }

        func releaseOwnership() {
            scrollView?.scrollsToTop = false
            releaseBarEdges()
            if let scrollView, let originalInsetAdjustment,
               scrollView.contentInsetAdjustmentBehavior == .always {
                scrollView.contentInsetAdjustmentBehavior = originalInsetAdjustment
            }
            originalInsetAdjustment = nil
            scrollView = nil
        }

        private func releaseBarEdges() {
            // A neighboring page may already have registered. Never clear its owner.
            if let owner, let scrollView {
                if owner.contentScrollView(for: .top) === scrollView {
                    owner.setContentScrollView(nil, for: .top)
                }
                if owner.contentScrollView(for: .bottom) === scrollView {
                    owner.setContentScrollView(nil, for: .bottom)
                }
            }
            owner = nil
        }
    }
}
