#if os(iOS)
import UIKit
import ObjectiveC
import TVCore

/// Build 51 instrumentation ONLY: hunts whatever kills the detail page's
/// swipe-back (the navigation stack's interactive pop gesture) after the
/// player cover dismisses. It never changes a value or a behaviour; every
/// hook only records into Diagnostics under the `gesture.probe` category.
///
/// Three instruments:
///  1. A swizzle on UIGestureRecognizer's isEnabled setter that logs every
///     write aimed at a navigation controller's interactivePopGestureRecognizer
///     (with the call stack), once armed by the first player presentation.
///  2. State dumps at +0/+0.3/+1/+2 s after the player cover's onDismiss,
///     enumerating every navigation controller in the key window.
///  3. Log lines beside build 49's settleRelease / pop-gesture reset, so the
///     dumps can be matched against what the reset actually did.
///
/// Threading: UIKit declarations are main-actor isolated in this module, so
/// every hierarchy read sits in a @MainActor function. The write hook itself
/// can fire on any thread: it synchronously captures only the value and the
/// call stack, then hands the recognizer to the main actor for identification.
enum GestureProbe {
    private static let stateLock = NSLock()
    private nonisolated(unsafe) static var installed = false
    private nonisolated(unsafe) static var armed = false
    private nonisolated(unsafe) static var lastDismissAt: Date?
    private nonisolated(unsafe) static var writeCount = 0
    /// Past this many recorded writes the probe stops logging them (one final
    /// marker line says so); the Diagnostics ring would only drop them anyway.
    private static let writeLimit = 400

    // MARK: - Arming & dismissal markers (called from PlayerOrientation / RootView)

    /// First player presentation arms the probe: the hook is installed here,
    /// so launch-time UIKit writes to gesture recognizers are never recorded.
    @MainActor static func arm() {
        installHookIfNeeded()
        stateLock.lock()
        let first = !armed
        armed = true
        stateLock.unlock()
        if first {
            Diagnostics.shared.record(.info, "gesture.probe", "armed (first player presentation)")
        }
    }

    /// The player cover's onDismiss fired: anchor the timeline and schedule
    /// the four state dumps.
    @MainActor static func playerDismissed() {
        installHookIfNeeded()
        stateLock.lock()
        armed = true
        lastDismissAt = Date()
        writeCount = 0
        stateLock.unlock()
        Diagnostics.shared.record(.info, "gesture.probe", "dismiss: onDismiss fired, dumps scheduled")
        dump(label: "+0s")
        for (label, delay) in [("+0.3s", 0.3), ("+1s", 1.0), ("+2s", 2.0)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { dump(label: label) }
            }
        }
    }

    // MARK: - Build 49 reset bookkeeping (called from PlayerOrientation)

    @MainActor static func noteSettleRelease() {
        Diagnostics.shared.record(.info, "gesture.probe",
            "settleRelease executed\(sinceDismissText())")
    }

    /// `target` is the navigation controller build 49's reset is about to write
    /// (nil when the search found none). Logged BEFORE the write, so the
    /// swizzle's own write line follows it in the log.
    @MainActor static func noteReset(target: UINavigationController?) {
        guard let target else {
            Diagnostics.shared.record(.warning, "gesture.probe",
                "reset: no navigation controller found, nothing written\(sinceDismissText())")
            return
        }
        let recognizer = target.interactivePopGestureRecognizer
        Diagnostics.shared.record(.info, "gesture.probe",
            "reset: target nav=\(pointer(target)) top=\(topName(target)) depth=\(target.viewControllers.count) "
            + "popEnabledBefore=\(recognizer?.isEnabled.description ?? "nil")\(sinceDismissText())")
    }

    // MARK: - Write hook (called from the swizzled setter, any thread)

    /// Synchronous part, safe on any thread: counter bookkeeping and the call
    /// stack are captured here; the recognizer is identified on the main actor.
    nonisolated static func noteWrite(recognizer: UIGestureRecognizer, newValue: Bool) {
        stateLock.lock()
        let isArmed = armed
        stateLock.unlock()
        guard isArmed else { return }
        stateLock.lock()
        writeCount += 1
        let count = writeCount
        stateLock.unlock()
        guard count <= writeLimit else { return }
        if count == writeLimit {
            Diagnostics.shared.record(.warning, "gesture.probe", "write log cap reached, further writes not recorded")
        }
        let stack = Thread.callStackSymbols.prefix(28).joined(separator: " | ")
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLog(recognizer: recognizer, newValue: newValue, stack: stack) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLog(recognizer: recognizer, newValue: newValue, stack: stack) }
            }
        }
    }

    /// Main-actor part: is this recognizer a navigation stack's pop gesture?
    /// Its delegate is its navigation controller; the identity check makes
    /// the identification exact. Non-pop recognizers are silently dropped.
    @MainActor private static func identifyAndLog(recognizer: UIGestureRecognizer, newValue: Bool, stack: String) {
        guard let nav = recognizer.delegate as? UINavigationController,
              nav.interactivePopGestureRecognizer === recognizer else { return }
        Diagnostics.shared.record(newValue ? .debug : .warning, "gesture.probe",
            "write enabled=\(newValue) nav=\(pointer(nav)) top=\(topName(nav)) depth=\(nav.viewControllers.count)"
            + "\(sinceDismissText()) stack: \(String(stack.prefix(1400)))")
    }

    private nonisolated static func sinceDismissText() -> String {
        stateLock.lock()
        let anchor = lastDismissAt
        stateLock.unlock()
        guard let anchor else { return " sinceDismiss=none" }
        return String(format: " sinceDismiss=%.2fs", Date().timeIntervalSince(anchor))
    }

    // MARK: - State dumps

    @MainActor private static func dump(label: String) {
        guard let scene = UIApplication.shared.appWindowScene, let window = scene.keyWindow ?? scene.windows.first else {
            Diagnostics.shared.record(.warning, "gesture.probe", "dump \(label): no key window")
            return
        }
        let root = window.rootViewController
        var presentedTop = root
        while let presented = presentedTop?.presentedViewController { presentedTop = presented }
        var navs: [UINavigationController] = []
        func walk(_ controller: UIViewController?) {
            guard let controller else { return }
            if let nav = controller as? UINavigationController { navs.append(nav) }
            controller.children.forEach(walk)
            walk(controller.presentedViewController)
        }
        walk(root)
        Diagnostics.shared.record(.info, "gesture.probe",
            "dump \(label): root=\(name(root)) presentedTop=\(name(presentedTop)) navCount=\(navs.count)\(sinceDismissText())")
        for nav in navs {
            let recognizer = nav.interactivePopGestureRecognizer
            Diagnostics.shared.record(.info, "gesture.probe",
                "dump \(label): nav=\(pointer(nav)) top=\(topName(nav)) depth=\(nav.viewControllers.count) "
                + "popEnabled=\(recognizer?.isEnabled.description ?? "nil") "
                + "popDelegate=\(recognizer?.delegate.map { String(describing: type(of: $0)) } ?? "nil") "
                + "popPtr=\(recognizer.map { pointer($0) } ?? "nil")")
        }
    }

    // MARK: - Identities

    private nonisolated static func pointer(_ object: AnyObject) -> String {
        String(describing: Unmanaged.passUnretained(object).toOpaque())
    }

    @MainActor private static func name(_ controller: UIViewController?) -> String {
        controller.map { String(describing: type(of: $0)) } ?? "nil"
    }

    @MainActor private static func topName(_ nav: UINavigationController) -> String {
        nav.topViewController.map { String(describing: type(of: $0)) } ?? "nil"
    }

    // MARK: - Hook installation

    private nonisolated static func installHookIfNeeded() {
        stateLock.lock()
        let already = installed
        installed = true
        stateLock.unlock()
        guard !already else { return }
        guard let original = class_getInstanceMethod(UIGestureRecognizer.self, #selector(setter: UIGestureRecognizer.isEnabled)),
              let probe = class_getInstanceMethod(UIGestureRecognizer.self, #selector(UIGestureRecognizer.gestureProbe_setEnabled(_:))) else {
            Diagnostics.shared.record(.error, "gesture.probe", "hook install FAILED: setter method not found")
            return
        }
        method_exchangeImplementations(original, probe)
        Diagnostics.shared.record(.info, "gesture.probe", "hook installed on UIGestureRecognizer.isEnabled setter")
    }
}

extension UIGestureRecognizer {
    /// After the implementation exchange this body IS the original setter:
    /// calling it performs the real write, then the probe records the write.
    /// The value is never altered.
    @objc func gestureProbe_setEnabled(_ enabled: Bool) {
        gestureProbe_setEnabled(enabled)
        GestureProbe.noteWrite(recognizer: self, newValue: enabled)
    }
}
#endif
