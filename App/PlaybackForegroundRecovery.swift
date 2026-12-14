import Foundation

/// Observe actual output after suspension. An old pixel buffer and a ready
/// decoder do not prove that either the picture or its input resumed.
struct PlaybackForegroundRecovery {
    enum Failure: Equatable { case video, connection }
    private var armed = false
    private var waitingSince: TimeInterval?
    private var lastOutputTime: Double?
    private var advancingSince: TimeInterval?
    private var lastAdvancedAt: TimeInterval?
    private var initialPosition: Double?

    mutating func begin(now: TimeInterval, outputTime: Double) {
        armed = true
        waitingSince = now
        lastOutputTime = outputTime.isFinite ? outputTime : nil
        advancingSince = nil; lastAdvancedAt = nil; initialPosition = nil
    }

    mutating func update(now: TimeInterval, active: Bool, ready: Bool, playing: Bool, seeking: Bool,
                         outputTime: Double, position: Double, bufferedPosition: Double) -> Failure? {
        guard armed else { return nil }
        guard active, playing, !seeking else {
            waitingSince = nil; lastOutputTime = nil; advancingSince = nil
            lastAdvancedAt = nil; initialPosition = nil
            return nil
        }
        if waitingSince == nil { waitingSince = now }
        if initialPosition == nil { initialPosition = position }
        if ready, outputTime.isFinite {
            if let previous = lastOutputTime, abs(outputTime - previous) > 0.001 {
                waitingSince = now
                if advancingSince == nil || lastAdvancedAt.map({ now - $0 > 2 }) == true { advancingSince = now }
                lastAdvancedAt = now
                if let advancingSince, now - advancingSince >= 5 {
                    armed = false
                    return nil
                }
            }
            lastOutputTime = outputTime
        }
        guard let waitingSince else { return nil }
        let outputHasInput = ready && (bufferedPosition > position + 0.5 || position > (initialPosition ?? position) + 0.5)
        let deadline = outputHasInput ? 12.0 : 25.0
        guard now - waitingSince >= deadline else { return nil }
        armed = false
        return outputHasInput ? .video : .connection
    }
}
