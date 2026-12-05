import CaptureKit
import simd
import Testing

struct EnvironmentMapTests {
    /// Each face one colour: its index in red.
    static let labelled = CubeMap(size: 8, faces: (0..<6).map { [SIMD4<Float>](repeating: [Float($0), 0, 0, 1], count: 64) })

    @Test(arguments: [
        (SIMD3<Float>(1, 0, 0), 0), (SIMD3<Float>(-1, 0, 0), 1), (SIMD3<Float>(0, 1, 0), 2),
        (SIMD3<Float>(0, -1, 0), 3), (SIMD3<Float>(0, 0, 1), 4), (SIMD3<Float>(0, 0, -1), 5),
    ] as [(SIMD3<Float>, Int)])
    func axisPicksItsFace(direction: SIMD3<Float>, face: Int) {
        let hit = CubeMap.faceCoordinates(direction)
        #expect(hit.face == face && abs(hit.s - 0.5) < 1e-6 && abs(hit.t - 0.5) < 1e-6)
    }

    /// Metal's table: on +Z, +X is to the right and +Y up; on +Y, +Z is down the face.
    @Test func faceLayout() {
        let right = CubeMap.faceCoordinates([0.5, 0, 1])
        #expect(right.face == 4 && right.s > 0.5)
        let up = CubeMap.faceCoordinates([0, 0.5, 1])
        #expect(up.face == 4 && up.t < 0.5)
        let towardZ = CubeMap.faceCoordinates([0, 1, 0.5])
        #expect(towardZ.face == 2 && towardZ.t > 0.5)
    }

    /// OpenEXR lat-long: centre +Z, a quarter left of centre +X, top row +Y.
    @Test func latLongConvention() {
        let h = 64, w = 128
        let map = Self.labelled.latLong(height: h)
        func face(_ x: Int, _ y: Int) -> Int { Int(map[y * w + x].x) }
        #expect(face(w / 2, h / 2) == 4)
        #expect(face(w / 4, h / 2) == 0)
        #expect(face(3 * w / 4, h / 2) == 1)
        #expect(face(0, h / 2) == 5 && face(w - 1, h / 2) == 5)
        #expect(face(w / 2, 0) == 2 && face(w / 2, h - 1) == 3)
    }

    @Test func rotationTurnsTheMap() {
        // A quarter turn about +Y: the map's +Z looks along the cube's +X.
        let turn = simd_float3x3(simd_quatf(angle: .pi / 2, axis: [0, 1, 0]))
        let map = Self.labelled.latLong(height: 16, rotation: turn)
        #expect(Int(map[8 * 32 + 16].x) == 0)
    }
}
