import Foundation

/// Shared, finite gesture decisions. Tracking stays local to each component;
/// only its committed endpoint is published to the rest of the page.
enum LocalCardMotion {
    static func dragProgress(origin: Double, translation: Double, travel: Double) -> Double {
        guard origin.isFinite, translation.isFinite, travel.isFinite, travel > 1 else {
            return origin.isFinite ? min(1, max(0, origin)) : 0
        }
        return min(1, max(0, origin + translation / travel))
    }
    static func expandedAfterRelease(progress: Double, velocity: Double, wasExpanded: Bool) -> Bool {
        guard progress.isFinite, velocity.isFinite else { return wasExpanded }
        if velocity > 500 { return true }
        if velocity < -500 { return false }
        return progress >= 0.5
    }

    static func relativeVelocity(_ velocity: Double, remaining: Double) -> Double {
        guard velocity.isFinite, remaining.isFinite, abs(remaining) > 1 else { return 0 }
        return velocity / remaining
    }

    /// UIScrollView-style resistance, bounded by the available dimension.
    static func rubberband(_ distance: Double, dimension: Double) -> Double {
        guard distance.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let magnitude = abs(distance)
        let result = dimension * (1 - 1 / (magnitude * 0.55 / dimension + 1))
        return distance < 0 ? -result : result
    }

    /// Capture an already resisted presentation value without applying the
    /// resistance twice on the first sample of a new gesture.
    static func unresisted(_ displayed: Double, dimension: Double) -> Double {
        guard displayed.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let magnitude = min(abs(displayed), dimension.nextDown)
        let result = magnitude * dimension / (0.55 * (dimension - magnitude))
        return displayed < 0 ? -result : result
    }
}

/// An animation sample, not observable state: interpolation never publishes a
/// frame clock into the page. AnimatableData and gesture callbacks may access it
/// on different threads, so the tiny storage is protected independently.
final class LocalCardPresentation: @unchecked Sendable {
    private let lock = NSLock()
    private var progress = 0.0
    var value: Double { lock.withLock { progress } }
    func record(_ value: Double) {
        guard value.isFinite else { return }
        lock.withLock { progress = min(1, max(0, value)) }
    }
}
