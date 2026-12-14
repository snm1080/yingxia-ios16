import Foundation

/// Owned by the native reader and its synchronous interrupt callback.
/// AVIO can read many bytes during a seek without yielding any AVPacket.
final class DolbyVisionIOProgress {
    let totalDeadline: TimeInterval
    private var previousBytes: Int64
    private var idleInterval: TimeInterval = 0
    private var idleDeadline: TimeInterval

    init(now: TimeInterval, bytesRead: Int64, maximumDuration: TimeInterval = 45) {
        totalDeadline = now + maximumDuration
        idleDeadline = now
        previousBytes = bytesRead
    }

    func beginRead(idleInterval: TimeInterval, now: TimeInterval, bytesRead: Int64) -> TimeInterval {
        self.idleInterval = idleInterval
        previousBytes = bytesRead
        idleDeadline = min(totalDeadline, now + idleInterval)
        return idleDeadline
    }

    func deadline(now: TimeInterval, bytesRead: Int64) -> TimeInterval {
        // A replacement AVIO counter can restart at zero. That reset alone
        // supplies no input; only subsequently increasing bytes extend idle.
        if bytesRead > previousBytes {
            idleDeadline = min(totalDeadline, now + idleInterval)
        }
        previousBytes = bytesRead
        return idleDeadline
    }
}
