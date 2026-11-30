import CaptureKit
import Foundation
import simd
import Testing

/// Depth maps of a flat wall at z = -1.5 (facing +Z), seen by a made-up camera.
private enum SyntheticDepth {
    static let width = 256
    static let height = 192
    static let intrinsics = simd_float3x3(columns: ([200, 0, 0], [0, 200, 0], [128, 96, 1]))

    /// Camera at `position`, turned `yaw` radians about +Y (0 looks down -Z).
    static func camera(at position: SIMD3<Float>, yaw: Float = 0) -> simd_float4x4 {
        var transform = simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0]))
        transform.columns.3 = SIMD4(position, 1)
        return transform
    }

    static func wall(from camera: simd_float4x4, z wallZ: Float = -1.5, confidence: UInt8 = 2) -> DepthObservation {
        let (fx, fy, cx, cy) = (intrinsics.columns.0.x, intrinsics.columns.1.y, intrinsics.columns.2.x, intrinsics.columns.2.y)
        var depth = [Float](repeating: 0, count: width * height)
        for v in 0..<height {
            for u in 0..<width {
                // Camera-space ray with z = -1, so the hit's parameter is the depth.
                let ray = camera * SIMD4((Float(u) - cx) / fx, -(Float(v) - cy) / fy, -1, 0)
                let t = (wallZ - camera.columns.3.z) / ray.z
                depth[v * width + u] = t > 0 ? t : 0
            }
        }
        return DepthObservation(
            width: width, height: height, depth: depth,
            confidence: [UInt8](repeating: confidence, count: width * height),
            intrinsics: intrinsics, cameraTransform: camera
        )
    }
}

struct CoverageTests {
    @Test func oneViewScoresPartially() {
        var grid = CoverageGrid()
        let quality = grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero)))
        #expect(quality.validSamples > 0)
        #expect(quality.highConfidenceFraction == 1)
        #expect(abs(quality.medianDepth - 1.5) < 0.1)
        // Head-on at 1.5 m: weight 1 of 5, from one direction.
        let score = grid.score(at: [0, 0, -1.5])
        #expect(abs(score - 0.2 * CoverageGrid.singleDirectionScore) < 0.01)
        #expect(grid.score(at: [0, 0, -3]) == 0, "nothing seen there")
    }

    @Test func repeatedViewsFromOneDirectionStopShortOfOne() {
        var grid = CoverageGrid()
        for _ in 0..<10 {
            grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero)))
        }
        #expect(abs(grid.score(at: [0, 0, -1.5]) - CoverageGrid.singleDirectionScore) < 0.01)
        #expect(grid.wellMeasuredCount == 0)
    }

    @Test func viewsFromTwoDirectionsReachOne() {
        var grid = CoverageGrid()
        for _ in 0..<5 {
            // Looking at the wall's centre from the left and from the right
            // (a positive yaw turns the camera to its left).
            grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: [-0.8, 0, 0], yaw: -0.5)))
            grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: [0.8, 0, 0], yaw: 0.5)))
        }
        #expect(grid.score(at: [0, 0, -1.5]) > 0.99)
        #expect(grid.wellMeasuredCount > 0)
        #expect(grid.wellMeasuredFraction > 0)
    }

    @Test func lowConfidenceAndFarDepthCountForNothing() {
        var grid = CoverageGrid()
        let quality = grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero), confidence: 0))
        #expect(quality.highConfidenceFraction == 0)
        grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero), z: -6))
        #expect(grid.cellCount == 0)
    }

    @Test func grazingViewsCountForNothing() {
        #expect(CoverageGrid.weight(confidence: 2, distance: 1, cosine: cos(80 * .pi / 180)) == 0)
        #expect(CoverageGrid.weight(confidence: 2, distance: 1, cosine: 1) == 1)
        #expect(CoverageGrid.weight(confidence: 1, distance: 1, cosine: 1) < 1)
        #expect(CoverageGrid.weight(confidence: 2, distance: 3.5, cosine: 1) == 0.5)
    }

    @Test func reportsChangedBlocksOnce() {
        var grid = CoverageGrid()
        grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero)))
        let blocks = grid.takeChangedBlocks()
        #expect(blocks.contains(grid.blockKey([0, 0, -1.5])))
        #expect(grid.takeChangedBlocks().isEmpty)
    }

    @Test func scoresFacesAtTheirCentroids() {
        var grid = CoverageGrid()
        grid.add(SyntheticDepth.wall(from: SyntheticDepth.camera(at: .zero)))
        let seen = MeshChunk(points: [[-0.05, -0.05, -1.5], [0.05, -0.05, -1.5], [0, 0.05, -1.5]], indices: [0, 1, 2])
        let unseen = MeshChunk(points: [[5, 0, 5], [5.1, 0, 5], [5, 0.1, 5]], indices: [0, 1, 2])
        #expect(grid.faceScores(for: seen)[0] > 0)
        #expect(grid.faceScores(for: unseen) == [0])
    }
}
