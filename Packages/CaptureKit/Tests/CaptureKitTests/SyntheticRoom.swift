import CaptureKit
import simd

/// Meshes of made-up rooms for testing alignment.
enum SyntheticRoom {
    /// A flat rectangle from `origin` along `u` and `v`, as a grid of triangles about `spacing` apart,
    /// facing `u × v`.
    static func quad(_ origin: SIMD3<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>, spacing: Float = 0.05, surface: SurfaceClass) -> MeshChunk {
        let nu = max(1, Int(simd_length(u) / spacing))
        let nv = max(1, Int(simd_length(v) / spacing))
        var points: [SIMD3<Float>] = []
        for j in 0...nv {
            for i in 0...nu {
                points.append(origin + u * Float(i) / Float(nu) + v * Float(j) / Float(nv))
            }
        }
        var indices: [UInt32] = []
        for j in 0..<nv {
            for i in 0..<nu {
                let a = UInt32(j * (nu + 1) + i)
                let b = a + 1
                let c = a + UInt32(nu + 1)
                let d = c + 1
                indices += [a, b, d, a, d, c]
            }
        }
        return MeshChunk(points: points, indices: indices, classifications: Array(repeating: surface.rawValue, count: indices.count / 3))
    }

    /// An L-shaped room (no symmetry), 6 m by 5 m with a 3 m by 2 m corner cut out,
    /// 2.5 m high, floor at `floor`, plus a table. Walls face inwards.
    static func lShaped(floor: Float = 0) -> [MeshChunk] {
        let h: Float = 2.5
        let up = SIMD3<Float>(0, h, 0)
        // Outline, counterclockwise seen from above (x right, z towards the viewer): inward normals
        // come from walls traced so that (edge × up) points inside.
        let outline: [SIMD2<Float>] = [[0, 0], [0, 5], [6, 5], [6, 2], [3, 2], [3, 0]]
        var chunks: [MeshChunk] = []
        for i in outline.indices {
            let a = outline[i]
            let b = outline[(i + 1) % outline.count]
            let start = SIMD3(a.x, floor, a.y)
            let edge = SIMD3(b.x - a.x, 0, b.y - a.y)
            chunks.append(quad(start, edge, up, surface: .wall))
        }
        // Floor in two rectangles, facing up: u × v = up means u along z, v along x.
        chunks.append(quad([0, floor, 0], [0, 0, 5], [3, 0, 0], surface: .floor))
        chunks.append(quad([3, floor, 2], [0, 0, 3], [3, 0, 0], surface: .floor))
        // A table top at 0.75 m.
        chunks.append(quad([1, floor + 0.75, 3], [0, 0, 1], [1.5, 0, 0], surface: .table))
        return chunks
    }
}
