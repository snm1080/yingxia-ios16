import Foundation
import CoreGraphics

/// Concrete preview geometry keeps a short control-row proposal from squeezing
/// an image. The origin is measured in the progress track's own coordinates.
public enum PlaybackThumbnailLayout {
    public static func size(imageWidth: Int, imageHeight: Int, availableWidth: CGFloat,
                            maximumWidth: CGFloat = 196, maximumHeight: CGFloat = 132) -> CGSize {
        guard availableWidth.isFinite, availableWidth > 0, maximumWidth.isFinite, maximumWidth > 0,
              maximumHeight.isFinite, maximumHeight > 0 else { return .zero }
        let aspect = imageWidth > 0 && imageHeight > 0 ? CGFloat(imageWidth) / CGFloat(imageHeight) : 16 / 9
        let width = min(availableWidth, maximumWidth, maximumHeight * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    /// The track's local origin is the top of its full 44-point touch target.
    /// The preview's bottom stays another 10 points above that target while dragging.
    public static func previewRect(imageWidth: Int, imageHeight: Int, trackWidth: CGFloat,
                                   spaceAboveTrack: CGFloat, progress: Double) -> CGRect {
        let clearance: CGFloat = 10
        let topInset: CGFloat = 6
        guard spaceAboveTrack.isFinite, progress.isFinite else { return .zero }
        let size = size(imageWidth: imageWidth, imageHeight: imageHeight, availableWidth: trackWidth,
                        maximumHeight: min(132, spaceAboveTrack - clearance - topInset))
        guard size.width > 0, size.height > 0 else { return .zero }
        return CGRect(x: origin(trackWidth: trackWidth, imageWidth: size.width, progress: progress),
                      y: -clearance - size.height, width: size.width, height: size.height)
    }

    public static func origin(trackWidth: CGFloat, imageWidth: CGFloat, progress: Double) -> CGFloat {
        guard trackWidth.isFinite, imageWidth.isFinite, progress.isFinite, trackWidth > 0, imageWidth > 0 else { return 0 }
        let x = trackWidth * CGFloat(min(1, max(0, progress)))
        return min(max(0, x - imageWidth / 2), max(0, trackWidth - imageWidth))
    }
}
