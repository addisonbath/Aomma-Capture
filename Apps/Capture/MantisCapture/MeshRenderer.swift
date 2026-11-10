import ARKit
import SceneKit

/// Draws the LiDAR mesh as a wireframe in an `ARSCNView` during the mesh pass.
///
/// SceneKit is used because RealityKit's `ARView` renders black on the 2020
/// iPad Pro test device.
final class MeshRenderer: NSObject, ARSCNViewDelegate {
    func renderer(_ renderer: any SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard let meshAnchor = anchor as? ARMeshAnchor else { return nil }
        let node = SCNNode()
        node.geometry = Self.geometry(from: meshAnchor.geometry)
        return node
    }

    func renderer(_ renderer: any SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        guard let meshAnchor = anchor as? ARMeshAnchor else { return }
        node.geometry = Self.geometry(from: meshAnchor.geometry)
    }

    private static func geometry(from mesh: ARMeshGeometry) -> SCNGeometry {
        let vertices = SCNGeometrySource(
            buffer: mesh.vertices.buffer,
            vertexFormat: mesh.vertices.format,
            semantic: .vertex,
            vertexCount: mesh.vertices.count,
            dataOffset: mesh.vertices.offset,
            dataStride: mesh.vertices.stride
        )
        let faces = SCNGeometryElement(
            data: Data(bytes: mesh.faces.buffer.contents(), count: mesh.faces.count * mesh.faces.indexCountPerPrimitive * mesh.faces.bytesPerIndex),
            primitiveType: .triangles,
            primitiveCount: mesh.faces.count,
            bytesPerIndex: mesh.faces.bytesPerIndex
        )
        let geometry = SCNGeometry(sources: [vertices], elements: [faces])
        let material = SCNMaterial()
        material.fillMode = .lines
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.cyan
        geometry.materials = [material]
        return geometry
    }
}
