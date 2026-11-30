import Foundation
import simd

/// One mesh anchor's triangles, with points in world space. Each app copies its
/// platform's mesh anchors into these.
public struct MeshChunk: Sendable, Equatable {
    public var points: [SIMD3<Float>]
    /// Three per triangle, into `points`.
    public var indices: [UInt32]
    /// One `SurfaceClass` raw value per triangle, or nil if the mesh is not classified.
    public var classifications: [UInt8]?
    /// One `CoverageGrid` score (0 unseen to 1 well measured) per triangle, or nil if not measured.
    public var coverage: [Float]?

    public init(points: [SIMD3<Float>], indices: [UInt32], classifications: [UInt8]? = nil, coverage: [Float]? = nil) {
        self.points = points
        self.indices = indices
        self.classifications = classifications
        self.coverage = coverage
    }

    public var triangleCount: Int { indices.count / 3 }
}

/// Writes mesh chunks as a text USD layer, one `Mesh` prim per chunk.
///
/// Stopgap until the OpenUSD core is integrated; text USD is large and slow
/// for big scans. `MeshUSDReader` reads back what this writes.
public enum MeshUSDWriter {
    public static func write(_ chunks: [MeshChunk], to url: URL) throws {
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
            var classification = ""
            if let classes = chunk.classifications {
                // One value per face; the integers are `SurfaceClass` raw values.
                classification = """
                        int[] primvars:aomma:classification = [\(classes.map(String.init).joined(separator: ", "))] (
                            interpolation = "uniform"
                        )

                """
            }
            var coverage = ""
            if let scores = chunk.coverage {
                // One value per face, 0 unseen to 1 well measured, to two decimals.
                coverage = """
                        float[] primvars:aomma:coverage = [\(scores.map { String(($0 * 100).rounded() / 100) }.joined(separator: ", "))] (
                            interpolation = "uniform"
                        )

                """
            }
            try file.write(contentsOf: Data("""
                def Mesh "Chunk_\(index)"
                {
                    int[] faceVertexCounts = [\(counts)]
                    int[] faceVertexIndices = [\(indices)]
                    point3f[] points = [\(points)]
            \(classification)\(coverage)        uniform token subdivisionScheme = "none"
                }

            """.utf8))
        }

        try file.write(contentsOf: Data("}\n".utf8))
    }
}

/// Reads the `mesh.usda` that `MeshUSDWriter` writes, and nothing more general:
/// each `def Mesh` block's triangle indices, points, and optional classification and coverage.
public enum MeshUSDReader {
    public enum Failure: LocalizedError {
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case .malformed(let detail): "mesh.usda could not be read: \(detail)"
            }
        }
    }

    public static func read(_ url: URL) throws -> [MeshChunk] {
        try parse(Data(contentsOf: url))
    }

    public static func parse(_ data: Data) throws -> [MeshChunk] {
        // NUL-terminated, so strtof and strtol stop at the end.
        var bytes = [UInt8](data)
        bytes.append(0)
        return try bytes.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            let end = buffer.count - 1
            var chunks: [MeshChunk] = []
            var position = 0
            while let start = find("def Mesh \"", in: base, from: position, to: end) {
                let next = find("def Mesh \"", in: base, from: start + 1, to: end) ?? end
                guard let indexList = find("faceVertexIndices = [", in: base, from: start, to: next),
                      let pointList = find("points = [", in: base, from: start, to: next)
                else { throw Failure.malformed("a Mesh prim has no faceVertexIndices or points") }
                let indices = integers(in: base, from: indexList + 21).map { UInt32(clamping: $0) }
                let coordinates = floats(in: base, from: pointList + 10)
                guard coordinates.count % 3 == 0, indices.count % 3 == 0 else {
                    throw Failure.malformed("a Mesh prim has a partial point or triangle")
                }
                let points = stride(from: 0, to: coordinates.count, by: 3).map {
                    SIMD3(coordinates[$0], coordinates[$0 + 1], coordinates[$0 + 2])
                }
                var classifications: [UInt8]?
                if let classList = find("primvars:aomma:classification = [", in: base, from: start, to: next) {
                    classifications = integers(in: base, from: classList + 33).map { UInt8(clamping: $0) }
                }
                var coverage: [Float]?
                if let coverageList = find("primvars:aomma:coverage = [", in: base, from: start, to: next) {
                    coverage = floats(in: base, from: coverageList + 27)
                }
                if let maximum = indices.max(), maximum >= points.count {
                    throw Failure.malformed("an index is past the last point")
                }
                chunks.append(MeshChunk(points: points, indices: indices, classifications: classifications, coverage: coverage))
                position = next
            }
            return chunks
        }
    }

    private static func find(_ needle: String, in base: UnsafePointer<UInt8>, from: Int, to: Int) -> Int? {
        let pattern = Array(needle.utf8)
        guard to - from >= pattern.count else { return nil }
        return pattern.withUnsafeBytes { p in
            guard let hit = memmem(base + from, to - from, p.baseAddress!, pattern.count) else { return nil }
            return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
        }
    }

    /// Numbers from `from` up to the closing `]`, skipping `(`, `)`, `,` and spaces.
    private static func floats(in base: UnsafePointer<UInt8>, from: Int) -> [Float] {
        var values: [Float] = []
        var cursor = UnsafeMutablePointer(mutating: base + from)
        while true {
            while let c = Optional(cursor.pointee), c == 0x20 || c == 0x2C || c == 0x28 || c == 0x29 || c == 0x0A || c == 0x09 {
                cursor += 1
            }
            if cursor.pointee == 0x5D || cursor.pointee == 0 { return values }
            var after: UnsafeMutablePointer<CChar>?
            let value = cursor.withMemoryRebound(to: CChar.self, capacity: 1) { strtof($0, &after) }
            guard let after, after != UnsafeMutableRawPointer(cursor).assumingMemoryBound(to: CChar.self) else { return values }
            values.append(value)
            cursor = UnsafeMutableRawPointer(after).assumingMemoryBound(to: UInt8.self)
        }
    }

    private static func integers(in base: UnsafePointer<UInt8>, from: Int) -> [Int] {
        var values: [Int] = []
        var cursor = UnsafeMutablePointer(mutating: base + from)
        while true {
            while let c = Optional(cursor.pointee), c == 0x20 || c == 0x2C || c == 0x0A || c == 0x09 {
                cursor += 1
            }
            if cursor.pointee == 0x5D || cursor.pointee == 0 { return values }
            var after: UnsafeMutablePointer<CChar>?
            let value = cursor.withMemoryRebound(to: CChar.self, capacity: 1) { strtol($0, &after, 10) }
            guard let after, after != UnsafeMutableRawPointer(cursor).assumingMemoryBound(to: CChar.self) else { return values }
            values.append(value)
            cursor = UnsafeMutableRawPointer(after).assumingMemoryBound(to: UInt8.self)
        }
    }
}
