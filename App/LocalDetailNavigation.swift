import SwiftUI

/// Remove the navigation bar's reserved row, while retaining UIKit's interactive
/// transition. Both gesture and bar appearance belong only to this pushed page.
struct LocalDetailNavigation: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar(.hidden, for: .navigationBar)
            .toolbarBackground(.hidden, for: .navigationBar)
            .background(LocalDetailBackGesture().frame(width: 0, height: 0).allowsHitTesting(false))
        #else
        content
        #endif
    }
}

#if os(iOS)
import UIKit

private struct LocalDetailBackGesture: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> LocalDetailBackController { LocalDetailBackController() }
    func updateUIViewController(_ controller: LocalDetailBackController, context: Context) { controller.refreshIfVisible() }
    static func dismantleUIViewController(_ controller: LocalDetailBackController, coordinator: ()) { controller.restore() }
}

private final class LocalDetailBackController: UIViewController, UIGestureRecognizerDelegate {
    private weak var navigation: UINavigationController?
    private weak var owner: UIViewController?
    private weak var previousDelegate: (any UIGestureRecognizerDelegate)?
    private var previouslyEnabled = false
    private var visible = false
    private var appearance: LocalDetailNavigationAppearance?

    override func loadView() { view = UIView(); view.isUserInteractionEnabled = false; view.backgroundColor = .clear }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated); visible = true; refreshIfVisible()
    }
    override func viewWillDisappear(_ animated: Bool) {
        visible = false; restoreGesture(); super.viewWillDisappear(animated)
    }
    override func viewDidDisappear(_ animated: Bool) {
        restore(); super.viewDidDisappear(animated)
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); refreshIfVisible() }

    func refreshIfVisible() {
        guard visible, view.window != nil,
              let nav = navigationController, nav.viewControllers.count > 1,
              let page = nav.topViewController, belongs(to: page),
              let gesture = nav.interactivePopGestureRecognizer else { return }
        if appearance?.item !== page.navigationItem {
            appearance?.restore()
            appearance = LocalDetailNavigationAppearance(item: page.navigationItem)
        }
        if gesture.delegate === self { return }
        restoreGesture()
        navigation = nav; owner = page
        previousDelegate = gesture.delegate; previouslyEnabled = gesture.isEnabled
        gesture.delegate = self; gesture.isEnabled = true
    }

    func restore() {
        restoreGesture()
        appearance?.restore(); appearance = nil
    }

    private func restoreGesture() {
        if let gesture = navigation?.interactivePopGestureRecognizer, gesture.delegate === self {
            gesture.delegate = previousDelegate
            gesture.isEnabled = previouslyEnabled
        }
        navigation = nil; owner = nil; previousDelegate = nil
    }

    private func belongs(to page: UIViewController) -> Bool {
        var controller: UIViewController? = self
        while let value = controller {
            if value === page { return true }
            controller = value.parent
        }
        return false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard visible, let navigation, let owner,
              navigation.topViewController === owner,
              navigation.viewControllers.count > 1,
              navigation.presentedViewController == nil,
              navigation.transitionCoordinator == nil else { return false }
        return true
    }
}

/// Search pages can leave an opaque standard appearance behind when a hidden
/// bar changes its scroll state on iOS 16. Override only the pushed item's four
/// states; keep the outgoing item transparent until its transition completes.
@MainActor private final class LocalDetailNavigationAppearance {
    private(set) weak var item: UINavigationItem?
    private struct Entry {
        let path: ReferenceWritableKeyPath<UINavigationItem, UINavigationBarAppearance?>
        let previous: UINavigationBarAppearance?
        let applied: UINavigationBarAppearance?
    }
    private let entries: [Entry]

    init(item: UINavigationItem) {
        self.item = item
        let transparent = UINavigationBarAppearance()
        transparent.configureWithTransparentBackground()
        let paths: [ReferenceWritableKeyPath<UINavigationItem, UINavigationBarAppearance?>] = [
            \.standardAppearance, \.scrollEdgeAppearance, \.compactAppearance, \.compactScrollEdgeAppearance
        ]
        entries = paths.map { path in
            let previous = item[keyPath: path]
            item[keyPath: path] = transparent
            // UIKit copies values on assignment. Track its stored instance so
            // another owner's later appearance will never be overwritten.
            return Entry(path: path, previous: previous, applied: item[keyPath: path])
        }
    }

    func restore() {
        guard let item else { return }
        for entry in entries where item[keyPath: entry.path] === entry.applied {
            item[keyPath: entry.path] = entry.previous
        }
        self.item = nil
    }
}
#endif
