import CaptureKit
import Foundation
import simd
import Testing

struct ImageRotationTests {
    // Camera-to-world with the given camera axes expressed in world space.
    static func pose(right: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let back = simd_cross(right, up)
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), [0, 0, 0, 1]))
    }

    static func tiltedDown(_ t: simd_float4x4, degrees: Float) -> simd_float4x4 {
        // Pitch about the world axis that is the camera's horizontal one.
        let right = SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z)
        let up = SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z)
        let horizontal = abs(right.y) < abs(up.y) ? right : up
        return simd_float4x4(simd_quatf(angle: -degrees * .pi / 180, axis: simd_normalize(horizontal))) * t
    }

    static let worldUp: SIMD3<Float> = [0, 1, 0]
    static let east: SIMD3<Float> = [1, 0, 0]

    static let cases: [(String, simd_float4x4, ImageRotation?)] = [
        // Sensor x along the long side: upright in portrait means sensor x points down.
        ("portrait", pose(right: -worldUp, up: east), .clockwise),
        ("portrait upside down", pose(right: worldUp, up: -east), .counterclockwise),
        ("landscape, sensor upright", pose(right: east, up: worldUp), ImageRotation.none),
        ("landscape, sensor upside down", pose(right: -east, up: -worldUp), .half),
        ("portrait tilted 30 down", tiltedDown(pose(right: -worldUp, up: east), degrees: 30), .clockwise),
        ("landscape tilted 30 down", tiltedDown(pose(right: east, up: worldUp), degrees: 30), ImageRotation.none),
        ("looking at the floor", tiltedDown(pose(right: east, up: worldUp), degrees: 85), nil),
        ("looking at the ceiling", tiltedDown(pose(right: east, up: worldUp), degrees: -80), nil),
    ]

    @Test func gravityRotation() {
        for (name, transform, expected) in Self.cases {
            let rotation = ImageRotation(gravityFrom: transform)
            #expect(rotation == expected, "\(name)")
            // The stored image's up axis must then point up in the world.
            if let rotation {
                #expect(rotation.transform(transform).columns.1.y > 0.5, "\(name): stored image is not upright")
            }
        }
    }
}

struct MeshUSDTests {
    static let chunk = MeshChunk(points: [[0, 0, 0], [1, 0, 0], [0, 1, 0.5]], indices: [0, 1, 2])

    @Test func writesLegacyFormatWhenUnclassified() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mesh-\(UUID()).usda")
        defer { try? FileManager.default.removeItem(at: url) }
        try MeshUSDWriter.write([Self.chunk], to: url)
        // Byte for byte what the iOS app wrote before CaptureKit.
        let expected = """
        #usda 1.0
        (
            defaultPrim = "Mesh"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Xform "Mesh"
        {
            def Mesh "Chunk_0"
            {
                int[] faceVertexCounts = [3]
                int[] faceVertexIndices = [0, 1, 2]
                point3f[] points = [(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.5)]
                uniform token subdivisionScheme = "none"
            }
        }

        """
        #expect(try String(contentsOf: url, encoding: .utf8) == expected)
    }

    @Test func roundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mesh-\(UUID()).usda")
        defer { try? FileManager.default.removeItem(at: url) }
        let room = SyntheticRoom.lShaped(floor: -0.25)
        let chunks = room + [Self.chunk]
        try MeshUSDWriter.write(chunks, to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("int[] primvars:aomma:classification = ["))
        #expect(text.contains("interpolation = \"uniform\""))
        let read = try MeshUSDReader.read(url)
        #expect(read == chunks)
    }

    @Test func roundTripsCoverage() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mesh-\(UUID()).usda")
        defer { try? FileManager.default.removeItem(at: url) }
        var chunk = Self.chunk
        chunk.classifications = [SurfaceClass.wall.rawValue]
        chunk.coverage = [0.25]
        try MeshUSDWriter.write([chunk], to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("float[] primvars:aomma:coverage = [0.25] ("))
        #expect(try MeshUSDReader.read(url) == [chunk])
    }
}

struct EditsTests {
    @Test func writesOvers() {
        var moved = ObjectReview(objectId: "sofa-1", primPath: "/AommA/Objects/Sofa_01")
        moved.parentFromObject = flatten(YawTransform(yaw: 0, translation: [1, 0, 2]).matrix)
        var deleted = ObjectReview(objectId: "lamp-1", primPath: "/AommA/Objects/Lamp_01")
        deleted.deleted = true
        var approved = ObjectReview(objectId: "table-1", primPath: "/AommA/Objects/Table_01")
        approved.judgment = .approved
        let untouched = ObjectReview(objectId: "chair-1", primPath: "/AommA/Objects/Chair_01")
        let text = EditsUSDWriter.text(for: [moved, deleted, approved, untouched], scan: "Scan-1", runId: "run-7")

        #expect(text.hasPrefix("#usda 1.0\n"))
        #expect(text.contains("customLayerData = {"), "a layer's metadata takes customLayerData; customData fails to parse")
        #expect(text.contains("string \"aomma:runId\" = \"run-7\""))
        #expect(text.contains("over \"AommA\""))
        #expect(text.components(separatedBy: "over \"Objects\"").count == 2, "one shared parent")
        #expect(text.contains("matrix4d xformOp:transform = ((1.0, 0.0, 0.0, 0.0), (0.0, 1.0, 0.0, 0.0), (0.0, 0.0, 1.0, 0.0), (1.0, 0.0, 2.0, 1.0))"))
        #expect(text.contains("active = false"))
        #expect(text.contains("bool \"aomma:approved\" = 1"))
        #expect(!text.contains("Chair_01"))
        // Braces balance.
        #expect(text.filter { $0 == "{" }.count == text.filter { $0 == "}" }.count)
    }
}

struct ScanFolderTests {
    @Test func manifestNamesPresentFiles() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "scans-\(UUID())")
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = ScanFolder(created: Date(timeIntervalSince1970: 1_760_000_000), in: parent)
        try FileManager.default.createDirectory(at: folder.url.appending(path: "frames"), withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: folder.url.appending(path: "frames/frames.json"))
        try Data().write(to: folder.url.appending(path: "mesh.usda"))
        try folder.writeManifest()
        try folder.writeCaptureInfo(CaptureInfo(created: folder.created, rooms: 0, shots: 0, keyframes: 0, marker: MarkerBoard()))

        let manifest = try JSONDecoder.iso8601.decode(Manifest.self, from: Data(contentsOf: folder.url.appending(path: "manifest.json")))
        #expect(manifest.scanId == "Scan-1760000000")
        #expect(manifest.contractVersion == scanContractVersion)
        #expect(manifest.files == ["mesh": "mesh.usda", "frames": "frames/frames.json"])

        let info = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.url.appending(path: "capture.json"))) as! [String: Any]
        #expect(info["files"] as? [String] == ["frames/frames.json", "manifest.json", "mesh.usda"])
        #expect(info["platform"] as? String == "macOS")
        #expect(info["planes"] == nil, "nil counts are left out")
        #expect(info["marker"] != nil)
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
