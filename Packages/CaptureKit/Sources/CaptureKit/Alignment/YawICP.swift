import Foundation
import simd

/// How well a set of points fits a scan after alignment.
public struct AlignmentReport: Sendable, Equatable, Codable {
    /// Root mean square point-to-plane distance of the inliers, metres.
    public var rms: Float
    /// Fraction of the source points with a scan surface within the final gate.
    public var inlierFraction: Float
    /// Fraction of the scan's structure, near the source points, that the source covers.
    public var coverage: Float
    /// False when the surfaces seen do not pin down all four unknowns (one flat wall, a corridor).
    public var wellConstrained: Bool
    public var iterations: Int
    public var sourcePoints: Int

    public init(rms: Float, inlierFraction: Float, coverage: Float, wellConstrained: Bool, iterations: Int, sourcePoints: Int) {
        self.rms = rms
        self.inlierFraction = inlierFraction
        self.coverage = coverage
        self.wellConstrained = wellConstrained
        self.iterations = iterations
        self.sourcePoints = sourcePoints
    }

    /// Thresholds a fit must meet to be accepted.
    public static let maximumRMS: Float = 0.03
    public static let minimumInlierFraction: Float = 0.4

    /// Why the fit should not be accepted, or nil if it can be.
    public var rejection: String? {
        if sourcePoints < 200 {
            return "Too little of the room seen yet: look around to grow the live mesh"
        }
        if !wellConstrained {
            return "The surfaces seen don't fix the position: look at walls facing two directions and the floor"
        }
        if inlierFraction < Self.minimumInlierFraction {
            return String(format: "Only %.0f%% of the live mesh matches the scan (need %.0f%%): place it closer by hand, or look at walls rather than furniture", inlierFraction * 100, Self.minimumInlierFraction * 100)
        }
        if rms > Self.maximumRMS {
            return String(format: "Residual %.1f cm (limit %.0f cm): the room may have changed, or the placement is off", rms * 100, Self.maximumRMS * 100)
        }
        return nil
    }
}

/// Point-to-plane ICP with four unknowns (yaw about +Y and a translation), for
/// gravity-aligned frames.
///
/// Source points are moved onto the target surface. Correspondences are each
/// source point's nearest target point within a gate that shrinks stage by stage,
/// so a rough start converges and the final fit ignores anything over the last gate.
public enum YawICP {
    public struct Result: Sendable {
        /// Maps source points onto the target.
        public var transform: YawTransform
        public var report: AlignmentReport
    }

    /// - Parameters:
    ///   - source: points to move, such as the headset's live mesh in its world frame.
    ///   - target: the surface to fit to, such as the scan's mesh in the scan's frame.
    ///   - initial: a starting guess mapping source onto target.
    ///   - gates: correspondence distances per stage, metres. The last one is the reported fit's.
    public static func refine(
        source: [SIMD3<Float>],
        target: SurfaceSamples,
        initial: YawTransform,
        gates: [Float] = [0.5, 0.25, 0.1],
        maximumIterations: Int = 30
    ) -> Result {
        var transform = initial
        var iterations = 0

        for gate in gates {
            let grid = VoxelGrid(points: target.points, cellSize: gate)
            for _ in 0..<maximumIterations {
                iterations += 1
                let moved = source.map(transform.apply)
                let centre = moved.reduce(SIMD3<Float>.zero, +) / Float(max(1, moved.count))
                var information = simd_double4x4()
                var gradient = SIMD4<Double>.zero
                var inliers = 0
                for p in moved {
                    guard let match = grid.nearest(to: p, within: gate) else { continue }
                    let q = target.points[match.index]
                    let n = target.normals[match.index]
                    let r = Double(simd_dot(n, p - q))
                    // d(R p)/d(yaw) about the centre is up × (p − centre).
                    let arm = p - centre
                    let jYaw = Double(simd_dot(n, SIMD3(arm.z, 0, -arm.x)))
                    let j = SIMD4<Double>(jYaw, Double(n.x), Double(n.y), Double(n.z))
                    // Huber weight: quadratic up to 2 cm, linear beyond.
                    let w = abs(r) <= 0.02 ? 1 : 0.02 / abs(r)
                    information += w * outer(j, j)
                    gradient += w * r * j
                    inliers += 1
                }
                guard inliers >= 6 else { break }

                // Light damping keeps an unconstrained direction from running away.
                var damped = information
                for i in 0..<4 {
                    damped[i][i] += 1e-6 * Double(inliers) + 1e-9
                }
                let step = damped.inverse * -gradient
                let deltaYaw = Float(step.x)
                let deltaT = SIMD3<Float>(Float(step.y), Float(step.z), Float(step.w))
                // New source position: R_δ (R p + t − c) + c + δt.
                let turn = YawTransform(yaw: deltaYaw, translation: .zero)
                transform = YawTransform(
                    yaw: transform.yaw + deltaYaw,
                    translation: turn.rotate(transform.translation - centre) + centre + deltaT
                )
                if abs(deltaYaw) < 0.05 * .pi / 180, simd_length(deltaT) < 0.001 { break }
            }
        }

        let finalGate = gates.last ?? 0.1
        let report = Self.report(source: source, target: target, transform: transform, gate: finalGate, iterations: iterations)
        return Result(transform: transform, report: report)
    }

    /// Measures a fit: residual, inliers, coverage, and whether it is well constrained.
    public static func report(
        source: [SIMD3<Float>], target: SurfaceSamples, transform: YawTransform, gate: Float, iterations: Int = 0
    ) -> AlignmentReport {
        let grid = VoxelGrid(points: target.points, cellSize: gate)
        let moved = source.map(transform.apply)
        var squares: Double = 0
        var count = 0
        var normalScatter = simd_double3x3()
        for p in moved {
            guard let match = grid.nearest(to: p, within: gate) else { continue }
            let n = target.normals[match.index]
            let r = Double(simd_dot(n, p - target.points[match.index]))
            squares += r * r
            count += 1
            let nd = SIMD3<Double>(n)
            normalScatter += outer(nd, nd)
        }

        // Coverage: of the target points within the gate of any moved source point's
        // neighbourhood (thinned to 10 cm), how many had a source point near them.
        let sourceGrid = VoxelGrid(points: moved, cellSize: max(gate, 0.1))
        var nearby = 0
        var covered = 0
        let spacing = max(gate, 0.1)
        for index in VoxelGrid.thinned(target.points, cellSize: spacing) {
            let t = target.points[index]
            guard sourceGrid.nearest(to: t, within: spacing) != nil else {
                // Not near the source at all: outside what the headset has seen.
                continue
            }
            nearby += 1
            if sourceGrid.nearest(to: t, within: gate / 2) != nil { covered += 1 }
        }

        // Every direction of translation needs surfaces facing it: the smallest
        // eigenvalue of the normals' scatter, per point, must not be tiny.
        let perPoint = count > 0 ? normalScatter * (1 / Double(count)) : normalScatter
        let wellConstrained = count > 0 && smallestEigenvalue(perPoint) > 0.02
        return AlignmentReport(
            rms: count > 0 ? Float((squares / Double(count)).squareRoot()) : .infinity,
            inlierFraction: source.isEmpty ? 0 : Float(count) / Float(source.count),
            coverage: nearby > 0 ? Float(covered) / Float(nearby) : 0,
            wellConstrained: wellConstrained,
            iterations: iterations,
            sourcePoints: source.count
        )
    }

    private static func outer(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> simd_double4x4 {
        simd_double4x4(columns: (a * b.x, a * b.y, a * b.z, a * b.w))
    }

    private static func outer(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(columns: (a * b.x, a * b.y, a * b.z))
    }

    /// Smallest eigenvalue of a symmetric 3x3 matrix, by the trigonometric method.
    static func smallestEigenvalue(_ m: simd_double3x3) -> Double {
        let a = m
        let p1 = a[1][0] * a[1][0] + a[2][0] * a[2][0] + a[2][1] * a[2][1]
        let trace = a[0][0] + a[1][1] + a[2][2]
        if p1 < 1e-15 {
            return min(a[0][0], a[1][1], a[2][2])
        }
        let q = trace / 3
        let p2 = pow(a[0][0] - q, 2) + pow(a[1][1] - q, 2) + pow(a[2][2] - q, 2) + 2 * p1
        let p = (p2 / 6).squareRoot()
        let b = (a - simd_double3x3(diagonal: SIMD3(repeating: q))) * (1 / p)
        let r = max(-1, min(1, b.determinant / 2))
        let phi = acos(r) / 3
        // Eigenvalues: q + 2p cos(phi), q + 2p cos(phi + 2π/3) (the smallest), and the third.
        return q + 2 * p * cos(phi + 2 * .pi / 3)
    }
}
