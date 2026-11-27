import ARKit
import CaptureKit
import CoreImage

/// What a test shot is for. AommA gives input shots to a run and judges the
/// run at reference shots, which it never sees.
enum ShotRole: String, Encodable, Sendable, CaseIterable {
    /// Where a person would take a photo; taken with the marker down.
    case input
    /// Another position, unlike the inputs; taken with the marker up.
    case reference
}

/// Metadata for one test shot: the fields of `RecordedFrame`, with the same
/// conventions, plus how the shot was taken. Encoded flat, as one JSON object.
struct RecordedShot: Encodable, Sendable {
    var frame: RecordedFrame
    /// Short description typed by the user, or "".
    var label: String
    var role: ShotRole
    /// Whether the user said the printed marker (`MarkerBoard`) was up in the room.
    var markerUp: Bool
    /// Whether `ARSession.captureHighResolutionFrame` gave the image, rather than the video frame.
    var highResolution: Bool
    /// Timestamp of the frame the depth and confidence came from.
    var depthTimestamp: TimeInterval
    /// That frame's camera-to-world transform, column-major, turned like the image.
    var depthTransform: [Float]
    var rotation: ImageRotation
    var trackingState: String
    var worldMappingStatus: String

    private enum CodingKeys: String, CodingKey {
        case label, role, markerUp, highResolution, depthTimestamp, depthTransform, rotation, trackingState, worldMappingStatus
    }

    func encode(to encoder: any Encoder) throws {
        try frame.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(role, forKey: .role)
        try container.encode(markerUp, forKey: .markerUp)
        try container.encode(highResolution, forKey: .highResolution)
        try container.encode(depthTimestamp, forKey: .depthTimestamp)
        try container.encode(depthTransform, forKey: .depthTransform)
        try container.encode(rotation, forKey: .rotation)
        try container.encode(trackingState, forKey: .trackingState)
        try container.encode(worldMappingStatus, forKey: .worldMappingStatus)
    }
}

/// Writes test shots: full-resolution stills taken where a person would take
/// a photo, with pose, intrinsics and LiDAR depth in the scan's world frame,
/// as ground truth for AommA. Files are laid out as for keyframes, and the
/// index `shots.json` is rewritten after every shot so a crash loses nothing.
actor ShotRecorder {
    private let folder: URL
    private let context = CIContext()
    private var shots: [RecordedShot] = []

    init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var count: Int { shots.count }

    func write(
        _ snapshot: FrameSnapshot,
        label: String,
        role: ShotRole,
        markerUp: Bool,
        highResolution: Bool,
        depthTimestamp: TimeInterval,
        depthTransform: simd_float4x4,
        trackingState: String,
        worldMappingStatus: String
    ) throws {
        let name = String(format: "%03d", shots.count)
        let frame = try FrameRecorder.write(snapshot, name: name, to: folder, context: context)
        shots.append(RecordedShot(
            frame: frame,
            label: label,
            role: role,
            markerUp: markerUp,
            highResolution: highResolution,
            depthTimestamp: depthTimestamp,
            depthTransform: flatten(snapshot.rotation.transform(depthTransform)),
            rotation: snapshot.rotation,
            trackingState: trackingState,
            worldMappingStatus: worldMappingStatus
        ))
        try JSONEncoder().encode(shots).write(to: folder.appending(path: "shots.json"))
    }
}
