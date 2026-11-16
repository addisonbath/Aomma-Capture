import ImageIO
import simd
import UIKit

/// How a keyframe is turned from the sensor's native landscape orientation so
/// that it is upright for the way the device is being held.
///
/// The image, depth map, intrinsics and camera pose are all turned together,
/// so a recorded frame stays self-consistent: the pose's x axis always points
/// right in the stored image and its y axis up.
enum ImageRotation: Sendable {
    case none
    case clockwise
    case half
    case counterclockwise

    init(_ orientation: UIInterfaceOrientation) {
        switch orientation {
        case .portrait: self = .clockwise
        case .landscapeLeft: self = .half
        case .portraitUpsideDown: self = .counterclockwise
        default: self = .none
        }
    }

    var imageOrientation: CGImagePropertyOrientation {
        switch self {
        case .none: .up
        case .clockwise: .right
        case .half: .down
        case .counterclockwise: .left
        }
    }

    /// Size of an image after rotation.
    func size(width: Int, height: Int) -> (width: Int, height: Int) {
        switch self {
        case .none, .half: (width, height)
        case .clockwise, .counterclockwise: (height, width)
        }
    }

    /// Intrinsics for the rotated image, given the unrotated image's size.
    func intrinsics(_ k: simd_float3x3, width: Float, height: Float) -> simd_float3x3 {
        let (fx, fy, cx, cy) = (k.columns.0.x, k.columns.1.y, k.columns.2.x, k.columns.2.y)
        let (newFx, newFy, newCx, newCy): (Float, Float, Float, Float) = switch self {
        case .none: (fx, fy, cx, cy)
        case .clockwise: (fy, fx, height - cy, cx)
        case .half: (fx, fy, width - cx, height - cy)
        case .counterclockwise: (fy, fx, cy, width - cx)
        }
        return simd_float3x3(columns: ([newFx, 0, 0], [0, newFy, 0], [newCx, newCy, 1]))
    }

    /// Camera-to-world transform whose x and y axes follow the rotated image.
    func transform(_ t: simd_float4x4) -> simd_float4x4 {
        let angle: Float = switch self {
        case .none: 0
        case .clockwise: .pi / 2
        case .half: .pi
        case .counterclockwise: -.pi / 2
        }
        return t * simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
    }

    /// The pixel of the unrotated image that lands at (`x`, `y`) in the rotated one.
    func sourcePixel(x: Int, y: Int, sourceWidth: Int, sourceHeight: Int) -> (x: Int, y: Int) {
        switch self {
        case .none: (x, y)
        case .clockwise: (y, sourceHeight - 1 - x)
        case .half: (sourceWidth - 1 - x, sourceHeight - 1 - y)
        case .counterclockwise: (sourceWidth - 1 - y, x)
        }
    }
}
