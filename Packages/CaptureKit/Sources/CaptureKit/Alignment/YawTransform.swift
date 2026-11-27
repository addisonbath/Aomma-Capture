import Foundation
import simd

/// A rigid transform between two gravity-aligned frames (+Y up in both): a turn
/// about +Y, then a translation. ARKit frames on iOS and visionOS are both
/// gravity-aligned, so aligning one to the other has these four unknowns, not six.
public struct YawTransform: Sendable, Equatable, Codable {
    /// Radians, counterclockwise about +Y seen from above.
    public var yaw: Float
    public var translation: SIMD3<Float>

    public static let identity = YawTransform(yaw: 0, translation: .zero)

    public init(yaw: Float, translation: SIMD3<Float>) {
        self.yaw = yaw
        self.translation = translation
    }

    /// The yaw and translation of `matrix`, ignoring any tilt it has.
    public init(_ matrix: simd_float4x4) {
        // Where the frame's x axis points, seen from above.
        yaw = atan2(-matrix.columns.0.z, matrix.columns.0.x)
        translation = matrix.position
    }

    public func rotate(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let (s, c) = (sin(yaw), cos(yaw))
        return SIMD3(c * v.x + s * v.z, v.y, -s * v.x + c * v.z)
    }

    public func apply(_ p: SIMD3<Float>) -> SIMD3<Float> {
        rotate(p) + translation
    }

    public var inverse: YawTransform {
        let back = YawTransform(yaw: -yaw, translation: .zero)
        return YawTransform(yaw: -yaw, translation: -back.rotate(translation))
    }

    /// `self` after `other`: applying the result is applying `other`, then `self`.
    public func composed(after other: YawTransform) -> YawTransform {
        YawTransform(yaw: yaw + other.yaw, translation: rotate(other.translation) + translation)
    }

    public var matrix: simd_float4x4 {
        var m = simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0]))
        m.columns.3 = SIMD4(translation, 1)
        return m
    }

    /// Yaw in degrees, in [-180, 180).
    public var yawDegrees: Float {
        var degrees = yaw * 180 / .pi
        degrees = degrees.truncatingRemainder(dividingBy: 360)
        if degrees >= 180 { degrees -= 360 }
        if degrees < -180 { degrees += 360 }
        return degrees
    }
}
