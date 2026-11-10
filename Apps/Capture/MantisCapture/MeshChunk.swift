import ARKit

/// One LiDAR mesh anchor's triangles, copied out of ARKit with points in world space.
struct MeshChunk: Sendable {
    var points: [SIMD3<Float>]
    var indices: [UInt32]

    init(_ anchor: ARMeshAnchor) {
        let vertices = anchor.geometry.vertices
        let transform = anchor.transform
        let vertexBytes = UnsafeRawPointer(vertices.buffer.contents()) + vertices.offset
        points = (0..<vertices.count).map { index in
            let offset = index * vertices.stride
            let x = vertexBytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
            let y = vertexBytes.loadUnaligned(fromByteOffset: offset + 4, as: Float.self)
            let z = vertexBytes.loadUnaligned(fromByteOffset: offset + 8, as: Float.self)
            let world = transform * SIMD4(x, y, z, 1)
            return SIMD3(world.x, world.y, world.z)
        }

        let faces = anchor.geometry.faces
        let indexBytes = UnsafeRawPointer(faces.buffer.contents())
        indices = (0..<faces.count * faces.indexCountPerPrimitive).map { index in
            let offset = index * faces.bytesPerIndex
            return faces.bytesPerIndex == 2
                ? UInt32(indexBytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                : indexBytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
    }
}

/// Writes mesh chunks as a text USD layer, one `Mesh` prim per chunk.
///
/// Stopgap until the OpenUSD core is integrated; text USD is large and slow
/// for big scans.
enum MeshUSDWriter {
    static func write(_ chunks: [MeshChunk], to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }

        // Matches RoomPlan's export: Y up, metres.
        try file.write(contentsOf: Data("""
        #usda 1.0
        (
            defaultPrim = "Mesh"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Xform "Mesh"
        {

        """.utf8))

        for (index, chunk) in chunks.enumerated() {
            let counts = Array(repeating: "3", count: chunk.indices.count / 3).joined(separator: ", ")
            let indices = chunk.indices.map(String.init).joined(separator: ", ")
            let points = chunk.points.map { "(\($0.x), \($0.y), \($0.z))" }.joined(separator: ", ")
            try file.write(contentsOf: Data("""
                def Mesh "Chunk_\(index)"
                {
                    int[] faceVertexCounts = [\(counts)]
                    int[] faceVertexIndices = [\(indices)]
                    point3f[] points = [\(points)]
                    uniform token subdivisionScheme = "none"
                }

            """.utf8))
        }

        try file.write(contentsOf: Data("}\n".utf8))
    }
}
