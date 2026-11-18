import ARKit
import SceneKit

/// Draws the LiDAR mesh as a wireframe in an `ARSCNView` during the mesh pass.
///
/// SceneKit is used because RealityKit's `ARView` renders black on the 2020
/// iPad Pro test device.
///
/// It is also the session observer for that pass, since `ARSCNView` forwards
/// session events to its delegate: it asks ARKit to relocalize after an
/// interruption rather than reset tracking (which drops the mesh), and reports
/// events worth recording through `onSessionEvent`.
final class MeshRenderer: NSObject, ARSCNViewDelegate {
    /// Called with an event kind and detail, on any thread.
    var onSessionEvent: (@Sendable (_ kind: String, _ detail: String) -> Void)?

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    func sessionWasInterrupted(_ session: ARSession) {
        onSessionEvent?("interrupted", "")
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        onSessionEvent?("interruptionEnded", "")
    }

    func session(_ session: ARSession, didFailWithError error: any Error) {
        onSessionEvent?("failed", error.localizedDescription)
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        onSessionEvent?("trackingState", String(describing: camera.trackingState))
    }

    func renderer(_ renderer: any SCNSceneRenderer, didRemove node: SCNNode, for anchor: ARAnchor) {
        guard anchor is ARMeshAnchor else { return }
        onSessionEvent?("meshAnchorRemoved", anchor.identifier.uuidString)
    }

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
