import simd

/// Points hashed into cubic cells, for nearest-neighbour queries within a radius
/// no larger than the cell size.
public struct VoxelGrid: Sendable {
    public let cellSize: Float
    public let points: [SIMD3<Float>]
    private var cells: [SIMD3<Int32>: [Int32]] = [:]

    public init(points: [SIMD3<Float>], cellSize: Float) {
        self.cellSize = cellSize
        self.points = points
        cells.reserveCapacity(points.count / 4)
        for (index, point) in points.enumerated() {
            cells[key(point), default: []].append(Int32(index))
        }
    }

    private func key(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>((p / cellSize).rounded(.down))
    }

    /// The nearest point within `radius` (at most `cellSize`) of `p`: its index and squared distance.
    public func nearest(to p: SIMD3<Float>, within radius: Float) -> (index: Int, distanceSquared: Float)? {
        let centre = key(p)
        var best: (Int, Float)?
        var bestSquared = radius * radius
        for dx: Int32 in -1...1 {
            for dy: Int32 in -1...1 {
                for dz: Int32 in -1...1 {
                    guard let members = cells[centre &+ SIMD3(dx, dy, dz)] else { continue }
                    for index in members {
                        let d = simd_distance_squared(points[Int(index)], p)
                        if d <= bestSquared {
                            bestSquared = d
                            best = (Int(index), d)
                        }
                    }
                }
            }
        }
        return best.map { (index: $0.0, distanceSquared: $0.1) }
    }

    /// Keeps the first point in each cell of `cellSize`: a cheap, even thinning.
    public static func thinned(_ points: [SIMD3<Float>], cellSize: Float) -> [Int] {
        var seen = Set<SIMD3<Int32>>()
        var kept: [Int] = []
        for (index, p) in points.enumerated() where seen.insert(SIMD3<Int32>((p / cellSize).rounded(.down))).inserted {
            kept.append(index)
        }
        return kept
    }
}

/// Points with normals and surface classes sampled from a mesh: the target of alignment.
public struct SurfaceSamples: Sendable {
    public var points: [SIMD3<Float>] = []
    /// Unit normals, one per point.
    public var normals: [SIMD3<Float>] = []
    /// One per point; `.none` when the mesh is not classified.
    public var classes: [SurfaceClass] = []

    public init() {}

    public init(points: [SIMD3<Float>], normals: [SIMD3<Float>], classes: [SurfaceClass]) {
        self.points = points
        self.normals = normals
        self.classes = classes
    }

    /// Mesh vertices with area-weighted vertex normals, thinned to one per `spacing`.
    /// A vertex takes the class of the last face that uses it. Degenerate vertices are dropped.
    public init(chunks: [MeshChunk], spacing: Float, transform: simd_float4x4 = matrix_identity_float4x4) {
        var all = SurfaceSamples()
        for chunk in chunks {
            var normals = [SIMD3<Float>](repeating: .zero, count: chunk.points.count)
            var classes = [SurfaceClass](repeating: .none, count: chunk.points.count)
            for face in 0..<chunk.triangleCount {
                let (a, b, c) = (Int(chunk.indices[face * 3]), Int(chunk.indices[face * 3 + 1]), Int(chunk.indices[face * 3 + 2]))
                // Cross product length is twice the area, so this weights by area.
                let n = simd_cross(chunk.points[b] - chunk.points[a], chunk.points[c] - chunk.points[a])
                normals[a] += n
                normals[b] += n
                normals[c] += n
                if let raw = chunk.classifications?[face], let surface = SurfaceClass(rawValue: raw) {
                    classes[a] = surface
                    classes[b] = surface
                    classes[c] = surface
                }
            }
            for index in chunk.points.indices {
                let length = simd_length(normals[index])
                guard length > 1e-9 else { continue }
                all.points.append(transform.transformPoint(chunk.points[index]))
                let n = transform * SIMD4(normals[index] / length, 0)
                all.normals.append(SIMD3(n.x, n.y, n.z))
                all.classes.append(classes[index])
            }
        }
        self = all.thinned(spacing: spacing)
    }

    public var count: Int { points.count }

    public func thinned(spacing: Float) -> SurfaceSamples {
        filtered(VoxelGrid.thinned(points, cellSize: spacing))
    }

    public func filtered(_ indices: [Int]) -> SurfaceSamples {
        SurfaceSamples(points: indices.map { points[$0] }, normals: indices.map { normals[$0] }, classes: indices.map { classes[$0] })
    }

    /// Only room structure (walls, floor, ceiling, doors, windows, stairs), when the
    /// samples are classified; otherwise all of them, since nothing tells furniture apart.
    /// Also all of them when under a tenth would be left: classification that sparse
    /// is not worth trusting over the geometry.
    public var structure: SurfaceSamples {
        let kept = classes.indices.filter { classes[$0].isStructure }
        guard kept.count * 10 >= count else { return self }
        return filtered(kept)
    }

    /// Points on near-vertical surfaces (walls, doors, cabinet fronts): what pins down yaw and horizontal position.
    public var vertical: SurfaceSamples {
        filtered(normals.indices.filter { abs(normals[$0].y) < 0.3 })
    }
}
