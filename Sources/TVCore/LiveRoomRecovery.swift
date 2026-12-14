import Foundation

/// Consecutive failures share one budget. A replacement input earns a new
/// budget only after actual sustained output, so periodic signed-URL expiry
/// can recover for hours without letting an offline room loop forever.
public struct LiveRoomRecovery: Sendable {
    private var attempts = 0
    private var creditedInput: UUID?
    public init() {}

    public mutating func delay(input: UUID, stableOutput: Bool) -> Duration? {
        if stableOutput, creditedInput != input {
            creditedInput = input
            attempts = 0
        }
        let delays: [Duration] = [.seconds(1), .seconds(3), .seconds(8)]
        guard attempts < delays.count else { return nil }
        defer { attempts += 1 }
        return delays[attempts]
    }
}
