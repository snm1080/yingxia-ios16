import Foundation

/// The buffer-capacity callback and demux thread share this predicate. Changing
/// it and waiting use one mutex, so a resume/seek/close cannot precede a stale
/// wait and leave the reader asleep after the last signal.
final class MEPlaybackReadState: @unchecked Sendable {
    private let condition = NSCondition()
    private var state = MESourceState.idle

    var value: MESourceState {
        condition.lock()
        defer { condition.unlock() }
        return state
    }

    /// An item owns one input lifetime. A late open/seek/read result must not
    /// revive its reader after shutdown has interrupted I/O and queued close.
    @discardableResult func set(_ value: MESourceState) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard state != .closed else { return false }
        state = value
        condition.broadcast()
        return true
    }

    @discardableResult func transition(from old: MESourceState, to value: MESourceState,
                                       when predicate: () -> Bool = { true },
                                       preparing: () -> Void = {}) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard state != .closed, state == old, predicate() else { return false }
        preparing()
        state = value
        condition.broadcast()
        return true
    }

    func waitWhilePaused() {
        condition.lock()
        defer { condition.unlock() }
        while state == .paused { condition.wait() }
    }

    /// Accept related transport states in a single critical section. Chaining
    /// separate comparisons can reject a valid seek when capacity resumes the
    /// reader between them. The old state decides whether to restart EOF input.
    @discardableResult func transition(from allowed: [MESourceState], to value: MESourceState,
                                       when predicate: () -> Bool = { true },
                                       preparing: (MESourceState) -> Void) -> MESourceState? {
        condition.lock()
        defer { condition.unlock() }
        guard state != .closed, allowed.contains(state), predicate() else { return nil }
        let previous = state
        preparing(previous)
        state = value
        condition.broadcast()
        return previous
    }
}
