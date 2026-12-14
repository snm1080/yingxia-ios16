import Foundation
import CoreGraphics

/// Selects the paragraph crossing the viewport's top; nearby visible text is the fallback
/// while a heading or padding occupies that point. Distant retained lazy rows cannot win.
public enum NovelReadingProgress {
    public static func topLine(in frames: [String: CGRect], viewport: CGFloat) -> String? {
        var visible: [(key: String, value: CGRect)] = []
        for (key, frame) in frames {
            guard frame.minY.isFinite, frame.height.isFinite, frame.height > 0, frame.maxY > 0, frame.minY < viewport else { continue }
            visible.append((key, frame))
        }
        return visible.min { a, b in
            let distanceA = a.value.minY <= 0 ? 0 : a.value.minY
            let distanceB = b.value.minY <= 0 ? 0 : b.value.minY
            if distanceA != distanceB { return distanceA < distanceB }
            if a.value.minY != b.value.minY { return a.value.minY > b.value.minY }
            return a.key < b.key
        }?.key
    }
}
