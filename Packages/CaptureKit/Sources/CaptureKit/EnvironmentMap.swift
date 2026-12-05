import Foundation
import simd

/// A cube map read back from an environment probe: six square faces of linear
/// RGBA, in Metal's face order and layout.
///
/// Faces are +X, -X, +Y, -Y, +Z, -Z, each `size * size` texels, row-major from
/// the top-left. A direction picks its face by its largest component and the
/// texel by the other two, as in the Metal (and OpenGL, Direct3D) cube table.
public struct CubeMap: Sendable {
    public var size: Int
    public var faces: [[SIMD4<Float>]]

    public init(size: Int, faces: [[SIMD4<Float>]]) {
        precondition(faces.count == 6 && faces.allSatisfy { $0.count == size * size }, "six faces of size * size texels")
        self.size = size
        self.faces = faces
    }

    /// The face and its (s, t) in 0...1 that `direction` lands on; t runs down the face.
    public static func faceCoordinates(_ d: SIMD3<Float>) -> (face: Int, s: Float, t: Float) {
        let a = abs(d)
        let face: Int, major: Float, sc: Float, tc: Float
        if a.x >= a.y && a.x >= a.z {
            if d.x > 0 { (face, sc, tc) = (0, -d.z, -d.y) } else { (face, sc, tc) = (1, d.z, -d.y) }
            major = a.x
        } else if a.y >= a.z {
            if d.y > 0 { (face, sc, tc) = (2, d.x, d.z) } else { (face, sc, tc) = (3, d.x, -d.z) }
            major = a.y
        } else {
            if d.z > 0 { (face, sc, tc) = (4, d.x, -d.y) } else { (face, sc, tc) = (5, -d.x, -d.y) }
            major = a.z
        }
        return (face, (sc / major + 1) / 2, (tc / major + 1) / 2)
    }

    /// Bilinear sample within the face `direction` lands on, clamped at its edges.
    public func sample(_ direction: SIMD3<Float>) -> SIMD4<Float> {
        let (face, s, t) = Self.faceCoordinates(direction)
        let texels = faces[face]
        let x = min(max(s * Float(size) - 0.5, 0), Float(size - 1))
        let y = min(max(t * Float(size) - 0.5, 0), Float(size - 1))
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(x0 + 1, size - 1), y1 = min(y0 + 1, size - 1)
        let fx = x - Float(x0), fy = y - Float(y0)
        let top = texels[y0 * size + x0] * (1 - fx) + texels[y0 * size + x1] * fx
        let bottom = texels[y1 * size + x0] * (1 - fx) + texels[y1 * size + x1] * fx
        return top * (1 - fy) + bottom * fy
    }

    /// The direction at the centre of pixel (x, y) of a lat-long map `height`
    /// pixels high and twice as wide, in OpenEXR's convention, which UsdLux's
    /// `DomeLight` uses with +Y up: the left edge is longitude +pi, the right
    /// -pi, the top latitude +pi/2 (+Y); longitude 0 is +Z and pi/2 is +X.
    public static func latLongDirection(x: Int, y: Int, height: Int) -> SIMD3<Float> {
        let width = 2 * height
        let longitude = Float.pi - 2 * Float.pi * (Float(x) + 0.5) / Float(width)
        let latitude = Float.pi / 2 - Float.pi * (Float(y) + 0.5) / Float(height)
        return [cos(latitude) * sin(longitude), sin(latitude), cos(latitude) * cos(longitude)]
    }

    /// The map as a lat-long image `height` pixels high and twice as wide,
    /// row-major from the top-left; `rotation` turns map directions into
    /// cube-map directions.
    public func latLong(height: Int, rotation: simd_float3x3 = matrix_identity_float3x3) -> [SIMD4<Float>] {
        let width = 2 * height
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                pixels[y * width + x] = sample(rotation * Self.latLongDirection(x: x, y: y, height: height))
            }
        }
        return pixels
    }
}
