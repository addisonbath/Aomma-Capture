import ARKit
import CaptureKit

extension MeshChunk {
    /// One LiDAR mesh anchor's triangles, copied out of ARKit with points in world space,
    /// and each face's classification when the session classifies the mesh.
    init(_ anchor: ARMeshAnchor) {
        let vertices = anchor.geometry.vertices
        let transform = anchor.transform
        let vertexBytes = UnsafeRawPointer(vertices.buffer.contents()) + vertices.offset
        let points = (0..<vertices.count).map { index in
            let offset = index * vertices.stride
            let x = vertexBytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
            let y = vertexBytes.loadUnaligned(fromByteOffset: offset + 4, as: Float.self)
            let z = vertexBytes.loadUnaligned(fromByteOffset: offset + 8, as: Float.self)
            let world = transform * SIMD4(x, y, z, 1)
            return SIMD3(world.x, world.y, world.z)
        }

        let faces = anchor.geometry.faces
        let indexBytes = UnsafeRawPointer(faces.buffer.contents())
        let indices = (0..<faces.count * faces.indexCountPerPrimitive).map { index in
            let offset = index * faces.bytesPerIndex
            return faces.bytesPerIndex == 2
                ? UInt32(indexBytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                : indexBytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }

        // One UInt8 ARMeshClassification per face, when the session classifies the mesh.
        var classifications: [UInt8]?
        if let source = anchor.geometry.classification, source.count == faces.count {
            let bytes = UnsafeRawPointer(source.buffer.contents()) + source.offset
            classifications = (0..<source.count).map { face in
                let raw = bytes.load(fromByteOffset: face * source.stride, as: UInt8.self)
                return SurfaceClass(ARMeshClassification(rawValue: Int(raw)) ?? .none).rawValue
            }
        }
        self.init(points: points, indices: indices, classifications: classifications)
    }
}

extension SurfaceClass {
    /// Mapped by case, as the contract asks, not by raw value.
    init(_ classification: ARMeshClassification) {
        switch classification {
        case .wall: self = .wall
        case .floor: self = .floor
        case .ceiling: self = .ceiling
        case .table: self = .table
        case .seat: self = .seat
        case .window: self = .window
        case .door: self = .door
        case .none: self = .none
        @unknown default: self = .none
        }
    }
}
