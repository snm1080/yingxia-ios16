import Foundation

/// Build 105: main-actor task markers for tick-spike attribution.
/// Periodic main-thread work stamps a marker; when the watchdog sees a
/// >50 ms round trip it records the nearest preceding marker, and the
/// 10 s player.frames summary carries the top marker counts.
public enum SpikeMarks {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastName = "none"
    nonisolated(unsafe) private static var lastAt = 0.0
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    public static func mark(_ name: String) {
        lock.withLock { lastName = name; lastAt = ProcessInfo.processInfo.systemUptime }
    }

    /// Called by the watchdog on a >50 ms main-queue round trip.
    public static func noteSpike() {
        lock.withLock {
            let age = ProcessInfo.processInfo.systemUptime - lastAt
            let key = age < 1 ? lastName : "stale"
            counts[key, default: 0] += 1
        }
    }

    public static func consumeWindow() -> String {
        lock.withLock {
            defer { counts = [:] }
            if counts.isEmpty { return "spikeMarks=none" }
            let top = counts.sorted { $0.value > $1.value }.prefix(3)
                .map { "\($0.key):\($0.value)" }.joined(separator: ",")
            return "spikeMarks=\(top)"
        }
    }
}
