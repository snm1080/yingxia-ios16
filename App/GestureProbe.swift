#if os(iOS)
import UIKit
import ObjectiveC
import TVCore

/// Build 51/54/55 instrumentation ONLY: hunts whatever kills the detail page's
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
/// Round 3 (build 55) adds, all lines prefixed `r3:` — round 2 proved the
/// recogniser dies before its delegate's shouldBegin gate is ever consulted,
/// so the suspects are now a competing recogniser and the failure-
/// requirement adjudication traffic around the pop recogniser:
///  7. A recogniser census inside every dump: every view in the key window
///     (the window itself included) that carries gesture recognisers, each
///     recogniser listed with class, state, enabled flag and delegate class.
///  8. The transition delegate's three competition verdicts
///     (shouldRequireFailureOf / shouldBeRequiredToFailBy /
///     shouldRecognizeSimultaneouslyWith), recorded with both recognisers
///     and their views; verdicts are passed through untouched (see the
///     install notes for the not-implemented case).
///  9. Touch arrival on the pop recogniser's real class
///     (_UIParallaxTransitionPanGestureRecognizer — its touchesBegan
///     override never reached round 2's base-class hook), identified by
///     pointer against each stack's pop recogniser; plus translation /
///     velocity snapshots on the state hook when the pop recogniser fails.
/// 10. Per-dump geometry: the depth-2 stack's view frame/bounds/transform
///     and the scene's effectiveGeometry orientation.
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

    // Round-3 state.
    private nonisolated(unsafe) static var r3Count = 0
    private static let r3Limit = 400
    private nonisolated static let touchesBeganSelector = #selector(UIGestureRecognizer.touchesBegan(_:with:))
    private nonisolated static let requireFailureSelector = NSSelectorFromString("gestureRecognizer:shouldRequireFailureOfGestureRecognizer:")
    private nonisolated static let requiredToFailBySelector = NSSelectorFromString("gestureRecognizer:shouldBeRequiredToFailByGestureRecognizer:")
    private nonisolated static let simultaneousSelector = NSSelectorFromString("gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:")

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
        r3Count = 0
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
        // Round 3: when the recogniser dies, snapshot how far the pan had
        // actually travelled. Read here on the main actor (UIKit values are
        // main-actor isolated in this module); setState: fires during
        // main-thread gesture processing, so on the realistic path this
        // still reads the values before the recogniser resets.
        var panText = ""
        if newState == .failed || newState == .cancelled, let pan = recognizer as? UIPanGestureRecognizer {
            let translation = pan.translation(in: nil)
            let velocity = pan.velocity(in: nil)
            panText = String(format: " trans=(%.0f,%.0f) vel=(%.0f,%.0f)", translation.x, translation.y, velocity.x, velocity.y)
        }
        let level: LogLevel = (newState == .failed || newState == .cancelled) ? .warning : .info
        Diagnostics.shared.record(level, "gesture.probe",
            "r2: state pop nav=\(pointer(nav)) state=\(stateName(newState))(\(newState.rawValue))\(panText)\(eventTimeText())")
    }

    @MainActor private static func identifyAndLogShouldBegin(recognizer: UIGestureRecognizer, result: Bool) {
        guard let nav = findNav(for: recognizer) else { return }
        Diagnostics.shared.record(result ? .debug : .warning, "gesture.probe",
            "r2: shouldBegin pop nav=\(pointer(nav)) result=\(result)\(eventTimeText())")
    }

    // MARK: - Round 3: touches on the real pop class, competition verdicts

    /// The three delegate adjudications recorded by the competition hooks.
    enum CompetitionKind {
        case requireFailure, requiredToFailBy, simultaneous
        var label: String {
            switch self {
            case .requireFailure: return "shouldRequireFailureOf"
            case .requiredToFailBy: return "shouldBeRequiredToFailBy"
            case .simultaneous: return "shouldRecognizeSimultaneously"
            }
        }
    }

    /// Round-3 event gate: same shape as r2Gate, its own counter and cap.
    private nonisolated static func r3Gate() -> Bool {
        stateLock.lock()
        let isArmed = armed
        stateLock.unlock()
        guard isArmed else { return false }
        stateLock.lock()
        r3Count += 1
        let count = r3Count
        stateLock.unlock()
        guard count <= r3Limit else { return false }
        if count == r3Limit {
            Diagnostics.shared.record(.warning, "gesture.probe", "r3: event log cap reached, further r3 events not recorded")
        }
        return true
    }

    /// Called from the parallax-class touchesBegan shim, after the original
    /// implementation ran. No class pre-filter: that shim sits on the pop
    /// recogniser's own class only, and identification below is by pointer
    /// against each stack's pop recogniser (the round-2 screen-edge filter
    /// is exactly what starved the touch lines last round). The start point
    /// is read on the main actor, like round 2's touch path — UITouch
    /// locations are main-actor isolated in this module.
    nonisolated static func noteTouchesR3(recognizer: UIGestureRecognizer, touches: Set<UITouch>) {
        guard r3Gate() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLogTouchR3(recognizer: recognizer, touches: touches) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLogTouchR3(recognizer: recognizer, touches: touches) }
            }
        }
    }

    @MainActor private static func identifyAndLogTouchR3(recognizer: UIGestureRecognizer, touches: Set<UITouch>) {
        let nav = findNav(for: recognizer)
        let isParallax = String(describing: type(of: recognizer)) == "_UIParallaxTransitionPanGestureRecognizer"
        guard nav != nil || isParallax else { return }
        let point = touches.first.map { touch in
            let location = touch.location(in: nil)
            return String(format: "(%.0f,%.0f)", location.x, location.y)
        } ?? "nil"
        Diagnostics.shared.record(.info, "gesture.probe",
            "r3: touch pop nav=\(nav.map { pointer($0) } ?? "unmatched") recog=\(pointer(recognizer)) point=\(point)\(eventTimeText())")
    }

    /// Called synchronously from the competition shims, after the verdict is
    /// known. The shim has already returned that verdict to UIKit untouched;
    /// this only records it. All UIKit reads (the recognisers' views
    /// included) happen in the main-actor identification, as everywhere else
    /// in this probe.
    nonisolated static func noteCompetition(kind: CompetitionKind, recognizer: UIGestureRecognizer, other: UIGestureRecognizer, result: Bool) {
        guard r3Gate() else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { identifyAndLogCompetition(kind: kind, recognizer: recognizer, other: other, result: result) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { identifyAndLogCompetition(kind: kind, recognizer: recognizer, other: other, result: result) }
            }
        }
    }

    @MainActor private static func identifyAndLogCompetition(kind: CompetitionKind, recognizer: UIGestureRecognizer, other: UIGestureRecognizer, result: Bool) {
        let nav = findNav(for: recognizer)
        let isParallax = String(describing: type(of: recognizer)) == "_UIParallaxTransitionPanGestureRecognizer"
        guard nav != nil || isParallax else { return }
        let recogDesc = "\(String(describing: type(of: recognizer)))@\(recognizer.view.map { String(describing: type(of: $0)) } ?? "nil")"
        let otherDesc = "\(String(describing: type(of: other)))@\(other.view.map { String(describing: type(of: $0)) } ?? "nil")"
        Diagnostics.shared.record(result ? .info : .debug, "gesture.probe",
            "r3: competition \(kind.label) pop nav=\(nav.map { pointer($0) } ?? "unmatched") recog=\(recogDesc) other=\(otherDesc) result=\(result)\(eventTimeText())")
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
        // Round 3 geometry: the depth-2 stack's view geometry (a stuck
        // transform or frame left by the rotation round-trip would poison
        // the recogniser's internal maths while every round-2 field reads
        // clean) and the scene's effective-geometry orientation.
        let sceneOrientation = window.windowScene.map { orientationName($0.effectiveGeometry.interfaceOrientation) } ?? "unavailable"
        if let nav2 = navs.first(where: { $0.viewControllers.count == 2 }), let view2 = nav2.viewIfLoaded {
            let frame = view2.frame
            let bounds = view2.bounds
            let transform = view2.transform
            Diagnostics.shared.record(.info, "gesture.probe",
                "r3: dump \(label): geometry nav2=\(pointer(nav2)) "
                + "frame=(\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width))x\(Int(frame.height))) "
                + "bounds=(\(Int(bounds.origin.x)),\(Int(bounds.origin.y)),\(Int(bounds.width))x\(Int(bounds.height))) "
                + String(format: "transform=(%.2f,%.2f,%.2f,%.2f,%.1f,%.1f)", transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty)
                + " sceneOrientation=\(sceneOrientation)")
        } else {
            Diagnostics.shared.record(.info, "gesture.probe",
                "r3: dump \(label): geometry nav2=none sceneOrientation=\(sceneOrientation)")
        }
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
        // Round 3 recogniser census: every view in the window — the window
        // itself first, then the hierarchy (which contains the root hosting
        // view and every stack's view) — that carries recognisers. A player
        // pan recogniser left attached to a surviving view after a landscape
        // dismissal shows up here as an extra entry versus the baseline
        // census. Census lines are dump lines: they do not consume the
        // per-cycle event caps, but each dump's census is itself capped so a
        // pathological hierarchy cannot flood the Diagnostics ring.
        var censusCount = 0
        let censusCap = 150
        func census(_ view: UIView, depth: Int) {
            if let recognizers = view.gestureRecognizers, !recognizers.isEmpty {
                if censusCount < censusCap {
                    let entries = recognizers.map { recognizer in
                        "\(String(describing: type(of: recognizer)))(state=\(stateName(recognizer.state)),en=\(recognizer.isEnabled ? 1 : 0),del=\(recognizer.delegate.map { String(describing: type(of: $0)) } ?? "nil"))"
                    }
                    Diagnostics.shared.record(.info, "gesture.probe",
                        "r3: census \(label): \(String(describing: type(of: view)))@\(shortPointer(view)) [\(entries.joined(separator: ", "))]")
                } else if censusCount == censusCap {
                    Diagnostics.shared.record(.warning, "gesture.probe",
                        "r3: census \(label): truncated at \(censusCap) view lines")
                }
                censusCount += 1
            }
            guard depth < 48 else { return }
            for subview in view.subviews { census(subview, depth: depth + 1) }
        }
        census(window, depth: 0)
    }

    // MARK: - Identities

    private nonisolated static func pointer(_ object: AnyObject) -> String {
        String(describing: Unmanaged.passUnretained(object).toOpaque())
    }

    /// Last 6 hex digits of the pointer — enough to tell views apart inside
    /// one census without drowning the line.
    private nonisolated static func shortPointer(_ object: AnyObject) -> String {
        String(pointer(object).suffix(6))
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
        installParallaxTouchHook()
        installCompetitionHooks()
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

    // MARK: - Round 3 hook installation

    private typealias TouchesBeganFunction = @convention(c) (AnyObject, Selector, NSSet, UIEvent) -> Void
    private nonisolated(unsafe) static var originalParallaxTouchesBegan: TouchesBeganFunction?

    /// Round 3: touchesBegan on the pop recogniser's real class. Round 2's
    /// base-class swizzle never saw the pop recogniser's touches — the
    /// private parallax subclass overrides touchesBegan and does not reach
    /// the base implementation. If (and only if) the subclass carries a
    /// distinct override, its IMP is replaced by the shim's, with the
    /// original saved and invoked first from the shim: delivery semantics
    /// untouched, arrival recorded afterwards. When the subclass merely
    /// inherits the base implementation, the base-class hook already covers
    /// it and nothing is installed here.
    private nonisolated static func installParallaxTouchHook() {
        guard let cls = NSClassFromString("_UIParallaxTransitionPanGestureRecognizer") else {
            Diagnostics.shared.record(.warning, "gesture.probe",
                "r3: parallax touchesBegan hook unavailable: _UIParallaxTransitionPanGestureRecognizer class not found")
            return
        }
        guard let baseMethod = class_getInstanceMethod(UIGestureRecognizer.self, touchesBeganSelector),
              let subMethod = class_getInstanceMethod(cls, touchesBeganSelector) else {
            Diagnostics.shared.record(.error, "gesture.probe", "r3: parallax touchesBegan hook install FAILED: method not found")
            return
        }
        guard method_getImplementation(subMethod) != method_getImplementation(baseMethod) else {
            Diagnostics.shared.record(.info, "gesture.probe",
                "r3: parallax touchesBegan hook: no distinct subclass override (inherits the base implementation); base-class hook path applies")
            return
        }
        guard let shimMethod = class_getInstanceMethod(GestureProbeParallaxTouchShim.self, #selector(GestureProbeParallaxTouchShim.gestureProbeParallax_touchesBegan(_:with:))) else {
            Diagnostics.shared.record(.error, "gesture.probe", "r3: parallax touchesBegan hook install FAILED: shim method not found")
            return
        }
        originalParallaxTouchesBegan = unsafeBitCast(method_getImplementation(subMethod), to: TouchesBeganFunction.self)
        method_setImplementation(subMethod, method_getImplementation(shimMethod))
        Diagnostics.shared.record(.info, "gesture.probe",
            "r3: hook installed on _UIParallaxTransitionPanGestureRecognizer.touchesBegan")
    }

    /// Invoked from the parallax shim (running on the recogniser instance):
    /// calls the saved original touchesBegan implementation.
    nonisolated static func runOriginalParallaxTouchesBegan(_ recognizer: AnyObject, _ touches: Set<UITouch>, _ event: UIEvent) {
        stateLock.lock()
        let fn = originalParallaxTouchesBegan
        stateLock.unlock()
        fn?(recognizer, touchesBeganSelector, touches as NSSet, event)
    }

    private typealias CompetitionFunction = @convention(c) (AnyObject, Selector, UIGestureRecognizer, UIGestureRecognizer) -> Bool
    private nonisolated(unsafe) static var originalRequireFailure: CompetitionFunction?
    private nonisolated(unsafe) static var originalRequiredToFailBy: CompetitionFunction?
    private nonisolated(unsafe) static var originalSimultaneous: CompetitionFunction?

    /// Round 3: the transition delegate's competition verdicts, installed
    /// with the same IMP technique as shouldBegin. Where the delegate class
    /// implements a callback, the shim invokes the saved original and
    /// returns its verdict untouched. Where it does not implement one,
    /// UIKit's verdict is the protocol default (NO); a default-NO shim is
    /// added so the consultation itself becomes observable — the verdict
    /// UIKit receives is NO either way, so adjudication cannot change.
    private nonisolated static func installCompetitionHooks() {
        guard let cls = NSClassFromString("_UINavigationInteractiveTransition") ?? NSClassFromString("UINavigationInteractiveTransition") else {
            Diagnostics.shared.record(.warning, "gesture.probe",
                "r3: competition hooks unavailable: _UINavigationInteractiveTransition class not found")
            return
        }
        installCompetitionHook(cls: cls, kind: .requireFailure, selector: requireFailureSelector,
                               shimSelector: #selector(GestureProbeCompetitionShim.gestureProbe_shouldRequireFailureOf(_:_:)))
        installCompetitionHook(cls: cls, kind: .requiredToFailBy, selector: requiredToFailBySelector,
                               shimSelector: #selector(GestureProbeCompetitionShim.gestureProbe_shouldBeRequiredToFailBy(_:_:)))
        installCompetitionHook(cls: cls, kind: .simultaneous, selector: simultaneousSelector,
                               shimSelector: #selector(GestureProbeCompetitionShim.gestureProbe_shouldRecognizeSimultaneously(_:_:)))
    }

    private nonisolated static func installCompetitionHook(cls: AnyClass, kind: CompetitionKind, selector: Selector, shimSelector: Selector) {
        let selectorName = NSStringFromSelector(selector)
        guard let shimMethod = class_getInstanceMethod(GestureProbeCompetitionShim.self, shimSelector) else {
            Diagnostics.shared.record(.error, "gesture.probe", "r3: competition hook install FAILED (\(selectorName)): shim method not found")
            return
        }
        let shimIMP = method_getImplementation(shimMethod)
        if let original = class_getInstanceMethod(cls, selector) {
            setOriginalCompetition(kind, unsafeBitCast(method_getImplementation(original), to: CompetitionFunction.self))
            method_setImplementation(original, shimIMP)
            Diagnostics.shared.record(.info, "gesture.probe",
                "r3: hook installed on _UINavigationInteractiveTransition.\(selectorName)")
        } else {
            let added = class_addMethod(cls, selector, shimIMP, "B32@0:8@16@24")
            Diagnostics.shared.record(.warning, "gesture.probe",
                "r3: competition hook: \(selectorName) not implemented by delegate class; default-NO shim \(added ? "added" : "add FAILED"), verdict unchanged")
        }
    }

    private nonisolated static func setOriginalCompetition(_ kind: CompetitionKind, _ fn: CompetitionFunction) {
        stateLock.lock()
        switch kind {
        case .requireFailure: originalRequireFailure = fn
        case .requiredToFailBy: originalRequiredToFailBy = fn
        case .simultaneous: originalSimultaneous = fn
        }
        stateLock.unlock()
    }

    /// Invoked from the competition shims (running on a transition
    /// instance): the saved original verdict, or the protocol default NO
    /// when the delegate class never implemented the callback.
    nonisolated static func runOriginalCompetition(_ kind: CompetitionKind, _ delegate: AnyObject, _ recognizer: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        stateLock.lock()
        let fn: CompetitionFunction?
        let selector: Selector
        switch kind {
        case .requireFailure: fn = originalRequireFailure; selector = requireFailureSelector
        case .requiredToFailBy: fn = originalRequiredToFailBy; selector = requiredToFailBySelector
        case .simultaneous: fn = originalSimultaneous; selector = simultaneousSelector
        }
        stateLock.unlock()
        guard let fn else { return false }
        return fn(delegate, selector, recognizer, other)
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

/// Implementation donor for the round-3 touchesBegan hook: its method's IMP
/// is installed over _UIParallaxTransitionPanGestureRecognizer's own
/// touchesBegan override. Running on the recogniser instance, it invokes
/// the saved original first (touch delivery untouched), then records the
/// arrival. Never instantiated.
private final class GestureProbeParallaxTouchShim: NSObject {
    @objc func gestureProbeParallax_touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        GestureProbe.runOriginalParallaxTouchesBegan(self, touches, event)
        // This IMP is only ever installed on the parallax recogniser class,
        // so the instance behind `self` IS the recogniser.
        let recognizer = unsafeBitCast(self, to: UIGestureRecognizer.self)
        GestureProbe.noteTouchesR3(recognizer: recognizer, touches: touches)
    }
}

/// Implementation donor for the round-3 competition hooks: one method per
/// delegate adjudication, each IMP installed over (or, when the delegate
/// class never implemented the callback, added to)
/// _UINavigationInteractiveTransition. Running on the transition instance,
/// each invokes the saved original — or returns the protocol default NO
/// when there was no original — records the verdict, and returns it
/// unchanged. Never instantiated.
private final class GestureProbeCompetitionShim: NSObject {
    @objc func gestureProbe_shouldRequireFailureOf(_ recognizer: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        let result = GestureProbe.runOriginalCompetition(.requireFailure, self, recognizer, other)
        GestureProbe.noteCompetition(kind: .requireFailure, recognizer: recognizer, other: other, result: result)
        return result
    }

    @objc func gestureProbe_shouldBeRequiredToFailBy(_ recognizer: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        let result = GestureProbe.runOriginalCompetition(.requiredToFailBy, self, recognizer, other)
        GestureProbe.noteCompetition(kind: .requiredToFailBy, recognizer: recognizer, other: other, result: result)
        return result
    }

    @objc func gestureProbe_shouldRecognizeSimultaneously(_ recognizer: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        let result = GestureProbe.runOriginalCompetition(.simultaneous, self, recognizer, other)
        GestureProbe.noteCompetition(kind: .simultaneous, recognizer: recognizer, other: other, result: result)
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
