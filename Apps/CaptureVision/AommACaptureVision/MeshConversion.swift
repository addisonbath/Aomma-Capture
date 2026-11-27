import ARKit
import CaptureKit
import RealityKit

extension SurfaceClass {
    /// Mapped by case, as the contract asks, not by raw value.
    init(_ classification: SurfaceClassification) {
        switch classification {
        case .wall: self = .wall
        case .floor: self = .floor
        case .ceiling: self = .ceiling
        case .table: self = .table
        case .seat: self = .seat
        case .window: self = .window
        case .door: self = .door
        case .stairs: self = .stairs
        case .bed: self = .bed
        case .cabinet: self = .cabinet
        case .homeAppliance: self = .homeAppliance
        case .tv: self = .tv
        case .plant: self = .plant
        case .none: self = .none
        @unknown default: self = .none
        }
    }
}

extension GeometrySource {
    /// The vectors as three floats each (the first three components).
    func float3s() -> [SIMD3<Float>] {
        let base = UnsafeRawPointer(buffer.contents()) + offset
        return (0..<count).map { index in
            let p = base + index * stride
            return SIMD3(p.loadUnaligned(as: Float.self),
                         p.loadUnaligned(fromByteOffset: 4, as: Float.self),
                         p.loadUnaligned(fromByteOffset: 8, as: Float.self))
        }
    }

    /// One integer per element, for classification sources (one byte or four).
    func integers() -> [Int] {
        let base = UnsafeRawPointer(buffer.contents()) + offset
        return (0..<count).map { index in
            let p = base + index * stride
            switch format {
            case .uchar, .char: return Int(p.load(as: UInt8.self))
            case .ushort, .short: return Int(p.loadUnaligned(as: UInt16.self))
            default: return Int(p.loadUnaligned(as: UInt32.self))
            }
        }
    }
}

extension GeometryElement {
    /// Triangle indices, three per face.
    func triangleIndices() -> [UInt32] {
        let base = UnsafeRawPointer(buffer.contents())
        let total = count * primitive.indexCount
        return (0..<total).map { index in
            bytesPerIndex == 2
                ? UInt32(base.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self))
                : base.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
        }
    }
}

extension MeshAnchor.Geometry {
    /// Points in the anchor's space, triangle indices, and per-face `SurfaceClass` raw values when classified.
    func localChunk() -> MeshChunk {
        let indices = faces.triangleIndices()
        var classes: [UInt8]?
        if let source = classifications, source.count == faces.count {
            classes = source.integers().map { SurfaceClass(SurfaceClassification(rawValue: $0) ?? .none).rawValue }
        }
        return MeshChunk(points: vertices.float3s(), indices: indices, classifications: classes)
    }

    /// The same in world space, given the anchor's transform.
    func worldChunk(_ originFromAnchor: simd_float4x4) -> MeshChunk {
        var chunk = localChunk()
        chunk.points = chunk.points.map(originFromAnchor.transformPoint)
        return chunk
    }
}

extension MeshChunk {
    /// A RealityKit mesh of these triangles, in the chunk's own space.
    @MainActor
    func meshResource() throws -> MeshResource {
        var descriptor = MeshDescriptor()
        descriptor.positions = MeshBuffers.Positions(points)
        descriptor.primitives = .triangles(indices)
        return try MeshResource.generate(from: [descriptor])
    }
}
