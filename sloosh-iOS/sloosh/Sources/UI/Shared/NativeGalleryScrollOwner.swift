import SwiftUI
import UIKit

/// Routes native bar effects to the vertical page and measures missing top clearance.
/// Padding is applied in SwiftUI AFTER the reference anchor, not as an inset/offset
/// override. No bar appearance, gesture or blur filter is changed here.
struct NativeGalleryScrollOwner: UIViewRepresentable {
    let isActive: Bool
    @Binding var topClearance: CGFloat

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
        let binding = $topClearance
        context.coordinator.onTopClearanceChange = { binding.wrappedValue = $0 }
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
        var onTopClearanceChange: (CGFloat) -> Void = { _ in }
        private weak var scrollView: UIScrollView?
        private weak var owner: UIViewController?
        private var lastClearance: CGFloat?
        private var pendingClearance: CGFloat?
        private var measurementGeneration = 0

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
            }
            enclosingScroll.scrollsToTop = isActive && anchor.window != nil
            guard let window = anchor.window else {
                releaseBarEdges()
                invalidateMeasurements()
                return
            }

            var responder: UIResponder? = anchor
            while let current = responder, !(current is UIViewController) {
                responder = current.next
            }
            guard var controller = responder as? UIViewController else { return }
            // Resolve THIS navigation entry, never register against the current
            // top entry (which may be Details during an interactive push/pop).
            while let parent = controller.parent,
                  !(parent is UINavigationController), !(parent is UITabBarController) {
                controller = parent
            }
            guard controller.parent is UINavigationController,
                  let navigation = controller.navigationController else { return }

            // Measure inactive pages too: they need clearance BEFORE a swipe arrives.
            // Use model-layout coordinates, not animated presentation-layer frames,
            // and do not sample a different navigation entry's bar.
            if navigation.topViewController === controller, !navigation.isNavigationBarHidden {
                let barBottom = navigation.navigationBar.convert(navigation.navigationBar.bounds, to: window).maxY
                let anchorY = anchor.convert(anchor.bounds, to: window).minY
                reportClearance(GalleryTopClearance.required(
                    navigationBarBottom: barBottom,
                    anchorMinY: anchorY,
                    contentOffsetY: enclosingScroll.contentOffset.y,
                    adjustedTopInset: enclosingScroll.adjustedContentInset.top
                ))
            }

            guard isActive else {
                releaseBarEdges()
                return
            }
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

        private func reportClearance(_ value: CGFloat) {
            if let previous = pendingClearance ?? lastClearance, abs(previous - value) < 0.5 { return }
            pendingClearance = value
            let generation = measurementGeneration
            // Publish outside updateUIView/layout. Coalesce measurements; this is
            // not a timed blur handover and never changes the page's scroll offset.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.measurementGeneration == generation,
                      let latest = self.pendingClearance else { return }
                self.pendingClearance = nil
                self.lastClearance = latest
                self.onTopClearanceChange(latest)
            }
        }

        private func invalidateMeasurements() {
            measurementGeneration += 1
            pendingClearance = nil
            lastClearance = nil
        }

        func releaseOwnership() {
            scrollView?.scrollsToTop = false
            releaseBarEdges()
            invalidateMeasurements()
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
