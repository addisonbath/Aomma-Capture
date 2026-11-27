import Foundation
import simd

/// Finds a rough placement of source points on a scan with no starting guess,
/// so the wearer need not place the scan by hand.
///
/// With the floor height known, three unknowns are left: yaw and the horizontal
/// offset. Vertical surfaces (walls) seen from above form a floor plan; this
/// tries every yaw in 5-degree steps and every offset on a 20 cm lattice across
/// the scan, scoring how many of the source's wall points land on the scan's
/// walls, then refines the best around itself. Symmetric rooms can fool it, so
/// it reports how far ahead the best candidate is of the best distinct one.
public enum CoarseAligner {
    public struct Result: Sendable {
        /// Maps source points onto the target, with the vertical offset given.
        public var transform: YawTransform
        /// Fraction of source wall points landing on target walls.
        public var score: Float
        /// The best score among candidates more than 20 degrees or 50 cm from the best.
        public var runnerUpScore: Float

        /// Whether the best is clearly ahead: otherwise ask the wearer to place it.
        public var isConfident: Bool { score >= 0.35 && score >= runnerUpScore * 1.25 }
    }

    /// - Parameters:
    ///   - source: vertical surface points to place (the live mesh's walls).
    ///   - target: vertical surface points of the scan.
    ///   - verticalOffset: target floor height minus source floor height.
    public static func search(source: [SIMD3<Float>], target: [SIMD3<Float>], verticalOffset: Float) -> Result? {
        let cell: Float = 0.1
        // Floor plan of the target's walls, dilated by one cell to forgive small errors.
        guard let minX = target.map(\.x).min(), let maxX = target.map(\.x).max(),
              let minZ = target.map(\.z).min(), let maxZ = target.map(\.z).max()
        else { return nil }
        let width = Int((maxX - minX) / cell) + 3
        let depth = Int((maxZ - minZ) / cell) + 3
        var plan = [Bool](repeating: false, count: width * depth)
        for p in target {
            let x = Int((p.x - minX) / cell) + 1
            let z = Int((p.z - minZ) / cell) + 1
            for dx in -1...1 {
                for dz in -1...1 {
                    plan[(z + dz) * width + (x + dx)] = true
                }
            }
        }

        // Source wall points as 2-D, thinned to the cell size, around their centre.
        let flat = VoxelGrid.thinned(source.map { SIMD3($0.x, 0, $0.z) }, cellSize: cell).map { SIMD2(source[$0].x, source[$0].z) }
        guard flat.count >= 30 else { return nil }
        var sample = flat
        if sample.count > 1000 {
            var generator = SplitMix64(seed: 1)
            sample.shuffle(using: &generator)
            sample = Array(sample.prefix(1000))
        }
        let centre = sample.reduce(SIMD2<Float>.zero, +) / Float(sample.count)
        let arms = sample.map { $0 - centre }

        func score(yaw: Float, offset: SIMD2<Float>) -> Int {
            let (s, c) = (sin(yaw), cos(yaw))
            var hits = 0
            for a in arms {
                // Same rotation as YawTransform: x' = c x + s z, z' = −s x + c z.
                let x = c * a.x + s * a.y + offset.x
                let z = -s * a.x + c * a.y + offset.y
                let gx = Int(((x - minX) / cell).rounded(.down)) + 1
                let gz = Int(((z - minZ) / cell).rounded(.down)) + 1
                if gx >= 0, gx < width, gz >= 0, gz < depth, plan[gz * width + gx] { hits += 1 }
            }
            return hits
        }

        struct Candidate { var yaw: Float; var offset: SIMD2<Float>; var hits: Int }
        var candidates: [Candidate] = []
        let step: Float = 0.2
        for yawStep in 0..<72 {
            let yaw = Float(yawStep) * 5 * .pi / 180
            var best = Candidate(yaw: yaw, offset: .zero, hits: -1)
            var z = minZ
            while z <= maxZ {
                var x = minX
                while x <= maxX {
                    let hits = score(yaw: yaw, offset: SIMD2(x, z))
                    if hits > best.hits { best = Candidate(yaw: yaw, offset: SIMD2(x, z), hits: hits) }
                    x += step
                }
                z += step
            }
            candidates.append(best)
        }
        // Each yaw's best offset as a candidate; also the second offset per yaw would
        // matter for symmetric rooms, but distinct yaws already catch 180-degree twins.
        candidates.sort { $0.hits > $1.hits }
        guard var best = candidates.first else { return nil }

        // Refine around the best: 1-degree and 5 cm steps, then 0.25 degree and 2 cm.
        for (yawRange, yawStep, offsetRange, offsetStep) in [(Float(5), Float(1), Float(0.2), Float(0.05)), (1, 0.25, 0.05, 0.02)] {
            let start = best
            var yaw = start.yaw - yawRange * .pi / 180
            while yaw <= start.yaw + yawRange * .pi / 180 {
                var dz = -offsetRange
                while dz <= offsetRange {
                    var dx = -offsetRange
                    while dx <= offsetRange {
                        let offset = start.offset + SIMD2(dx, dz)
                        let hits = score(yaw: yaw, offset: offset)
                        if hits > best.hits { best = Candidate(yaw: yaw, offset: offset, hits: hits) }
                        dx += offsetStep
                    }
                    dz += offsetStep
                }
                yaw += yawStep * .pi / 180
            }
        }

        let runnerUp = candidates.first { candidate in
            let turn = abs(remainder(candidate.yaw - best.yaw, 2 * .pi))
            return turn > 20 * .pi / 180 || simd_distance(candidate.offset, best.offset) > 0.5
        }

        // source → target: rotate about the source centre, then move the centre to the offset.
        let turn = YawTransform(yaw: best.yaw, translation: .zero)
        let centre3 = SIMD3(centre.x, 0, centre.y)
        var translation = SIMD3(best.offset.x, verticalOffset, best.offset.y) - turn.rotate(centre3)
        translation.y = verticalOffset
        return Result(
            transform: YawTransform(yaw: best.yaw, translation: translation),
            score: Float(best.hits) / Float(arms.count),
            runnerUpScore: Float(runnerUp?.hits ?? 0) / Float(arms.count)
        )
    }
}

/// A small seeded generator, so a search gives the same answer for the same input.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
