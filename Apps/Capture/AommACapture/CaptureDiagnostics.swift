import Foundation

/// Debug data exported alongside a scan: session events, scanning load and
/// what moving poses into the final world map did.
struct CaptureDiagnostics: Codable, Sendable {
    /// Session events while scanning (interruptions, tracking changes,
    /// mesh anchors removed, failures, memory warnings), to find out why a mesh was lost.
    var sessionEvents: [SessionEvent] = []

    /// Scanning load, one sample about every 5 seconds, to see what the coverage
    /// colouring costs on the device.
    var meshPerformance: [MeshPerformance] = []
    /// What moving keyframe and shot poses into ARKit's final world map did,
    /// when the scan ended.
    var finalPoses: FinalPoses?
    /// Whether the scan placed environment probes at shots (experimental),
    /// which costs GPU time: compare `meshPerformance` with it on and off.
    var environmentProbes: Bool?

    struct FinalPoses: Codable, Sendable {
        /// Tracking state of the session's last frame, or "noFrame".
        var trackingState: String
        /// Pose anchors in the last frame.
        var poseAnchors: Int
        var keyframes = PoseCorrectionSummary()
        var shots = PoseCorrectionSummary()
    }

    struct MeshPerformance: Codable, Sendable {
        /// Seconds since boot, the clock of ARFrame timestamps.
        var time: TimeInterval
        /// Seconds the counters below cover.
        var interval: TimeInterval
        var meshAnchors: Int
        /// Anchors placed at keyframe and shot poses so far.
        var poseAnchors: Int?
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
