#if os(iOS)
import SwiftUI
import Perception
import UIKit

/// A turn asked for by a tap or the chapter's end, played with the curl.
struct NovelCurlRequest: Equatable {
    var id = 0
    var forward = true
}

/// The page layout turned with a curl, as in Books (仿真翻页, #1437/#1452): UIKit's own page curl over the same pages
/// the slide turn draws. A finger drags the corner; taps stay the reader's (sides turn, the middle shows the controls)
/// and come in as `request`, so UIKit's own tap-to-turn is off. UIKit requests nearby pages as needed; every host
/// completes layout and pending text drawing before it is returned for the curl snapshot.
struct NovelCurlPager: UIViewControllerRepresentable {
    let owner: ObjectIdentifier
    let place: NovelPlace
    let key: NovelPageKey
    let size: CGSize
    let request: NovelCurlRequest
    /// The place one screen on or back, nil at the book's ends or before the next chapter is fetched.
    let step: (NovelPlace, Bool) -> NovelPlace?
    let page: (NovelPlace) -> AnyView
    /// A turn finished on this place.
    let moved: (NovelPlace) -> Void
    /// A finger reached a chapter that isn't fetched yet.
    let blocked: (NovelPlace, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal)
        controller.isDoubleSided = false
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        for recognizer in controller.gestureRecognizers where recognizer is UITapGestureRecognizer { recognizer.isEnabled = false }
        controller.view.backgroundColor = .clear
        context.coordinator.parent = self
        context.coordinator.handled = request.id
        context.coordinator.owner = owner
        context.coordinator.key = key
        controller.setViewControllers([context.coordinator.host(place)], direction: .forward, animated: false)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard !coordinator.animating else { return }
        if coordinator.owner != owner || coordinator.key != key || coordinator.shown(controller) != place {
            // Another chapter opened, or the type changed: the page is set again where reading is.
            coordinator.owner = owner
            coordinator.key = key
            controller.setViewControllers([coordinator.host(place)], direction: .forward, animated: false)
        } else {
            // The page on screen keeps up with the reader (its controls hide the running head and the page count).
            for case let host as Host in controller.viewControllers ?? [] { host.rootView = AnyView(page(host.place).ignoresSafeArea()) }
        }
        if request.id != coordinator.handled {
            coordinator.handled = request.id
            guard let target = step(place, request.forward) else { return }
            coordinator.animating = true
            coordinator.turnOrigin = (owner, place, key)
            controller.setViewControllers([coordinator.host(target)], direction: request.forward ? .forward : .reverse, animated: true) { [weak coordinator, weak controller] completed in
                guard let coordinator, let controller else { return }
                coordinator.finish(controller, completed: completed)
            }
        }
    }

    /// One page, hosted for UIKit; it lays out edge to edge as the slide pages do.
    final class Host: UIHostingController<AnyView> {
        let place: NovelPlace
        init(place: NovelPlace, rootView: AnyView) {
            self.place = place
            super.init(rootView: AnyView(rootView.ignoresSafeArea()))
            if #available(iOS 16.4, *) { safeAreaRegions = [] }
            view.backgroundColor = .clear
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        /// A curl snapshots its destination before it appears. Set the SwiftUI/TextKit frames and flush their
        /// pending drawing while this host is still offscreen, rather than waiting for UIKit's appearance pass.
        func prepare(size: CGSize) {
            loadViewIfNeeded()
            view.frame = CGRect(origin: .zero, size: size)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            display(view)
        }

        private func display(_ view: UIView) {
            view.layoutIfNeeded()
            view.layer.displayIfNeeded()
            for child in view.subviews { display(child) }
        }
    }

    @MainActor final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: NovelCurlPager?
        var owner: ObjectIdentifier?
        var key: NovelPageKey?
        var handled = 0
        var animating = false
        var turnOrigin: (owner: ObjectIdentifier, place: NovelPlace, key: NovelPageKey)?

        func host(_ place: NovelPlace) -> Host {
            let host = Host(place: place, rootView: parent?.page(place) ?? AnyView(EmptyView()))
            if let parent { host.prepare(size: parent.size) }
            return host
        }
        func shown(_ controller: UIPageViewController) -> NovelPlace? { (controller.viewControllers?.first as? Host)?.place }

        private func neighbour(of controller: UIViewController, forward: Bool) -> UIViewController? {
            guard let parent, let place = (controller as? Host)?.place else { return nil }
            guard let target = parent.step(place, forward) else { parent.blocked(place, forward); return nil }
            return host(target)
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            neighbour(of: viewController, forward: false)
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            neighbour(of: viewController, forward: true)
        }
        func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            animating = true
            if let parent {
                turnOrigin = (parent.owner, parent.place, parent.key)
            }
        }
        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            finish(pageViewController, completed: completed)
        }

        func finish(_ controller: UIPageViewController, completed: Bool) {
            animating = false
            let origin = turnOrigin
            turnOrigin = nil
            guard let parent else { return }
            // Another source can have the same chapter/place/layout. Its model owns different text and progress.
            if completed, let origin, origin.owner == parent.owner, origin.place == parent.place, origin.key == parent.key,
               let place = shown(controller) {
                parent.moved(place)
            } else if owner != parent.owner || key != parent.key || shown(controller) != parent.place {
                owner = parent.owner
                key = parent.key
                controller.setViewControllers([host(parent.place)], direction: .forward, animated: false)
            }
        }
    }
}
#endif
