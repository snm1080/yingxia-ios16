import Foundation

/// A picture pan accumulates only new finger movement. Changing speed never
/// remaps the distance already travelled, and reversing at an edge responds
/// immediately because overshoot is discarded after every sample.
public struct PictureSeekSession: Sendable {
    public private(set) var target: Double
    private var previousTranslation = 0.0

    public init(position: Double) {
        target = position.isFinite ? max(0, position) : 0
    }

    /// Translation and velocity use the same screen-point coordinate space.
    /// This applies to the picture only; the progress bar owns its own mapping.
    @discardableResult public mutating func update(translation: Double, velocity: Double,
                                                  width: Double, duration: Double) -> Double {
        let delta = translation - previousTranslation
        if translation.isFinite { previousTranslation = translation }
        guard duration.isFinite, duration > 0 else { target = 0; return target }
        target = min(target, duration)
        guard width.isFinite, width > 0, delta.isFinite, delta != 0 else { return target }

        // UIKit's velocity can briefly retain the old direction as the finger
        // turns. Such correction uses precise gain, never lingering fast gain.
        let agrees = velocity.isFinite && (delta > 0) == (velocity > 0)
        let speed = agrees ? abs(velocity) / width : 0
        let precise = min(duration, 60)
        let ordinary = min(duration, 180)
        let fast = min(duration, max(600, min(1800, duration / 6)))
        let span: Double
        if speed <= 0.3 {
            span = precise + (ordinary - precise) * Self.blend(speed / 0.3)
        } else {
            span = ordinary + (fast - ordinary) * Self.blend((speed - 0.3) / 1.5)
        }
        target = min(duration, max(0, target + delta / width * span))
        return target
    }

    private static func blend(_ value: Double) -> Double {
        let x = min(1, max(0, value))
        return x * x * (3 - 2 * x)
    }
}
