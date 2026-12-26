#if os(iOS)
import SwiftUI
import UIKit

/// Observes the scroll view's existing pan recognizer without adding a competing gesture.
struct PlaylistSearchScrollGesture: UIViewRepresentable {
    let isSearchActive: Bool
    let onPullDown: () -> Void
    let onScrollUp: () -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.isSearchActive = isSearchActive
        view.onPullDown = onPullDown
        view.onScrollUp = onScrollUp
    }

    static func dismantleUIView(_ view: ObserverView, coordinator: Void) {
        view.stopObserving()
    }

    final class ObserverView: UIView {
        var isSearchActive = false
        var onPullDown: (() -> Void)?
        var onScrollUp: (() -> Void)?
        private weak var scrollView: UIScrollView?
        private var startedAtTop = false
        private var searchWasActive = false
        private var didTrigger = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stopObserving()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) {
                ancestor = view.superview
            }
            guard let scrollView = ancestor as? UIScrollView else {
                assertionFailure("PlaylistSearchScrollGesture must be placed inside a ScrollView")
                return
            }
            self.scrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(panChanged(_:)))
        }

        func stopObserving() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(panChanged(_:)))
            scrollView = nil
            startedAtTop = false
            didTrigger = false
        }

        @objc private func panChanged(_ pan: UIPanGestureRecognizer) {
            guard let scrollView else { return }
            let atTop = scrollView.contentOffset.y + scrollView.adjustedContentInset.top <= 1
            switch pan.state {
            case .began:
                startedAtTop = atTop
                searchWasActive = isSearchActive
                didTrigger = false
            case .changed:
                guard !didTrigger else { return }
                let translation = pan.translation(in: scrollView)
                guard abs(translation.y) > abs(translation.x) else { return }
                if searchWasActive, translation.y < -20 {
                    didTrigger = true
                    onScrollUp?()
                }
            case .ended:
                let translation = pan.translation(in: scrollView)
                // Let the scroll view finish releasing the pan before changing layout or focus.
                if !didTrigger, !searchWasActive, startedAtTop, atTop,
                   translation.y > 36, abs(translation.y) > abs(translation.x) {
                    didTrigger = true
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.window != nil, !self.isSearchActive,
                              let scrollView = self.scrollView, !scrollView.isDragging else { return }
                        // End the overscroll before the header-to-search animation moves the list.
                        scrollView.setContentOffset(
                            CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top),
                            animated: false
                        )
                        self.onPullDown?()
                    }
                }
            default:
                break
            }
        }
    }
}

extension View {
    @ViewBuilder
    func playlistEdgeBackOnIOS16() -> some View {
        if #available(iOS 17, *) {
            self
        } else if #available(iOS 16, *) {
            background(PlaylistEdgeBackFallback().frame(width: 0, height: 0))
        } else {
            self
        }
    }
}

/// 仅在系统返回手势未识别时接手。不替换导航栈共享的 delegate，也不覆盖列表触摸区。
private struct PlaylistEdgeBackFallback: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.back = { dismiss() }
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.back = { dismiss() }
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.detach()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var back: (() -> Void)?
        private weak var owner: UIViewController?
        private var edge: UIScreenEdgePanGestureRecognizer?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            detach()
            guard let nav = navigationController, nav.viewControllers.count > 1,
                  let page = nav.topViewController, view.isDescendant(of: page.view) else { return }
            let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swiped(_:)))
            pan.edges = .left
            pan.delegate = self
            pan.cancelsTouchesInView = false
            page.view.addGestureRecognizer(pan)
            if let native = nav.interactivePopGestureRecognizer {
                pan.require(toFail: native)
            }
            owner = page
            edge = pan
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            detach()
        }

        func detach() {
            if let edge { edge.view?.removeGestureRecognizer(edge) }
            edge = nil
            owner = nil
        }

        private var canReturn: Bool {
            guard let owner, let nav = navigationController else { return false }
            return nav.topViewController === owner && nav.viewControllers.count > 1
                && nav.transitionCoordinator == nil && nav.presentedViewController == nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard canReturn, let edge else { return false }
            let velocity = edge.velocity(in: edge.view)
            return velocity.x > abs(velocity.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView && other is UIPanGestureRecognizer
        }

        @objc private func swiped(_ pan: UIScreenEdgePanGestureRecognizer) {
            guard pan.state == .ended, canReturn else { return }
            let delta = pan.translation(in: pan.view)
            guard delta.x > 44, delta.x > abs(delta.y) * 1.4 else { return }
            back?()
        }
    }
}
#endif
