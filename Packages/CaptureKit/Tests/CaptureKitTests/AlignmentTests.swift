import CaptureKit
import Foundation
import simd
import Testing

struct YawTransformTests {
    @Test func inverseUndoes() {
        let t = YawTransform(yaw: 0.7, translation: [1, -2, 3])
        let p = SIMD3<Float>(0.3, 1.1, -4)
        #expect(simd_distance(t.inverse.apply(t.apply(p)), p) < 1e-5)
    }

    @Test func matrixAgrees() {
        let t = YawTransform(yaw: -2.1, translation: [4, 0.5, -1])
        let p = SIMD3<Float>(2, 3, 5)
        #expect(simd_distance(t.matrix.transformPoint(p), t.apply(p)) < 1e-5)
        let back = YawTransform(t.matrix)
        #expect(abs(back.yaw - t.yaw) < 1e-5)
        #expect(simd_distance(back.translation, t.translation) < 1e-5)
    }

    @Test func composition() {
        let a = YawTransform(yaw: 0.4, translation: [1, 0, 0])
        let b = YawTransform(yaw: -1.3, translation: [0, 2, 5])
        let p = SIMD3<Float>(1, 2, 3)
        #expect(simd_distance(a.composed(after: b).apply(p), a.apply(b.apply(p))) < 1e-5)
    }
}

struct FloorTests {
    @Test func findsFloorFromClassification() {
        let samples = SurfaceSamples(chunks: SyntheticRoom.lShaped(floor: -1.4), spacing: 0.05)
        let floor = FloorEstimate.height(of: samples)
        #expect(floor != nil && abs(floor! + 1.4) < 0.005)
    }

    @Test func findsFloorUnclassified() {
        let chunks = SyntheticRoom.lShaped(floor: 0.3).map { MeshChunk(points: $0.points, indices: $0.indices) }
        let samples = SurfaceSamples(chunks: chunks, spacing: 0.05)
        let floor = FloorEstimate.height(of: samples)
        #expect(floor != nil && abs(floor! - 0.3) < 0.01)
    }
}

struct ICPTests {
    /// The scan, and the "live" view of the same room in another frame.
    static func setUp(truth: YawTransform) -> (target: SurfaceSamples, source: [SIMD3<Float>]) {
        let chunks = SyntheticRoom.lShaped()
        let target = SurfaceSamples(chunks: chunks, spacing: 0.03)
        // Live points: the room seen in a frame where scan = truth(live), so live = truth⁻¹(scan),
        // sampled differently and with 5 mm of noise.
        var generator = SystemRandomNumberGenerator()
        let live = SurfaceSamples(chunks: chunks, spacing: 0.07).points.map { p in
            truth.inverse.apply(p) + SIMD3(Float.random(in: -0.005...0.005, using: &generator),
                                           Float.random(in: -0.005...0.005, using: &generator),
                                           Float.random(in: -0.005...0.005, using: &generator))
        }
        return (target, live)
    }

    @Test func recoversFromRoughStart() {
        let truth = YawTransform(yaw: 1.1, translation: [2.5, -1.2, -0.8])
        let (target, source) = Self.setUp(truth: truth)
        // 20 cm and 8 degrees off.
        let initial = YawTransform(yaw: truth.yaw + 8 * .pi / 180, translation: truth.translation + [0.15, 0.05, -0.12])
        let result = YawICP.refine(source: source, target: target, initial: initial)
        #expect(abs(result.transform.yaw - truth.yaw) < 0.1 * .pi / 180)
        #expect(simd_distance(result.transform.translation, truth.translation) < 0.005)
        #expect(result.report.rms < 0.01)
        #expect(result.report.inlierFraction > 0.9)
        #expect(result.report.wellConstrained)
        #expect(result.report.rejection == nil)
    }

    @Test func flagsSingleWallAsUnconstrained() {
        let wall = SyntheticRoom.quad([0, 0, 0], [4, 0, 0], [0, 2.5, 0], surface: .wall)
        let target = SurfaceSamples(chunks: [wall], spacing: 0.03)
        let source = SurfaceSamples(chunks: [wall], spacing: 0.07).points
        let report = YawICP.report(source: source, target: target, transform: .identity, gate: 0.1)
        #expect(!report.wellConstrained)
        #expect(report.rejection != nil)
    }

    @Test func coarseSearchFindsPlacement() throws {
        let truth = YawTransform(yaw: 2.4, translation: [1.5, 0, -2])
        let target = Self.setUp(truth: truth).target
        let scanWalls = target.vertical.points
        let live = SurfaceSamples(chunks: SyntheticRoom.lShaped().map { chunk in
            MeshChunk(points: chunk.points.map(truth.inverse.apply), indices: chunk.indices, classifications: chunk.classifications)
        }, spacing: 0.07)
        let result = try #require(CoarseAligner.search(source: live.vertical.points, target: scanWalls, verticalOffset: 0))
        #expect(result.isConfident)
        // Close enough for ICP to finish from.
        let refined = YawICP.refine(source: live.points, target: target, initial: result.transform)
        #expect(abs(remainder(refined.transform.yaw - truth.yaw, 2 * .pi)) < 0.2 * .pi / 180)
        #expect(simd_distance(refined.transform.translation, truth.translation) < 0.01)
    }
}
