#if os(iOS)
import UIKit
import ObjectiveC
import TVCore

/// Build 51/54 instrumentation ONLY: hunts whatever kills the detail page's
/// swipe-back (the navigation stack's interactive pop gesture) after the
/// player cover dismisses. It never changes a value or a behaviour; every
/// hook only records into Diagnostics under the `gesture.probe` category.
///
/// Round 1 (build 51) instruments:
///  1. A swizzle on UIGestureRecognizer's isEnabled setter that logs every
///     write aimed at a navigation controller's interactivePopGestureRecognizer
///     (with the call stack), once armed by the first player presentation.
///  2. State dumps at +0/+0.3/+1/+2 s after the player cover's onDismiss,
///     enumerating every navigation controller in the key window.
///  3. Log lines beside build 49's settleRelease / pop-gesture reset, so the
///     dumps can be matched against what the reset actually did.
///
/// Round 2 (build 54) adds, all lines prefixed `r2:` — round 1 having proved
/// the isEnabled switch is never touched, the question is now why a left-edge
/// swipe never engages the pop recogniser at all:
///  4. Touch arrival and state transitions of each stack's pop recogniser
///     (swizzles on touchesBegan / setState:), plus the delegate's
///     gestureRecognizerShouldBegin: verdict (swizzled onto the private
///     _UINavigationInteractiveTransition class, verdict recorded, never
///     altered).
///  5. Left-edge hit tests inside every dump, plus the key window's direct
///     subview list, to catch any leftover full-screen view eating touches.
///  6. Per-stack chain identity in dumps (root vs presented chain, topmost
///     ancestor, its window subview index), a pre-play baseline dump at arm
///     time, and per-dump orientation / transitionCoordinator / recogniser
///     state fields (landscape-only failure is the prime suspect).
///
/// Threading: UIKit declarations are main-actor isolated in this module, so
/// every hierarchy read sits in a @MainActor function. The hooks themselves
/// can fire on any thread: they capture only values/references synchronously,
/// then hand the recognizer to the main actor for identification.
enum GestureProbe {
    private static let stateLock = NSLock()
    private nonisolated(unsafe) static var installed = false
    private nonisolated(unsafe) static var armed = false
    private nonisolated(unsafe) static var lastDismissAt: Date?
    private nonisolated(unsafe) static var writeCount = 0
    /// Past this many recorded writes the probe stops logging them (one final
    /// marker line says so); the Diagnostics ring would only drop them anyway.
    private static let writeLimit = 400

    // Round-2 state.
    private nonisolated(unsafe) static var lastArmAt: Date?
    private nonisolated(unsafe) static var r2Count = 0
    private static let r2Limit = 400
    private nonisolated static let shouldBeginSelector = NSSelectorFromString("gestureRecognizerShouldBegin:")

    // MARK: - Arming & dismissal markers (called from PlayerOrientation / RootView)

    /// First player presentation arms the probe: the hook is installed here,
    /// so launch-time UIKit writes to gesture recognizers are never recorded.
    @MainActor static func arm() {
        installHookIfNeeded()
        stateLock.lock()
        let first = !armed
        armed = true
        lastArmAt = Date()
        stateLock.unlock()
        if first {
            Diagnostics.shared.record(.info, "gesture.probe", "armed (first player presentation)")
        }
        // Round 2: pre-play baseline — the detail page at rest, before the
        // player cover goes up, as the control sample for the post-dismiss
        // dumps (same full dump, hit tests included).
        dump(label: "baseline")
    }

    /// The player cover's onDismiss fired: anchor the timeline and schedule
    /// the four state dumps.
    @MainActor static func playerDismissed() {
        installHookIfNeeded()
        stateLock.lock()
        armed = true
        lastDismissAt = Date()
        writeCount = 0
        r2Count = 0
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

    // MARK: - Round 2: recognizer touches, states, shouldBegin verdicts

    /// Shared gate for every round-2 event: armed check + cap bookkeeping.
    /// The cap marker is logged exactly once, when the cap is reached.
    private nonisolated static func r2Gate() -> Bool {
        stateLock.lock()
        let isArmed = armed
        stateLock.unlock()
        guard isArmed else { return false }
        stateLock.lock()
        r2Count += 1
        let count = r2Count
        stateLock.unlock()
        guard count <= r2Limit else { return false }
        if count == r2Limit {
            Diagnostics.shared.record(.warning, "gesture.probe", "r2: event log cap reached, further r2 events not recorded")
        }
        return true
    }

    /// Round-2 events anchor to the latest dismiss when there is one (the
    /// failure window), else to the latest arm.
    private nonisolated static func eventTimeText() -> String {
        stateLock.lock()
        let dismiss = lastDismissAt
        let arm = lastArmAt
        stateLock.unlock()
        if let dismiss { return String(format: " sinceDismiss=%.2fs", Date().timeIntervalSince(dismiss)) }
        if let arm { return String(format: " sinceArm=%.2fs", Date().timeIntervalSince(arm)) }
        return " sinceArm=none"
    }

    /// Called from the swizzled touchesBegan. The screen-edge pre-filter runs
    /// first, lock-free: the pop recognizer is a UIScreenEdgePanGestureRecognizer,
    /// everything else (the app's many scroll/pan recognizers) is dropped here.
    nonisolated static func noteTouches(recognizer: UIGestureRecognizer, touches: Set<UITouch>) {
        guard recognizer is UIScreenEdgePanGestureRecognizer else { return }
        guard r2Gate() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLogTouch(recognizer: recognizer, touches: touches) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLogTouch(recognizer: recognizer, touches: touches) }
            }
        }
    }

    /// Called from the swizzled setState:. Same pre-filter and hand-off.
    nonisolated static func noteState(recognizer: UIGestureRecognizer, newState: UIGestureRecognizer.State) {
        guard recognizer is UIScreenEdgePanGestureRecognizer else { return }
        guard r2Gate() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLogState(recognizer: recognizer, newState: newState) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLogState(recognizer: recognizer, newState: newState) }
            }
        }
    }

    /// Called synchronously from the swizzled gestureRecognizerShouldBegin:
    /// on the transition object, after the original verdict is known. The
    /// verdict itself is returned to UIKit untouched by the shim.
    nonisolated static func noteShouldBegin(recognizer: UIGestureRecognizer, result: Bool) {
        guard recognizer is UIScreenEdgePanGestureRecognizer else { return }
        guard r2Gate() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLogShouldBegin(recognizer: recognizer, result: result) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLogShouldBegin(recognizer: recognizer, result: result) }
            }
        }
    }

    @MainActor private static func identifyAndLogTouch(recognizer: UIGestureRecognizer, touches: Set<UITouch>) {
        guard let nav = findNav(for: recognizer) else { return }
        let point = touches.first.map { touch in
            let location = touch.location(in: nil)
            return String(format: "(%.0f,%.0f)", location.x, location.y)
        } ?? "nil"
        Diagnostics.shared.record(.info, "gesture.probe",
            "r2: touch pop nav=\(pointer(nav)) point=\(point)\(eventTimeText())")
    }

    @MainActor private static func identifyAndLogState(recognizer: UIGestureRecognizer, newState: UIGestureRecognizer.State) {
        guard let nav = findNav(for: recognizer) else { return }
        let level: LogLevel = (newState == .failed || newState == .cancelled) ? .warning : .info
        Diagnostics.shared.record(level, "gesture.probe",
            "r2: state pop nav=\(pointer(nav)) state=\(stateName(newState))(\(newState.rawValue))\(eventTimeText())")
    }

    @MainActor private static func identifyAndLogShouldBegin(recognizer: UIGestureRecognizer, result: Bool) {
        guard let nav = findNav(for: recognizer) else { return }
        Diagnostics.shared.record(result ? .debug : .warning, "gesture.probe",
            "r2: shouldBegin pop nav=\(pointer(nav)) result=\(result)\(eventTimeText())")
    }

    /// Exact identification by enumeration: the navigation controller in the
    /// key window whose interactivePopGestureRecognizer IS this recognizer.
    /// (The recognizer's delegate is the private transition object, not the
    /// navigation controller, so a delegate cast cannot identify it.)
    @MainActor private static func findNav(for recognizer: UIGestureRecognizer) -> UINavigationController? {
        guard let scene = UIApplication.shared.appWindowScene,
              let window = scene.keyWindow ?? scene.windows.first,
              let root = window.rootViewController else { return nil }
        var found: UINavigationController?
        func walk(_ controller: UIViewController?) {
            guard let controller, found == nil else { return }
            if let nav = controller as? UINavigationController,
               nav.interactivePopGestureRecognizer === recognizer { found = nav; return }
            for child in controller.children {
                walk(child)
                if found != nil { return }
            }
            walk(controller.presentedViewController)
        }
        walk(root)
        return found
    }

    private nonisolated static func stateName(_ state: UIGestureRecognizer.State) -> String {
        switch state {
        case .possible: return "possible"
        case .began: return "began"
        case .changed: return "changed"
        case .ended: return "ended"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        @unknown default: return "unknown"
        }
    }

    private nonisolated static func orientationName(_ orientation: UIInterfaceOrientation?) -> String {
        guard let orientation else { return "nil" }
        switch orientation {
        case .portrait: return "portrait(1)"
        case .portraitUpsideDown: return "portraitUpsideDown(2)"
        case .landscapeRight: return "landscapeRight(3)"
        case .landscapeLeft: return "landscapeLeft(4)"
        default: return "unknown(\(orientation.rawValue))"
        }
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
            // Round 2 per-stack identity: which chain this stack hangs from
            // (the root hierarchy vs a presented cover's subtree), where its
            // topmost ancestor sits in the window, and the live transition
            // state round 1 could not see.
            var topmost: UIViewController = nav
            while let parent = topmost.parent { topmost = parent }
            let chain: String
            if topmost === root { chain = "root" }
            else if topmost.presentingViewController != nil { chain = "presented" }
            else { chain = "other" }
            let winIdx: String
            if let topView = topmost.viewIfLoaded, let idx = window.subviews.firstIndex(of: topView) {
                winIdx = String(idx)
            } else { winIdx = "na" }
            Diagnostics.shared.record(.info, "gesture.probe",
                "r2: dump \(label): nav=\(pointer(nav)) chain=\(chain) winTop=\(name(topmost)) winIdx=\(winIdx) "
                + "popClass=\(recognizer.map { String(describing: type(of: $0)) } ?? "nil") "
                + "popState=\(recognizer.map { "\(stateName($0.state))(\($0.state.rawValue))" } ?? "nil") "
                + "transitionCoordinator=\(nav.transitionCoordinator != nil ? "present" : "absent") "
                + "delegateRespondsShouldBegin=\(recognizer?.delegate?.responds(to: shouldBeginSelector).description ?? "nil")")
        }
        // Round 2 scene state + left-edge hit tests + window subview census.
        Diagnostics.shared.record(.info, "gesture.probe",
            "r2: dump \(label): orientation=\(orientationName(window.windowScene?.interfaceOrientation))")
        let midY = window.bounds.height / 2
        for x in [2.0, 10.0, 20.0] {
            if let hit = window.hitTest(CGPoint(x: x, y: midY), with: nil) {
                var chainNames: [String] = []
                var view: UIView? = hit
                while let current = view, chainNames.count < 14 {
                    chainNames.append(String(describing: type(of: current)))
                    view = current.superview
                }
                Diagnostics.shared.record(.info, "gesture.probe",
                    "r2: dump \(label): hit x=\(Int(x)) hit=\(chainNames.first ?? "?") chain: \(chainNames.joined(separator: " < "))")
            } else {
                Diagnostics.shared.record(.info, "gesture.probe",
                    "r2: dump \(label): hit x=\(Int(x)) hit=nil")
            }
        }
        let subviews = window.subviews.enumerated().prefix(20).map { index, subview in
            let frame = subview.frame
            return "[\(index)] \(String(describing: type(of: subview))) frame=(\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width))x\(Int(frame.height)))"
        }
        Diagnostics.shared.record(.info, "gesture.probe",
            "r2: dump \(label): windowSubviews count=\(window.subviews.count): \(subviews.joined(separator: " "))")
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
        installIsEnabledHook()
        installRecognizerHooks()
        installShouldBeginHook()
    }

    private nonisolated static func installIsEnabledHook() {
        guard let original = class_getInstanceMethod(UIGestureRecognizer.self, #selector(setter: UIGestureRecognizer.isEnabled)),
              let probe = class_getInstanceMethod(UIGestureRecognizer.self, #selector(UIGestureRecognizer.gestureProbe_setEnabled(_:))) else {
            Diagnostics.shared.record(.error, "gesture.probe", "hook install FAILED: setter method not found")
            return
        }
        method_exchangeImplementations(original, probe)
        Diagnostics.shared.record(.info, "gesture.probe", "hook installed on UIGestureRecognizer.isEnabled setter")
    }

    /// Round 2: touchesBegan + setState: on UIGestureRecognizer. Both probe
    /// bodies call the original implementation first, then record; the
    /// record path pre-filters to screen-edge recognizers before any work.
    private nonisolated static func installRecognizerHooks() {
        if let original = class_getInstanceMethod(UIGestureRecognizer.self, #selector(UIGestureRecognizer.touchesBegan(_:with:))),
           let probe = class_getInstanceMethod(UIGestureRecognizer.self, #selector(UIGestureRecognizer.gestureProbe_touchesBegan(_:with:))) {
            method_exchangeImplementations(original, probe)
            Diagnostics.shared.record(.info, "gesture.probe", "r2: hook installed on UIGestureRecognizer.touchesBegan")
        } else {
            Diagnostics.shared.record(.error, "gesture.probe", "r2: touchesBegan hook install FAILED: method not found")
        }
        if let original = class_getInstanceMethod(UIGestureRecognizer.self, NSSelectorFromString("setState:")),
           let probe = class_getInstanceMethod(UIGestureRecognizer.self, #selector(UIGestureRecognizer.gestureProbe_setState(_:))) {
            method_exchangeImplementations(original, probe)
            Diagnostics.shared.record(.info, "gesture.probe", "r2: hook installed on UIGestureRecognizer.setState:")
        } else {
            Diagnostics.shared.record(.error, "gesture.probe", "r2: setState: hook install FAILED: method not found")
        }
    }

    /// Round 2: the pop recognizer's delegate verdict. The delegate is an
    /// instance of the private _UINavigationInteractiveTransition; the shim's
    /// implementation is installed over the real gestureRecognizerShouldBegin:
    /// (method_setImplementation), with the original IMP saved and invoked
    /// from the shim, so the shim sees (and records) every verdict while
    /// returning it unchanged. If the class or the method cannot be found,
    /// the unavailability is logged and the dumps' delegateRespondsShouldBegin
    /// field carries what is knowable.
    private typealias ShouldBeginFunction = @convention(c) (AnyObject, Selector, UIGestureRecognizer) -> Bool
    private nonisolated(unsafe) static var originalShouldBegin: ShouldBeginFunction?

    private nonisolated static func installShouldBeginHook() {
        guard let cls = NSClassFromString("_UINavigationInteractiveTransition") ?? NSClassFromString("UINavigationInteractiveTransition") else {
            Diagnostics.shared.record(.warning, "gesture.probe",
                "r2: shouldBegin hook unavailable: _UINavigationInteractiveTransition class not found")
            return
        }
        guard let original = class_getInstanceMethod(cls, shouldBeginSelector) else {
            Diagnostics.shared.record(.warning, "gesture.probe",
                "r2: shouldBegin hook unavailable: gestureRecognizerShouldBegin: not implemented by \(String(describing: cls)) (protocol default would apply; a delegate veto is not observable at this hook)")
            return
        }
        guard let shimMethod = class_getInstanceMethod(GestureProbeShouldBeginShim.self, #selector(GestureProbeShouldBeginShim.gestureProbeShouldBegin(_:))) else {
            Diagnostics.shared.record(.error, "gesture.probe", "r2: shouldBegin hook install FAILED: shim method not found")
            return
        }
        originalShouldBegin = unsafeBitCast(method_getImplementation(original), to: ShouldBeginFunction.self)
        method_setImplementation(original, method_getImplementation(shimMethod))
        Diagnostics.shared.record(.info, "gesture.probe",
            "r2: hook installed on _UINavigationInteractiveTransition.gestureRecognizerShouldBegin:")
    }

    /// Invoked from the shim (running on a transition instance): calls the
    /// saved original gestureRecognizerShouldBegin: implementation.
    nonisolated static func runOriginalShouldBegin(_ delegate: AnyObject, _ recognizer: UIGestureRecognizer) -> Bool {
        stateLock.lock()
        let fn = originalShouldBegin
        stateLock.unlock()
        guard let fn else { return true }
        return fn(delegate, shouldBeginSelector, recognizer)
    }
}

/// Implementation donor for the shouldBegin swizzle: its method's IMP is
/// installed over _UINavigationInteractiveTransition's real
/// gestureRecognizerShouldBegin:. Running on a transition instance, it calls
/// the saved original implementation (see GestureProbe.runOriginalShouldBegin),
/// records the verdict, and returns it unchanged. Never instantiated.
private final class GestureProbeShouldBeginShim: NSObject {
    @objc func gestureProbeShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let result = GestureProbe.runOriginalShouldBegin(self, recognizer)
        GestureProbe.noteShouldBegin(recognizer: recognizer, result: result)
        return result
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

    /// After the exchange this body IS the original touchesBegan: calling it
    /// delivers the touches for real, then the probe records the arrival —
    /// but only for screen-edge recognizers (see noteTouches' pre-filter).
    @objc func gestureProbe_touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        gestureProbe_touchesBegan(touches, with: event)
        GestureProbe.noteTouches(recognizer: self, touches: touches)
    }

    /// After the exchange this body IS the original setState:: calling it
    /// performs the real transition, then the probe records the new state —
    /// again only for screen-edge recognizers.
    @objc func gestureProbe_setState(_ state: UIGestureRecognizer.State) {
        gestureProbe_setState(state)
        GestureProbe.noteState(recognizer: self, newState: state)
    }
}
#endif
