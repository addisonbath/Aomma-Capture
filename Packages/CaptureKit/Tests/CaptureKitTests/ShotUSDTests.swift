import CaptureKit
import Foundation
import simd
import Testing

struct ShotUSDTests {
    /// Off-centre principal point and slightly unequal focal lengths, as ARKit gives.
    static let intrinsics = simd_float3x3(columns: ([1580, 0, 0], [0, 1585, 0], [2010, 1490, 1]))
    static let imageSize = SIMD2(4032, 3024)

    static func shot(light: ShotCamera.Light? = .init(ambientIntensity: 812.5, ambientColorTemperature: 4100)) -> ShotCamera {
        var pose = simd_float4x4(simd_quatf(angle: 0.7, axis: simd_normalize(SIMD3<Float>(0.2, 1, 0.1))))
        pose.columns.3 = [1.5, 1.2, -2.25, 1]
        return ShotCamera(
            name: "003", role: "input", label: "Sofa \"wide\"", transform: pose, intrinsics: intrinsics,
            imageSize: imageSize, imagePath: "shots/003.jpg", timestamp: 1234.5, poseSource: "anchor", lightEstimate: light,
            environmentMap: "probes/003.exr"
        )
    }

    /// Projects a camera-space point the way USD does (`GfCamera`), into pixels, image y down.
    static func usdProject(_ p: SIMD3<Double>, _ film: Filmback, _ size: SIMD2<Int>) -> SIMD2<Double> {
        let fx = film.focalLength * p.x / -p.z
        let fy = film.focalLength * p.y / -p.z
        let left = film.horizontalApertureOffset - film.horizontalAperture / 2
        let top = film.verticalApertureOffset + film.verticalAperture / 2
        return [(fx - left) / film.horizontalAperture * Double(size.x), (top - fy) / film.verticalAperture * Double(size.y)]
    }

    @Test func filmbackProjectsLikeTheIntrinsics() {
        let film = Filmback(intrinsics: Self.intrinsics, imageSize: Self.imageSize)
        let k = Self.intrinsics
        for point in [SIMD3<Double>(0, 0, -2), [0.4, -0.3, -1.5], [-1, 0.8, -3]] {
            // Pinhole with ARKit's intrinsics, camera y up and image y down.
            let u = Double(k.columns.0.x) * point.x / -point.z + Double(k.columns.2.x)
            let v = -Double(k.columns.1.y) * point.y / -point.z + Double(k.columns.2.y)
            let projected = Self.usdProject(point, film, Self.imageSize)
            #expect(abs(projected.x - u) < 1e-6 && abs(projected.y - v) < 1e-6, "\(point): \(projected) vs \(u), \(v)")
        }
    }

    @Test func writesCameraPoseAndLight() {
        let text = ShotUSDWriter.usda([Self.shot(), Self.shot(light: nil)])
        #expect(text.contains("def Camera \"Shot_003\""))
        #expect(text.contains("custom double aomma:light:ambientIntensity = 812.5"))
        #expect(text.contains("custom double aomma:light:ambientColorTemperature = 4100.0"))
        #expect(text.components(separatedBy: "aomma:light:ambientIntensity").count == 2, "the shot without an estimate has none")
        #expect(text.contains("custom string aomma:shot:label = \"Sofa \\\"wide\\\"\""))
        #expect(text.contains("asset inputs:file = @shots/003.jpg@"))
        #expect(text.contains("custom asset aomma:light:environment = @probes/003.exr@"))
        #expect(text.contains("uniform token purpose = \"guide\""), "the photo quad is a guide, not scene content")
        // Translation is the last row of a USD (row-vector) matrix.
        #expect(text.contains(", (1.5, 1.2, -2.25, 1.0) )"))
    }
}
