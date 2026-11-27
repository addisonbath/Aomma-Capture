import ImageIO
import simd

/// How a keyframe is turned from the sensor's native landscape orientation so
/// that it is upright for the way the device is being held.
///
/// The image, depth map, intrinsics and camera pose are all turned together,
/// so a recorded frame stays self-consistent: the pose's x axis always points
/// right in the stored image and its y axis up.
public enum ImageRotation: String, Codable, Sendable {
    case none
    case clockwise
    case half
    case counterclockwise

    /// The rotation that puts world up (ARKit +Y) at the top of the stored
    /// image, from the camera-to-world transform. Unlike the interface
    /// orientation, this is right however the interface is locked.
    ///
    /// Nil when the camera looks within 15 degrees of straight up or down,
    /// where up in the image is ambiguous.
    public init?(gravityFrom transform: simd_float4x4) {
        // World up in camera axes (x right, y up, looking down -z).
        let up = SIMD3(transform.columns.0.y, transform.columns.1.y, transform.columns.2.y)
        guard abs(up.z) < cos(.pi / 12) else { return nil }
        // Each rotation turns a different camera axis into the stored image's up.
        if abs(up.y) >= abs(up.x) {
            self = up.y > 0 ? .none : .half
        } else {
            self = up.x > 0 ? .counterclockwise : .clockwise
        }
    }

    public var imageOrientation: CGImagePropertyOrientation {
        switch self {
        case .none: .up
        case .clockwise: .right
        case .half: .down
        case .counterclockwise: .left
        }
    }

    /// Size of an image after rotation.
    public func size(width: Int, height: Int) -> (width: Int, height: Int) {
        switch self {
        case .none, .half: (width, height)
        case .clockwise, .counterclockwise: (height, width)
        }
    }

    /// Intrinsics for the rotated image, given the unrotated image's size.
    public func intrinsics(_ k: simd_float3x3, width: Float, height: Float) -> simd_float3x3 {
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
    public func transform(_ t: simd_float4x4) -> simd_float4x4 {
        let angle: Float = switch self {
        case .none: 0
        case .clockwise: .pi / 2
        case .half: .pi
        case .counterclockwise: -.pi / 2
        }
        return t * simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
    }

    /// The pixel of the unrotated image that lands at (`x`, `y`) in the rotated one.
    public func sourcePixel(x: Int, y: Int, sourceWidth: Int, sourceHeight: Int) -> (x: Int, y: Int) {
        switch self {
        case .none: (x, y)
        case .clockwise: (y, sourceHeight - 1 - x)
        case .half: (sourceWidth - 1 - x, sourceHeight - 1 - y)
        case .counterclockwise: (sourceWidth - 1 - y, x)
        }
    }
}
