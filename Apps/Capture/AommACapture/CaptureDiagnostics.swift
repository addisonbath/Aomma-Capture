import ARKit
import RoomPlan

/// Data exported alongside a scan to find out why the room and mesh passes
/// come out offset from each other.
struct CaptureDiagnostics: Codable, Sendable {
    struct Wall: Codable, Sendable {
        /// Column-major 4x4 transform in ARKit world space.
        var transform: [Float]
        var dimensions: [Float]
    }

    struct PoseSample: Codable, Sendable {
        var time: TimeInterval
        var position: [Float]
        var tracking: String
    }

    /// Walls of each room as RoomPlan returned them, before `StructureBuilder`
    /// and USD export. Differences from `parametric.usdz` mean the export moved them.
    var rawWalls: [[Wall]] = []
    /// Camera poses from just before the session is reconfigured for the mesh
    /// pass until a few seconds after. With the device held still, any change
    /// in position is a tracking jump.
    var switchSamples: [PoseSample] = []
    /// Session events during the mesh pass (interruptions, tracking changes,
    /// mesh anchors removed, failures, memory warnings), to find out why a mesh was lost.
    var sessionEvents: [SessionEvent] = []

    /// Mesh-pass load, one sample about every 5 seconds, to see what the coverage
    /// colouring costs on the device.
    var meshPerformance: [MeshPerformance] = []

    struct MeshPerformance: Codable, Sendable {
        /// Seconds since boot, the clock of ARFrame timestamps.
        var time: TimeInterval
        /// Seconds the counters below cover.
        var interval: TimeInterval
        var meshAnchors: Int
        /// ARKit's mesh anchor updates, each rebuilding that chunk's geometry.
        var anchorUpdates: Int
        /// Chunks recoloured because their coverage changed without an ARKit update.
        var recolours: Int
        /// Vertices coloured.
        var vertices: Int
        /// Total and longest colouring of one mesh, on a background queue.
        var colourMilliseconds: Double
        var maxColourMilliseconds: Double
        /// Total and longest time per frame putting coloured meshes on screen, on SceneKit's render thread.
        var applyMilliseconds: Double
        var maxApplyMilliseconds: Double
        var renderedFrames: Int
        /// Depth maps added to the coverage grid, and the time spent adding them.
        var coverageFrames: Int
        var coverageMilliseconds: Double
        var maxCoverageMilliseconds: Double
        var coverageCells: Int
        var wellMeasuredFraction: Float
    }

    struct SessionEvent: Codable, Sendable {
        /// Seconds since boot, the clock of ARFrame timestamps.
        var time: TimeInterval
        var kind: String
        var detail: String
        /// Mesh anchors in the session when the event was recorded.
        var meshAnchors: Int
    }
}

extension CaptureDiagnostics.Wall {
    init(_ surface: CapturedRoom.Surface) {
        let t = surface.transform
        transform = [t.columns.0, t.columns.1, t.columns.2, t.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
        dimensions = [surface.dimensions.x, surface.dimensions.y, surface.dimensions.z]
    }
}

extension CaptureDiagnostics.PoseSample {
    init(_ frame: ARFrame) {
        let p = frame.camera.transform.columns.3
        time = frame.timestamp
        position = [p.x, p.y, p.z]
        tracking = String(describing: frame.camera.trackingState)
    }
}
