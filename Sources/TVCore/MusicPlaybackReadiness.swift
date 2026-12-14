import Foundation

/// AVFoundation can scan an entire FLAC before its precise timeline becomes ready.
/// Keep that progressing preparation separate from a ready item's playback deadline.
/// `elapsed` comes from a monotonic clock owned by the current playback item.
public struct MusicPlaybackReadiness: Sendable {
    public enum Failure: String, Sendable {
        case preparationStalled = "audio preparation made no network progress"
        case preparationExpired = "audio preparation exceeded its total deadline"
        case playbackStalled = "ready audio did not begin playback"
    }

    private let allowsPreparation: Bool
    private let inactivityLimit: TimeInterval
    private let preparationLimit: TimeInterval
    private var lastProgress: TimeInterval = 0
    private var previousBytes: Int64
    private var playbackStarted: TimeInterval?

    public init(allowsPreparation: Bool, initialBytes: Int64 = 0,
                inactivityLimit: TimeInterval = 10, preparationLimit: TimeInterval = 120) {
        self.allowsPreparation = allowsPreparation
        self.previousBytes = max(0, initialBytes)
        self.inactivityLimit = inactivityLimit
        self.preparationLimit = preparationLimit
        playbackStarted = allowsPreparation ? nil : 0
    }

    public var isPreparing: Bool { allowsPreparation && playbackStarted == nil }

    public mutating func update(elapsed: TimeInterval, ready: Bool, transferredBytes: Int64) -> Failure? {
        if isPreparing {
            // The absolute limit is checked even if readiness arrives late.
            guard elapsed < preparationLimit else { return .preparationExpired }
            if ready {
                playbackStarted = elapsed
            } else {
                let bytes = max(0, transferredBytes)
                if bytes > previousBytes { lastProgress = elapsed }
                // A counter reset itself is not progress; subsequent bytes still count.
                previousBytes = bytes
                return elapsed - lastProgress >= inactivityLimit ? .preparationStalled : nil
            }
        }
        // Once ready, status changes and network bytes cannot reopen preparation.
        return elapsed - (playbackStarted ?? 0) >= inactivityLimit ? .playbackStalled : nil
    }
}
