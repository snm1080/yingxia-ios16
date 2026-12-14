#if os(iOS)
import UIKit
import QuartzCore

/// Settle the native renderer's constrained display views in the same layout
/// pass as the viewport, including a surface returning from Picture in Picture.
@MainActor enum PlayerSurfaceLayout {
    /// CoreAnimation must not blend the bright outer row of a picture across
    /// a fractional pixel into the black matte. Round both edges, so changing
    /// ratios never accumulates an extra half-pixel from a rounded size.
    static func pixelAligned(_ frame: CGRect, scale: CGFloat) -> CGRect {
        guard scale.isFinite, scale > 0, frame.minX.isFinite, frame.minY.isFinite,
              frame.maxX.isFinite, frame.maxY.isFinite,
              frame.width > 0, frame.height > 0 else { return frame }
        let left = (frame.minX * scale).rounded()
        let top = (frame.minY * scale).rounded()
        let right = max(left + 1, (frame.maxX * scale).rounded())
        let bottom = max(top + 1, (frame.maxY * scale).rounded())
        return CGRect(x: left / scale, y: top / scale,
                      width: (right - left) / scale, height: (bottom - top) / scale)
    }

    static func apply(frame: CGRect, to picture: UIView) {
        guard frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0 else { return }
        let bounds = CGRect(origin: .zero, size: frame.size)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            // UIKit's frame setter is undefined while a view has a transform.
            // The renderer owns that transform; update its local geometry only.
            if picture.bounds != bounds { picture.bounds = bounds }
            if picture.center != center { picture.center = center }
            // MetalPlayView pins its Metal/display-layer children with AutoLayout.
            // A resized parent alone leaves those children at the previous size.
            picture.layoutIfNeeded()
        }
    }
}
#endif
