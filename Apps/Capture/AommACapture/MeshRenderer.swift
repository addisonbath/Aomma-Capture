import ARKit
import CaptureKit
import SceneKit
import Synchronization

/// Draws the LiDAR mesh in an `ARSCNView` during the mesh pass, as a wireframe
/// coloured by how well each part has been measured (`CoverageTracker`): red
/// where unseen, through amber, to green. See-through filled faces were tried
/// and were hard to see over the camera image.
///
/// SceneKit is used because RealityKit's `ARView` renders black on the 2020
/// iPad Pro test device.
///
/// It is also the session observer for that pass, since `ARSCNView` forwards
/// session events to its delegate: it asks ARKit to relocalize after an
/// interruption rather than reset tracking (which drops the mesh), and reports
/// events worth recording through `onSessionEvent`.
///
/// Unchecked Sendable: its callbacks run on SceneKit's render thread and its
/// colouring queue. Everything they share is in `state`, behind a mutex, except
/// `onSessionEvent` and `coverage`, which are set before the session runs.
final class MeshRenderer: NSObject, ARSCNViewDelegate, @unchecked Sendable {
    /// Called with an event kind and detail, on any thread.
    var onSessionEvent: (@Sendable (_ kind: String, _ detail: String) -> Void)?
    /// Set before the mesh pass starts; read on the render thread.
    nonisolated(unsafe) var coverage: CoverageTracker?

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
        state.withLock { state in
            state.entries.removeValue(forKey: anchor.identifier)
            state.queued.removeValue(forKey: anchor.identifier)
            state.ready.removeValue(forKey: anchor.identifier)
        }
        onSessionEvent?("meshAnchorRemoved", anchor.identifier.uuidString)
    }

    func renderer(_ renderer: any SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard let meshAnchor = anchor as? ARMeshAnchor else { return nil }
        let node = SCNNode()
        state.withLock { $0.entries[meshAnchor.identifier] = Entry(node: node, anchor: meshAnchor, blocks: []) }
        enqueue(meshAnchor, isUpdate: false)
        return node
    }

    /// The node keeps its current geometry until the update's colours are ready, so it never flashes uncoloured.
    func renderer(_ renderer: any SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        guard let meshAnchor = anchor as? ARMeshAnchor else { return }
        state.withLock { $0.entries[meshAnchor.identifier]?.anchor = meshAnchor }
        enqueue(meshAnchor, isUpdate: true)
    }

    /// Puts finished meshes on screen and, every half second, queues a
    /// recolour of meshes where coverage changed but ARKit has not updated the anchor.
    func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        let start = ContinuousClock.now
        var recolour: [ARMeshAnchor] = []
        let finished: [(SCNNode, Prepared)] = state.withLock { state in
            state.stats.renderedFrames += 1
            if time - state.lastChangeCheck >= 0.5, let coverage {
                state.lastChangeCheck = time
                let changed = coverage.takeChangedBlocks()
                if !changed.isEmpty {
                    for entry in state.entries.values where !entry.blocks.isDisjoint(with: changed) {
                        recolour.append(entry.anchor)
                    }
                }
            }
            var finished: [(SCNNode, Prepared)] = []
            while finished.count < Self.meshesPerFrame, let (id, prepared) = state.ready.popFirst() {
                // Only the colours for the anchor currently on that node are shown.
                if let entry = state.entries[id], entry.anchor === prepared.anchor {
                    state.entries[id]?.blocks = prepared.blocks
                    finished.append((entry.node, prepared))
                }
            }
            return finished
        }
        for anchor in recolour {
            enqueue(anchor, isRecolour: true)
        }
        guard !finished.isEmpty else { return }
        for (node, prepared) in finished {
            let mesh = prepared.anchor.geometry
            let vertices = SCNGeometrySource(
                buffer: mesh.vertices.buffer,
                vertexFormat: mesh.vertices.format,
                semantic: .vertex,
                vertexCount: mesh.vertices.count,
                dataOffset: mesh.vertices.offset,
                dataStride: mesh.vertices.stride
            )
            let faces = SCNGeometryElement(
                data: prepared.faces,
                primitiveType: .triangles,
                primitiveCount: mesh.faces.count,
                bytesPerIndex: mesh.faces.bytesPerIndex
            )
            let colours = SCNGeometrySource(
                data: prepared.colours,
                semantic: .color,
                vectorCount: mesh.vertices.count,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD4<Float>>.stride
            )
            let geometry = SCNGeometry(sources: [vertices, colours], elements: [faces])
            geometry.materials = [material]
            node.geometry = geometry
        }
        let seconds = Self.seconds(ContinuousClock.now - start)
        state.withLock { state in
            state.stats.applySeconds += seconds
            state.stats.maxApplySeconds = max(state.stats.maxApplySeconds, seconds)
        }
    }

    /// Counters since the last call, for `diagnostics.json`.
    func takeStats() -> Stats {
        state.withLock { state in
            defer { state.stats = Stats() }
            return state.stats
        }
    }

    struct Stats: Sendable {
        var anchorUpdates = 0
        var recolours = 0
        var vertices = 0
        /// Colouring, on the background queue.
        var colourSeconds: Double = 0
        var maxColourSeconds: Double = 0
        /// Putting finished meshes on screen, on the render thread.
        var applySeconds: Double = 0
        var maxApplySeconds: Double = 0
        var renderedFrames = 0
    }

    /// Unchecked because nodes are only touched on SceneKit's render thread,
    /// where every renderer callback runs, and anchors are immutable.
    private struct Entry: @unchecked Sendable {
        var node: SCNNode
        /// The newest anchor ARKit gave for this node.
        var anchor: ARMeshAnchor
        /// Coverage blocks the mesh on screen spans.
        var blocks: Set<SIMD3<Int32>>
    }

    /// A mesh coloured off the render thread, ready to be put on screen.
    private struct Prepared: @unchecked Sendable {
        var anchor: ARMeshAnchor
        var faces: Data
        /// RGBA as four Floats per vertex. One byte per component drew white
        /// instead of amber and green on device.
        var colours: Data
        var blocks: Set<SIMD3<Int32>>
    }

    private struct State {
        var entries: [UUID: Entry] = [:]
        /// Anchors waiting to be coloured, newest per anchor ID.
        var queued: [UUID: ARMeshAnchor] = [:]
        var isColouring = false
        var ready: [UUID: Prepared] = [:]
        var lastChangeCheck: TimeInterval = 0
        var stats = Stats()
    }

    private let state = Mutex(State())
    private let colouringQueue = DispatchQueue(label: "MeshRenderer.colouring", qos: .userInitiated)
    /// Finished meshes put on screen per frame, so no frame does much.
    private static let meshesPerFrame = 2

    /// Shared by every chunk: unlit wireframe, coloured by vertex.
    private let material: SCNMaterial = {
        let material = SCNMaterial()
        material.fillMode = .lines
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.white
        return material
    }()

    /// Queues an anchor for colouring. A newer anchor for the same ID replaces a queued older one.
    private func enqueue(_ anchor: ARMeshAnchor, isUpdate: Bool = false, isRecolour: Bool = false) {
        let start = state.withLock { state -> Bool in
            if isUpdate { state.stats.anchorUpdates += 1 }
            if isRecolour { state.stats.recolours += 1 }
            state.queued[anchor.identifier] = anchor
            guard !state.isColouring else { return false }
            state.isColouring = true
            return true
        }
        if start {
            colouringQueue.async { [weak self] in self?.colourQueued() }
        }
    }

    /// Colours queued anchors one at a time until none are left.
    private func colourQueued() {
        while true {
            let next: ARMeshAnchor? = state.withLock { state in
                guard let (_, anchor) = state.queued.popFirst() else {
                    state.isColouring = false
                    return nil
                }
                return anchor
            }
            guard let anchor = next else { return }
            let start = ContinuousClock.now
            let prepared = Self.prepare(anchor, coverage: coverage)
            let seconds = Self.seconds(ContinuousClock.now - start)
            state.withLock { state in
                state.ready[anchor.identifier] = prepared
                state.stats.vertices += anchor.geometry.vertices.count
                state.stats.colourSeconds += seconds
                state.stats.maxColourSeconds = max(state.stats.maxColourSeconds, seconds)
            }
        }
    }

    /// Copies the faces, colours each vertex by its coverage score, and finds
    /// the coverage blocks the mesh's bounding box spans. The score searches
    /// neighbouring cells, as the export does: with one cell only, vertices that
    /// shifted a centimetre as ARKit refined the mesh turned from green to red.
    private static func prepare(_ anchor: ARMeshAnchor, coverage: CoverageTracker?) -> Prepared {
        let mesh = anchor.geometry
        let faces = Data(bytes: mesh.faces.buffer.contents(), count: mesh.faces.count * mesh.faces.indexCountPerPrimitive * mesh.faces.bytesPerIndex)
        let vertices = mesh.vertices
        let transform = anchor.transform
        let bytes = UnsafeRawPointer(vertices.buffer.contents()) + vertices.offset
        var points = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        var low = SIMD3<Float>(repeating: .infinity)
        var high = SIMD3<Float>(repeating: -.infinity)
        for index in 0..<vertices.count {
            let offset = index * vertices.stride
            let world = transform * SIMD4(
                bytes.loadUnaligned(fromByteOffset: offset, as: Float.self),
                bytes.loadUnaligned(fromByteOffset: offset + 4, as: Float.self),
                bytes.loadUnaligned(fromByteOffset: offset + 8, as: Float.self),
                1
            )
            let point = SIMD3(world.x, world.y, world.z)
            points[index] = point
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
        let (scores, blocks) = coverage?.read { grid -> ([Float], Set<SIMD3<Int32>>) in
            let scores = points.map { grid.score(at: $0) }
            var blocks = Set<SIMD3<Int32>>()
            if !points.isEmpty {
                let first = grid.blockKey(low)
                let last = grid.blockKey(high)
                for x in first.x...last.x {
                    for y in first.y...last.y {
                        for z in first.z...last.z {
                            blocks.insert(SIMD3(x, y, z))
                        }
                    }
                }
            }
            return (scores, blocks)
        } ?? ([Float](repeating: 0, count: points.count), [])
        let colours = scores.map { Self.palette[min(10, Int($0 * 10))] }.withUnsafeBytes { Data($0) }
        return Prepared(anchor: anchor, faces: faces, colours: colours, blocks: blocks)
    }

    /// The colour for each tenth of score, worked out once.
    private static let palette: [SIMD4<Float>] = (0...10).map { colour(for: Float($0) / 10) }

    /// Red (unseen) through amber to green (well measured), in tenths.
    private static func colour(for score: Float) -> SIMD4<Float> {
        let s = (score * 10).rounded(.down) / 10
        let red = SIMD3<Float>(0.95, 0.2, 0.15)
        let amber = SIMD3<Float>(1, 0.8, 0.1)
        let green = SIMD3<Float>(0.2, 0.85, 0.35)
        let rgb = s < 0.5 ? simd_mix(red, amber, SIMD3(repeating: s * 2)) : simd_mix(amber, green, SIMD3(repeating: (s - 0.5) * 2))
        return SIMD4(rgb, 1)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
