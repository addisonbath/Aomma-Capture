import Foundation
import simd

/// Where a recorded pose (a keyframe's or a shot's) came from.
public enum PoseSource: String, Codable, Sendable {
    /// Corrected by an anchor placed when it was taken, read when the session
    /// ended, so the pose is in ARKit's final world map.
    case anchor
    /// The camera pose at the moment it was taken.
    case capture
}

/// How far a pose moved between the moment it was taken and the session's
/// final world map: written per keyframe and per shot.
public struct PoseCorrection: Codable, Sendable, Equatable {
    /// Distance the camera position moved, in centimetres.
    public var translationCm: Float
    /// Angle the camera turned, in degrees.
    public var rotationDegrees: Float

    public init(translationCm: Float, rotationDegrees: Float) {
        self.translationCm = translationCm
        self.rotationDegrees = rotationDegrees
    }
}

/// A world-side correction: the change ARKit made to an anchor's pose after
/// it was placed. ARKit keeps anchors in step with its world map as it refines
/// it, so applying the same change to a pose taken next to the anchor puts that
/// pose in the final map too.
///
/// The correction multiplies from the left (in world space), so it commutes
/// with a camera-side rotation such as `ImageRotation.transform`: it can be
/// applied to a stored, already rotated pose.
public struct AnchorCorrection: Sendable {
    public var world: simd_float4x4

    public init(world: simd_float4x4) {
        self.world = world
    }

    /// The correction that takes an anchor from where it was placed to where it is now.
    public init(placed: simd_float4x4, now: simd_float4x4) {
        world = now * placed.inverse
    }

    public func apply(_ pose: simd_float4x4) -> simd_float4x4 {
        world * pose
    }

    /// How far `pose` moves under this correction.
    public func movement(of pose: simd_float4x4) -> PoseCorrection {
        let moved = apply(pose)
        let translation = simd_distance(moved.position, pose.position)
        let rotation = simd_quatf(simd_float3x3(
            SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
            SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
            SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z)
        ))
        // The angle of a unit quaternion, folded into 0...180 degrees.
        let angle = 2 * acos(min(1, abs(rotation.normalized.real)))
        return PoseCorrection(translationCm: translation * 100, rotationDegrees: angle * 180 / .pi)
    }

    /// The index in `times` (ascending) nearest to `time`, or nil if `times` is empty.
    public static func nearestIndex(to time: TimeInterval, in times: [TimeInterval]) -> Int? {
        guard !times.isEmpty else { return nil }
        var low = 0
        var high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        if low == times.count { return low - 1 }
        if low > 0, time - times[low - 1] <= times[low] - time { return low - 1 }
        return low
    }
}
