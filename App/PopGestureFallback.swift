#if os(iOS)
import UIKit
import TVCore

/// Swipe-back, owned by the app instead of borrowed from the system.
///
/// When playback forces the interface to rotate (the video's orientation
/// differs from the posture it is watched in), a navigation stack's own
/// interactive pop recognizer can fail every touch for the rest of the
/// session: it never consults its delegate, no competing recognizer is
/// involved, nothing is left over in the hierarchy, and only relaunching —
/// or a physical rotation — heals it. Programmatic pops keep working
/// throughout. Build 57 stood an edge pan of our own behind the system
/// recognizer with `require(toFail:)`, on the theory that a wedged
/// recognizer fails its touches and releases the dependent; on device the
/// wedged recognizer is cancelled instead, the requirement never resolved,
/// and the fallback never fired once. Build 59 then tried repairing the
/// system recognizer's bookkeeping with an orientation re-assertion after
/// each mismatched exit; the wedge survived that too.
///
/// So build 60 stops depending on the system recognizer's health at all —
/// the shape MiraPlay ships, whose back gesture cannot wedge because it
/// never was the system's: each navigation controller carries a left-edge
/// pan of our own as its swipe-back channel, and the controller's
/// interactive pop recognizer is disabled, so healthy and wedged sessions
/// behave identically and there is no pair of recognizers to race. A
/// horizontal-dominant drag of `threshold` points or more pops the stack
/// programmatically, once, with an in-flight guard that ignores further
/// triggers until the pop transition completes. The navigation bar's back
/// button is a separate, programmatic path and is unaffected.
///
/// The disabled state is enforced, not assumed: at attach time, again on
/// every installation pass (a pass runs when the scene becomes active and
/// after each player dismissal settles, right after
/// `PlayerOrientation.restoreInteractivePopGesture` has written
/// `isEnabled = true` back onto the topmost stack), and once more at the
/// start of every touch sequence the fallback sees, in case UIKit's own
/// transition bookkeeping re-enabled the system recognizer in between.
///
/// Installation follows the app's existing hierarchy walk (the shape
/// `PlayerOrientation.restoreInteractivePopGesture` uses): from the key
/// window's root, through children and presented controllers, onto every
/// navigation controller found. A controller carries at most one of ours —
/// re-installation finds the one already on its view and stops — and the
/// recognizer is owned by that view alone, holding its controller weakly,
/// so nothing outlives the controller and no registry is kept anywhere.
///
/// The chain stays instrumented under the `fallback` Diagnostics category —
/// one summary line per installation pass, one line per attach, touch-level
/// lines (`touchesBegan` and friends, `reset()`, a `state` observer), one
/// line per guard exit, and `own-gesture pop fired` when the gesture pops —
/// because the first device test of the uninstrumented version never fired
/// at all and the log could not say which link had eaten the touch.
@MainActor
enum PopGestureFallback {
    /// The rightward distance a drag must cover before the gesture pops.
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

    /// Adds our edge pan to one controller, unless it already carries one,
    /// and (re)disables the controller's system pop recognizer either way:
    /// ours is the only swipe-back channel on a covered controller, and the
    /// disabled state does not survive on its own — the player's settle
    /// path and UIKit's transition bookkeeping both write `isEnabled =
    /// true` back. True when this call attached the recognizer.
    private static func attach(to navigation: UINavigationController) -> Bool {
        // The pop recognizer is born with the controller's view; load it
        // first so ours can take its place on a fully formed view.
        _ = navigation.view
        let isNew = navigation.view.gestureRecognizers?.contains(where: { $0 is FallbackEdgePan }) != true
        if isNew { navigation.view.addGestureRecognizer(FallbackEdgePan(navigation: navigation)) }
        disableSystemPop(on: navigation)
        if isNew {
            let system = navigation.interactivePopGestureRecognizer
            Diagnostics.shared.record(.info, "fallback", "attached nav=\(pointerTag(navigation)) depth=\(navigation.viewControllers.count) systemPop=\(system.map { pointerTag($0) } ?? "none") systemPopEnabled=\(system.map { $0.isEnabled ? "true" : "false" } ?? "-")")
        }
        return isNew
    }

    /// The one write that makes ours the only swipe-back channel on a
    /// covered controller. Also called from the recognizer's own
    /// `touchesBegan`, so a system recognizer re-enabled since the last
    /// installation pass is switched back off before it can begin.
    fileprivate static func disableSystemPop(on navigation: UINavigationController) {
        navigation.interactivePopGestureRecognizer?.isEnabled = false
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

    /// The swipe-back recognizer itself, carrying its own per-gesture
    /// state. It is retained by the navigation controller's view like the
    /// system pop recognizer beside it, and holds the controller weakly,
    /// so its lifetime is exactly the controller's.
    private final class FallbackEdgePan: UIScreenEdgePanGestureRecognizer {
        weak var navigation: UINavigationController?
        private var fired = false
        /// A pop this recognizer started is still animating: further
        /// triggers are ignored until the transition completes.
        private var popInFlight = false
        /// The current sequence crossed the firing threshold while a pop
        /// was in flight; kept so the end-of-sequence guard exit names the
        /// real reason instead of a threshold miss.
        private var blockedInFlight = false
        private var maxTranslationX: CGFloat = 0
        /// One touchesMoved line per touch sequence is enough to prove the
        /// recognizer is being fed; the rest would flood the export.
        private var loggedMove = false

        init(navigation: UINavigationController) {
            self.navigation = navigation
            super.init(target: nil, action: nil)
            edges = .left
            addTarget(self, action: #selector(handle(_:)))
            // No failure requirement on the system recognizer: there is
            // nothing to stand behind any more. The system recognizer on
            // this controller is disabled (see `attach`), so this pan is
            // the swipe-back channel, in healthy sessions and wedged ones
            // alike.
        }

        // Touch-level instrumentation. Unlike the action callback below,
        // these run on every path a touch can take through the recognizer,
        // so an export with no lines here means the touches never reached
        // it at all.
        override var state: UIGestureRecognizer.State {
            didSet {
                Diagnostics.shared.record(.info, "fallback", "edge pan state \(PopGestureFallback.stateName(oldValue)) -> \(PopGestureFallback.stateName(state))")
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            // Before anything else: if the system pop recognizer was
            // re-enabled since the last installation pass, switch it back
            // off while this touch is still in flight, so it cannot begin
            // an interactive pop alongside ours. And if the pop this
            // recognizer last fired has finished transitioning, clear the
            // in-flight guard: the coordinator's absence is the transition
            // having ended, checked here — the first moment the flag is
            // consulted again — rather than from a completion closure.
            if let navigation {
                PopGestureFallback.disableSystemPop(on: navigation)
                if navigation.transitionCoordinator == nil { popInFlight = false }
            }
            super.touchesBegan(touches, with: event)
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesBegan nav=\(navigation.map { PopGestureFallback.pointerTag($0) } ?? "gone") state=\(PopGestureFallback.stateName(state))")
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard !loggedMove else { return }
            loggedMove = true
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesMoved nav=\(navigation.map { PopGestureFallback.pointerTag($0) } ?? "gone") state=\(PopGestureFallback.stateName(state))")
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesEnded state=\(PopGestureFallback.stateName(state)) maxTranslationX=\(Int(maxTranslationX))")
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            Diagnostics.shared.record(.info, "fallback", "edge pan touchesCancelled state=\(PopGestureFallback.stateName(state)) maxTranslationX=\(Int(maxTranslationX))")
            super.touchesCancelled(touches, with: event)
        }

        override func reset() {
            super.reset()
            loggedMove = false
            Diagnostics.shared.record(.info, "fallback", "edge pan reset maxTranslationX=\(Int(maxTranslationX))")
        }

        @objc private func handle(_ gesture: UIScreenEdgePanGestureRecognizer) {
            switch gesture.state {
            case .began:
                fired = false
                blockedInFlight = false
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
                guard !popInFlight else { blockedInFlight = true; return }
                fired = true
                popInFlight = true
                Diagnostics.shared.record(.info, "fallback", "own-gesture pop fired nav=\(PopGestureFallback.pointerTag(navigation)) depth=\(navigation.viewControllers.count)")
                navigation.popViewController(animated: true)
                // `popInFlight` now stands until the next touch sequence
                // finds no transition coordinator (see `touchesBegan`).
            case .ended:
                if fired {
                    Diagnostics.shared.record(.info, "fallback", "edge pan ended after firing maxTranslationX=\(Int(maxTranslationX))")
                } else {
                    let reason = navigation == nil ? "noNavigation"
                        : (navigation!.viewControllers.count <= 1 ? "depth≤1"
                            : (blockedInFlight ? "popInFlight" : "belowThreshold-at-end"))
                    Diagnostics.shared.record(.info, "fallback", "guard exit \(reason) at end maxTranslationX=\(Int(maxTranslationX))")
                }
                fired = false
                blockedInFlight = false
            case .cancelled:
                Diagnostics.shared.record(.warning, "fallback", "edge pan cancelled maxTranslationX=\(Int(maxTranslationX))")
                fired = false
                blockedInFlight = false
            case .failed:
                Diagnostics.shared.record(.warning, "fallback", "edge pan failed maxTranslationX=\(Int(maxTranslationX))")
                fired = false
                blockedInFlight = false
            default:
                break
            }
        }
    }
}
#endif
