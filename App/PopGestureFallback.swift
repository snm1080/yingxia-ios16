#if os(iOS)
import UIKit
import TVCore

/// A fallback swipe-back for the sessions where the system pop gesture dies.
///
/// When playback forces the interface to rotate (the video's orientation
/// differs from the posture it is watched in), a navigation stack's own
/// interactive pop recognizer can fail every touch for the rest of the
/// session: it never consults its delegate, no competing recognizer is
/// involved, nothing is left over in the hierarchy, and only relaunching
/// heals it. Programmatic pops keep working throughout, so each navigation
/// controller gets an edge pan of our own that stands behind the system
/// recognizer. `require(toFail:)` keeps it permanently disarmed while the
/// system gesture is healthy — the system recognizer begins first, so this
/// one is failed by the requirement — and the moment the system recognizer
/// fails a touch, which a wedged one does at touchesBegan, this one is free
/// to take over and pop by hand.
///
/// Installation follows the app's existing hierarchy walk (the shape
/// `PlayerOrientation.restoreInteractivePopGesture` uses): from the key
/// window's root, through children and presented controllers, onto every
/// navigation controller found. It runs when the scene becomes active and
/// again after each player dismissal settles, the moment a wedge forms.
/// Attachment is by associated object, so a controller carries at most one
/// fallback and nothing outlives the controller itself.
enum PopGestureFallback {
    /// The rightward distance a drag must cover before the fallback pops.
    private static let threshold: CGFloat = 50

    static func installInActiveScene() {
        guard let scene = UIApplication.shared.appWindowScene else { return }
        install(in: scene)
    }

    static func install(in scene: UIWindowScene) {
        guard let root = scene.keyWindow?.rootViewController else { return }
        var pending: [UIViewController] = [root]
        while let controller = pending.popLast() {
            if let navigation = controller as? UINavigationController { attach(to: navigation) }
            pending.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController { pending.append(presented) }
        }
    }

    private static var attachmentKey: UInt8 = 0

    private static func attach(to navigation: UINavigationController) {
        guard objc_getAssociatedObject(navigation, &attachmentKey) == nil else { return }
        // The pop recognizer is born with the controller's view; load it first
        // so the attachment can stand behind the real thing, never beside it.
        _ = navigation.view
        let attachment = Attachment(navigation: navigation)
        objc_setAssociatedObject(navigation, &attachmentKey, attachment, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        navigation.view.addGestureRecognizer(attachment.recognizer)
    }

    /// The fallback recognizer and its per-gesture state, owned by the
    /// navigation controller it serves through the associated object above.
    /// A recognizer does not retain its target, so this object's lifetime is
    /// exactly the controller's: no registry, nothing left dangling.
    private final class Attachment: NSObject {
        weak var navigation: UINavigationController?
        let recognizer = UIScreenEdgePanGestureRecognizer()
        private var fired = false

        init(navigation: UINavigationController) {
            self.navigation = navigation
            super.init()
            recognizer.edges = .left
            recognizer.addTarget(self, action: #selector(handle(_:)))
            // Stand behind the system gesture: while it is healthy it begins
            // first and this recognizer is failed by the requirement; only a
            // system recognizer that fails the touch itself lets this one run.
            if let system = navigation.interactivePopGestureRecognizer {
                recognizer.require(toFail: system)
            }
        }

        @objc private func handle(_ gesture: UIScreenEdgePanGestureRecognizer) {
            switch gesture.state {
            case .began:
                fired = false
            case .changed:
                guard !fired, let navigation, navigation.viewControllers.count > 1 else { return }
                let translation = gesture.translation(in: gesture.view)
                guard translation.x >= PopGestureFallback.threshold,
                      abs(translation.x) > abs(translation.y) else { return }
                fired = true
                Diagnostics.shared.record(.info, "app", "fallback pop fired (system pop gesture unresponsive); stack depth \(navigation.viewControllers.count)")
                navigation.popViewController(animated: true)
            case .ended, .cancelled, .failed:
                fired = false
            default:
                break
            }
        }
    }
}
#endif
