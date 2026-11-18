import ImageIO
import simd
import UIKit

/// How a keyframe is turned from the sensor's native landscape orientation so
/// that it is upright for the way the device is being held.
///
/// The image, depth map, intrinsics and camera pose are all turned together,
/// so a recorded frame stays self-consistent: the pose's x axis always points
/// right in the stored image and its y axis up.
enum ImageRotation: String, Codable, Sendable {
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

    /// The rotation that puts world up (ARKit +Y) at the top of the stored
    /// image, from the camera-to-world transform. Unlike the interface
    /// orientation, this is right however the interface is locked.
    ///
    /// Nil when the camera looks within 15 degrees of straight up or down,
    /// where up in the image is ambiguous.
    init?(gravityFrom transform: simd_float4x4) {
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

    /// The gravity-based rotation, or the interface orientation's when gravity is ambiguous.
    init(transform: simd_float4x4, orientation: UIInterfaceOrientation) {
        self = ImageRotation(gravityFrom: transform) ?? ImageRotation(orientation)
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

#if DEBUG
extension ImageRotation {
    /// Checks `init(gravityFrom:)` against hand-made camera poses. There is no
    /// test target, so this runs at launch in debug builds.
    static func selfCheck() {
        // Camera-to-world with the given camera axes expressed in world space.
        func pose(right: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
            let back = simd_cross(right, up)
            return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), [0, 0, 0, 1]))
        }
        func tiltedDown(_ t: simd_float4x4, degrees: Float) -> simd_float4x4 {
            // Pitch about the world axis that is the camera's horizontal one.
            let right = SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z)
            let up = SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z)
            let horizontal = abs(right.y) < abs(up.y) ? right : up
            return simd_float4x4(simd_quatf(angle: -degrees * .pi / 180, axis: simd_normalize(horizontal))) * t
        }
        let worldUp: SIMD3<Float> = [0, 1, 0]
        let east: SIMD3<Float> = [1, 0, 0]
        let cases: [(String, simd_float4x4, ImageRotation?)] = [
            // Sensor x along the long side: upright in portrait means sensor x points down.
            ("portrait", pose(right: -worldUp, up: east), .clockwise),
            ("portrait upside down", pose(right: worldUp, up: -east), .counterclockwise),
            ("landscape, sensor upright", pose(right: east, up: worldUp), ImageRotation.none),
            ("landscape, sensor upside down", pose(right: -east, up: -worldUp), .half),
            ("portrait tilted 30 down", tiltedDown(pose(right: -worldUp, up: east), degrees: 30), .clockwise),
            ("landscape tilted 30 down", tiltedDown(pose(right: east, up: worldUp), degrees: 30), ImageRotation.none),
            ("looking at the floor", tiltedDown(pose(right: east, up: worldUp), degrees: 85), nil),
            ("looking at the ceiling", tiltedDown(pose(right: east, up: worldUp), degrees: -80), nil),
        ]
        for (name, transform, expected) in cases {
            let rotation = ImageRotation(gravityFrom: transform)
            assert(rotation == expected, "ImageRotation(gravityFrom:) \(name): got \(String(describing: rotation)), expected \(String(describing: expected))")
            // The stored image's up axis must then point up in the world.
            if let rotation {
                assert(rotation.transform(transform).columns.1.y > 0.5, "ImageRotation(gravityFrom:) \(name): stored image is not upright")
            }
        }
    }
}
#endif
