import Foundation

/// Emergency bound for compressed packets, independent of main-thread timers
/// and normal duration/byte buffering targets. Only the demux worker waits.
final class MEPlaybackPacketBudget: @unchecked Sendable {
    static let maximumBytes: Int64 = 128 * 1024 * 1024
    enum Admission { case allowed, interrupted, timedOut }

    private let condition = NSCondition()
    private let timeout: TimeInterval
    private var generation: UInt64 = 0
    private var pressure = false

    init(timeout: TimeInterval = 5) { self.timeout = timeout }

    var isUnderPressure: Bool {
        condition.lock()
        defer { condition.unlock() }
        return pressure
    }

    func acceptsPacket(size: Int) -> Bool { size >= 0 && Int64(size) <= Self.maximumBytes }

    func wait(queuedBytes: () -> Int64, isReading: () -> Bool) -> Admission {
        condition.lock()
        defer { condition.unlock() }
        let epoch = generation
        var deadline = Date().addingTimeInterval(timeout)
        var previousBytes: Int64?
        while true {
            guard generation == epoch, isReading() else { return .interrupted }
            let bytes = queuedBytes()
            guard bytes >= Self.maximumBytes else { return .allowed }
            // A large admitted packet can take several decode batches to
            // drain. Only actual byte progress extends the stall deadline.
            if let previousBytes, bytes < previousBytes { deadline = Date().addingTimeInterval(timeout) }
            previousBytes = bytes
            // Keep the readiness override until seek/close. Clearing it at the
            // threshold would toggle playback every time one packet drains.
            pressure = true
            guard Date() < deadline else { return .timedOut }
            _ = condition.wait(until: deadline)
        }
    }

    func wake() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    func reset() {
        condition.lock()
        generation &+= 1
        pressure = false
        condition.broadcast()
        condition.unlock()
    }
}
