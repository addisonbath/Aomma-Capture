import simd

/// One LiDAR depth map with its confidence and camera, the input to `CoverageGrid`.
///
/// Pixels are in the sensor's native (landscape) orientation, as ARKit delivers
/// them: row 0 at the top, column 0 at the left. The camera looks down its -Z
/// axis with +X right and +Y up, so pixel rows grow towards -Y.
public struct DepthObservation: Sendable {
    public var width: Int
    public var height: Int
    /// Metres, row-major, `width * height` values; 0 or non-finite where there is no depth.
    public var depth: [Float]
    /// `ARConfidenceLevel` raw values (0 low, 1 medium, 2 high), row-major like `depth`.
    public var confidence: [UInt8]
    /// Camera intrinsics in pixels of the depth map (not of the colour image).
    public var intrinsics: simd_float3x3
    /// Camera to world.
    public var cameraTransform: simd_float4x4

    public init(width: Int, height: Int, depth: [Float], confidence: [UInt8], intrinsics: simd_float3x3, cameraTransform: simd_float4x4) {
        self.width = width
        self.height = height
        self.depth = depth
        self.confidence = confidence
        self.intrinsics = intrinsics
        self.cameraTransform = cameraTransform
    }
}

/// How usable one depth map is, for live hints while scanning.
public struct DepthQuality: Sendable, Equatable {
    /// Sampled pixels that had any depth.
    public var validSamples: Int
    /// Share of valid samples with high confidence.
    public var highConfidenceFraction: Float
    /// Median depth of valid samples, in metres; 0 when there are none.
    public var medianDepth: Float

    public init(validSamples: Int = 0, highConfidenceFraction: Float = 0, medianDepth: Float = 0) {
        self.validSamples = validSamples
        self.highConfidenceFraction = highConfidenceFraction
        self.medianDepth = medianDepth
    }
}

/// How well each part of the scanned space has been measured, accumulated from
/// LiDAR depth maps into cubic cells.
///
/// ARKit's mesh carries no confidence of its own, so this stands in for it:
/// a cell is well measured once it has been seen in several depth maps with high
/// confidence, from close enough, not at a grazing angle, and from more than one
/// direction. `score(at:)` turns that into 0 (unseen) to 1 (well measured).
public struct CoverageGrid: Sendable {
    public struct Cell: Sendable, Equatable {
        /// Sum of the best observation weight from each depth map that saw the cell.
        public var weight: Float = 0
        /// One bit per direction bin the cell was seen from (8 headings, above or below).
        public var directions: UInt16 = 0
    }

    public let cellSize: Float
    /// Side of the blocks `takeChangedBlocks()` reports, in metres.
    public let blockSize: Float
    public private(set) var cells: [SIMD3<Int32>: Cell] = [:]
    /// Cells whose score has reached 1.
    public private(set) var wellMeasuredCount = 0
    private var changedBlocks = Set<SIMD3<Int32>>()

    /// Weight at which a cell seen from one direction stops gaining score. One
    /// high-confidence, head-on view from within 2 m has weight 1.
    public static let targetWeight: Float = 5
    /// Score of a cell that reached `targetWeight` from a single direction bin.
    public static let singleDirectionScore: Float = 0.6
    /// Every `sampleStride`th row and column of a depth map is used.
    public static let sampleStride = 4

    public init(cellSize: Float = 0.05, blockSize: Float = 1) {
        self.cellSize = cellSize
        self.blockSize = blockSize
    }

    public var cellCount: Int { cells.count }

    /// Share of seen cells that are well measured (score 1).
    public var wellMeasuredFraction: Float {
        cells.isEmpty ? 0 : Float(wellMeasuredCount) / Float(cells.count)
    }

    public func key(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>((p / cellSize).rounded(.down))
    }

    public func blockKey(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>((p / blockSize).rounded(.down))
    }

    /// Weight of one observation: confidence, times range (full to 2 m, none
    /// beyond 5 m or nearer than 0.25 m), times the cosine of the angle between
    /// the view ray and the surface (none beyond about 73 degrees).
    public static func weight(confidence: UInt8, distance: Float, cosine: Float) -> Float {
        let confidenceWeight: Float = switch confidence {
        case 2: 1
        case 1: 0.25
        default: 0
        }
        let rangeWeight: Float = if distance < 0.25 || distance > 5 { 0 } else if distance <= 2 { 1 } else { (5 - distance) / 3 }
        let angleWeight: Float = cosine < 0.3 ? 0 : cosine
        return confidenceWeight * rangeWeight * angleWeight
    }

    /// Score of a cell, 0 to 1.
    public static func score(_ cell: Cell) -> Float {
        let amount = min(1, cell.weight / targetWeight)
        return cell.directions.nonzeroBitCount >= 2 ? amount : amount * singleDirectionScore
    }

    /// Bin of the direction from a point towards the camera: 8 headings around +Y, times above or below.
    static func directionBin(_ towardsCamera: SIMD3<Float>) -> Int {
        let heading = atan2(towardsCamera.z, towardsCamera.x) + .pi
        let sector = min(7, Int(heading / (2 * .pi) * 8))
        return sector + (towardsCamera.y > 0 ? 8 : 0)
    }

    /// Adds one depth map and reports how usable it was.
    ///
    /// Each cell takes at most one observation per depth map (its best), so
    /// holding still near a surface does not count as many views of it.
    /// Normals come from neighbouring samples; samples at depth edges are skipped.
    @discardableResult
    public mutating func add(_ observation: DepthObservation) -> DepthQuality {
        let step = Self.sampleStride
        let columns = observation.width / step
        let rows = observation.height / step
        guard columns > 1, rows > 1, observation.depth.count >= observation.width * observation.height,
              observation.confidence.count >= observation.width * observation.height
        else { return DepthQuality() }

        let k = observation.intrinsics
        let (fx, fy, cx, cy) = (k.columns.0.x, k.columns.1.y, k.columns.2.x, k.columns.2.y)
        let transform = observation.cameraTransform
        let cameraPosition = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)

        // Sampled points in world space; nil where there is no usable depth.
        var points = [SIMD3<Float>?](repeating: nil, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let u = column * step + step / 2
                let v = row * step + step / 2
                let pixel = v * observation.width + u
                let d = observation.depth[pixel]
                guard d.isFinite, d > 0 else { continue }
                let camera = SIMD4((Float(u) - cx) / fx * d, -(Float(v) - cy) / fy * d, -d, 1)
                let world = transform * camera
                points[row * columns + column] = SIMD3(world.x, world.y, world.z)
            }
        }

        var best: [SIMD3<Int32>: (weight: Float, bin: Int)] = [:]
        for row in 0..<(rows - 1) {
            for column in 0..<(columns - 1) {
                let index = row * columns + column
                guard let p = points[index], let right = points[index + 1], let below = points[index + columns] else { continue }
                let u = column * step + step / 2
                let v = row * step + step / 2
                let confidence = observation.confidence[v * observation.width + u]
                guard confidence > 0 else { continue }

                let toCamera = cameraPosition - p
                let distance = simd_length(toCamera)
                // Neighbours much further apart than the sample spacing straddle a depth edge.
                let spacing = distance * Float(step) / fx
                let a = right - p
                let b = below - p
                guard simd_length(a) < spacing * 4, simd_length(b) < spacing * 4 else { continue }
                var normal = simd_cross(a, b)
                let length = simd_length(normal)
                guard length > 1e-12 else { continue }
                normal /= length
                let view = toCamera / distance
                let cosine = abs(simd_dot(normal, view))

                let weight = Self.weight(confidence: confidence, distance: distance, cosine: cosine)
                guard weight > 0 else { continue }
                let cell = key(p)
                if weight > best[cell]?.weight ?? 0 {
                    best[cell] = (weight, Self.directionBin(view))
                }
            }
        }

        for (cellKey, observation) in best {
            var cell = cells[cellKey] ?? Cell()
            let before = Self.score(cell)
            cell.weight += observation.weight
            cell.directions |= 1 << UInt16(observation.bin)
            let after = Self.score(cell)
            cells[cellKey] = cell
            if before < 1, after >= 1 { wellMeasuredCount += 1 }
            // Reported in steps of a tenth, which is all the colours show.
            if Int(before * 10) != Int(after * 10) {
                let centre = (SIMD3<Float>(cellKey) + 0.5) * cellSize
                changedBlocks.insert(blockKey(centre))
            }
        }

        return Self.quality(of: observation)
    }

    /// How usable a depth map is, from the same samples `add` uses, without adding it.
    public static func quality(of observation: DepthObservation) -> DepthQuality {
        let step = sampleStride
        guard observation.depth.count >= observation.width * observation.height,
              observation.confidence.count >= observation.width * observation.height
        else { return DepthQuality() }
        var depths: [Float] = []
        var highCount = 0
        for v in stride(from: step / 2, to: observation.height, by: step) {
            for u in stride(from: step / 2, to: observation.width, by: step) {
                let pixel = v * observation.width + u
                let d = observation.depth[pixel]
                guard d.isFinite, d > 0 else { continue }
                depths.append(d)
                if observation.confidence[pixel] >= 2 { highCount += 1 }
            }
        }
        guard !depths.isEmpty else { return DepthQuality() }
        depths.sort()
        return DepthQuality(
            validSamples: depths.count,
            highConfidenceFraction: Float(highCount) / Float(depths.count),
            medianDepth: depths[depths.count / 2]
        )
    }

    /// Score at a point, 0 to 1. A mesh vertex can sit just across a cell
    /// boundary from the depth samples of its surface, so an unseen cell takes
    /// the best of its six face neighbours, unless `searchingNeighbours` is
    /// false: one lookup instead of seven, for live colouring.
    public func score(at p: SIMD3<Float>, searchingNeighbours: Bool = true) -> Float {
        let centre = key(p)
        if let cell = cells[centre] { return Self.score(cell) }
        guard searchingNeighbours else { return 0 }
        var best: Float = 0
        for offset in Self.faceNeighbours {
            if let cell = cells[centre &+ offset] { best = max(best, Self.score(cell)) }
        }
        return best
    }

    private static let faceNeighbours: [SIMD3<Int32>] = [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]]

    /// Blocks (of `blockSize`) where some cell's score changed by a tenth or
    /// more since the last call, so a renderer can recolour only meshes there.
    public mutating func takeChangedBlocks() -> Set<SIMD3<Int32>> {
        defer { changedBlocks.removeAll(keepingCapacity: true) }
        return changedBlocks
    }

    /// Each face's score, at its centroid. `chunk` must be in world space.
    public func faceScores(for chunk: MeshChunk) -> [Float] {
        (0..<chunk.triangleCount).map { face in
            let a = chunk.points[Int(chunk.indices[face * 3])]
            let b = chunk.points[Int(chunk.indices[face * 3 + 1])]
            let c = chunk.points[Int(chunk.indices[face * 3 + 2])]
            return score(at: (a + b + c) / 3)
        }
    }
}
