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
/// A controller carries at most one fallback — re-installation finds the
/// one already on its view and stops — and the recognizer is owned by that
/// view alone, holding its controller weakly, so nothing outlives the
/// controller and no registry is kept anywhere.
///
/// The whole chain is instrumented under the `fallback` Diagnostics
/// category — one summary line per installation pass, one line per attach,
/// one per recognizer state transition and per guard exit — because the
/// first device test of the uninstrumented version never fired at all and
/// the log could not say which link (install, the failure requirement, or
/// the scroll view's competing pan) had eaten the touch. Build 59 also
/// records at the touch level (`touchesBegan` and friends, `reset()`, and
/// a `state` observer on the recognizer itself): build 58's lines hung on
/// the action callback, which a sequence that never begins never calls,
/// and its export showed install and attach lines and nothing else.
@MainActor
enum PopGestureFallback {
    /// The rightward distance a drag must cover before the fallback pops.
    private static let threshold: CGFloat = 50

    static func installInActiveScene() {
        guard let scene = UIApplication.shared.appWindowScene else {
            Diagnostics.shared.record(.info, "fallback", "install pass source=sceneActive scene=none keyWindow=nil root=none navControllers=0 attached=0 alreadyAttached=0")
            return
        }
        install(in: scene, source: "sceneActive")
    }

    static func install(in scene: UIWindowScene, source: String) {
        let keyWindow = scene.keyWindow
        guard let root = keyWindow?.rootViewController else {
            Diagnostics.shared.record(.info, "fallback", "install pass source=\(source) keyWindow=\(keyWindow == nil ? "nil" : "present") root=none navControllers=0 attached=0 alreadyAttached=0")
            return
        }
        var navControllers = 0, attached = 0, alreadyAttached = 0
        var pending: [UIViewController] = [root]
        while let controller = pending.popLast() {
            if let navigation = controller as? UINavigationController {
                navControllers += 1
                if attach(to: navigation) { attached += 1 } else { alreadyAttached += 1 }
            }
            pending.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController { pending.append(presented) }
        }
        Diagnostics.shared.record(.info, "fallback", "install pass source=\(source) keyWindow=present root=\(String(describing: type(of: root))) navControllers=\(navControllers) attached=\(attached) alreadyAttached=\(alreadyAttached)")
    }

    /// Adds the fallback to one controller, unless it already carries one.
    /// True when this call attached it.
    private static func attach(to navigation: UINavigationController) -> Bool {
        // The pop recognizer is born with the controller's view; load it first
        // so the fallback can stand behind the real thing, never beside it.
        _ = navigation.view
        guard navigation.view.gestureRecognizers?.contains(where: { $0 is FallbackEdgePan }) != true else { return false }
        navigation.view.addGestureRecognizer(FallbackEdgePan(navigation: navigation))
        let system = navigation.interactivePopGestureRecognizer
        Diagnostics.shared.record(.info, "fallback", "attached nav=\(pointerTag(navigation)) depth=\(navigation.viewControllers.count) systemPop=\(system.map { pointerTag($0) } ?? "none") systemPopEnabled=\(system.map { $0.isEnabled ? "true" : "false" } ?? "-")")
        return true
    }

    /// An object's identity, reduced to the last four hex digits of its
    /// pointer: enough to tell controllers and recognizers apart across the
    /// lines of one export without printing addresses in full.
    nonisolated fileprivate static func pointerTag(_ object: AnyObject) -> String {
        String(String(describing: Unmanaged.passUnretained(object).toOpaque()).suffix(4))
    }

    nonisolated fileprivate static func stateName(_ state: UIGestureRecognizer.State?) -> String {
        switch state {
        case .possible: return "possible"
        case .began: return "began"
        case .changed: return "changed"
        case .ended: return "ended"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        case .recognized: return "recognized"
        case nil: return "gone"
        @unknown default: return "unknown"
        }
    }

    /// The fallback recognizer, carrying its own per-gesture state. It is
    /// retained by the navigation controller's view like the system pop
    /// recognizer beside it, and holds the controller weakly, so its
    /// lifetime is exactly the controller's.
    private final class FallbackEdgePan: UIScreenEdgePanGestureRecognizer {
        weak var navigation: UINavigationController?
        /// The system recognizer this one stands behind, held weakly so a
        /// cancelled/failed line can name the state it died in.
        private weak var requirementTarget: UIGestureRecognizer?
        private var fired = false
        private var maxTranslationX: CGFloat = 0
        /// One touchesMoved line per touch sequence is enough to prove the
        /// recognizer is being fed; the rest would flood the export.
        private var loggedMove = false

        init(navigation: UINavigationController) {
            self.navigation = navigation
            super.init(target: nil, action: nil)
            edges = .left
            addTarget(self, action: #selector(handle(_:)))
            // Stand behind the system gesture: while it is healthy it begins
            // first and this recognizer is failed by the requirement; only a
            // system recognizer that fails the touch itself lets this one run.
            if let system = navigation.interactivePopGestureRecognizer {
                requirementTarget = system
                require(toFail: system)
            }
        }

        // Touch-level instrumentation. Unlike the action callback below,
        // these run on every path a touch can take through the recognizer —
        // including the wedged one, where the recognizer is cancelled or
        // failed out of `.possible` without ever beginning — so an export
        // with no lines here means the touches never reached it at all.
        override var state: UIGestureRecognizer.State {
            didSet {
                Diagnostics.shared.record(.info, "fallback", "edge pan state \(PopGestureFallback.stateName(oldValue)) -> \(PopGestureFallback.stateName(state)) requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state))")
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesBegan nav=\(navigation.map { PopGestureFallback.pointerTag($0) } ?? "gone") state=\(PopGestureFallback.stateName(state)) requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state))")
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard !loggedMove else { return }
            loggedMove = true
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesMoved nav=\(navigation.map { PopGestureFallback.pointerTag($0) } ?? "gone") state=\(PopGestureFallback.stateName(state)) requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state))")
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesEnded state=\(PopGestureFallback.stateName(state)) requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state)) maxTranslationX=\(Int(maxTranslationX))")
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesCancelled state=\(PopGestureFallback.stateName(state)) requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state)) maxTranslationX=\(Int(maxTranslationX))")
            super.touchesCancelled(touches, with: event)
        }

        override func reset() {
            super.reset()
            loggedMove = false
            Diagnostics.shared.record(.info, "fallback", "edge pan reset requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state)) maxTranslationX=\(Int(maxTranslationX))")
        }

        @objc private func handle(_ gesture: UIScreenEdgePanGestureRecognizer) {
            switch gesture.state {
            case .began:
                fired = false
                maxTranslationX = 0
                Diagnostics.shared.record(.info, "fallback", "edge pan began nav=\(navigation.map { PopGestureFallback.pointerTag($0) } ?? "gone") startX=\(Int(gesture.location(in: gesture.view).x)) depth=\(navigation?.viewControllers.count ?? 0)")
                if navigation == nil {
                    Diagnostics.shared.record(.warning, "fallback", "guard exit noNavigation at began")
                }
            case .changed:
                let translation = gesture.translation(in: gesture.view)
                maxTranslationX = max(maxTranslationX, translation.x)
                guard !fired, let navigation, navigation.viewControllers.count > 1 else { return }
                guard translation.x >= PopGestureFallback.threshold,
                      abs(translation.x) > abs(translation.y) else { return }
                fired = true
                Diagnostics.shared.record(.info, "app", "fallback pop fired (system pop gesture unresponsive); stack depth \(navigation.viewControllers.count)")
                navigation.popViewController(animated: true)
            case .ended:
                if fired {
                    Diagnostics.shared.record(.info, "fallback", "edge pan ended after firing maxTranslationX=\(Int(maxTranslationX))")
                } else {
                    let reason = navigation == nil ? "noNavigation"
                        : (navigation!.viewControllers.count <= 1 ? "depth≤1" : "belowThreshold-at-end")
                    Diagnostics.shared.record(.info, "fallback", "guard exit \(reason) at end maxTranslationX=\(Int(maxTranslationX))")
                }
                fired = false
            case .cancelled:
                Diagnostics.shared.record(.warning, "fallback", "edge pan cancelled requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state)) maxTranslationX=\(Int(maxTranslationX))")
                fired = false
            case .failed:
                Diagnostics.shared.record(.warning, "fallback", "edge pan failed requirementTargetState=\(PopGestureFallback.stateName(requirementTarget?.state)) maxTranslationX=\(Int(maxTranslationX))")
                fired = false
            default:
                break
            }
        }
    }
}
#endif
