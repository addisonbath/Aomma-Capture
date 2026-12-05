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
    /// Whether `ARSession.captureHighResolutionFrame` gave the image, rather than the video frame.
    var highResolution: Bool
    /// Timestamp of the frame the depth and confidence came from.
    var depthTimestamp: TimeInterval
    /// That frame's camera-to-world transform, column-major, turned like the image.
    /// Corrected with `transform` when the session ends.
    var depthTransform: [Float]
    /// `depthTransform` as it was when the shot was taken.
    var captureDepthTransform: [Float]
    var rotation: ImageRotation
    var trackingState: String
    var worldMappingStatus: String
    /// ARKit's environment probe at the shot, saved when the scan ends.
    var environmentProbe: EnvironmentProbeRecord?
    /// The anchor placed at the shot's camera pose; not written.
    var anchor: PoseAnchor?

    private enum CodingKeys: String, CodingKey {
        case label, role, highResolution, depthTimestamp, depthTransform, captureDepthTransform, rotation, trackingState, worldMappingStatus, environmentProbe
    }

    func encode(to encoder: any Encoder) throws {
        try frame.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(role, forKey: .role)
        try container.encode(highResolution, forKey: .highResolution)
        try container.encode(depthTimestamp, forKey: .depthTimestamp)
        try container.encode(depthTransform, forKey: .depthTransform)
        try container.encode(captureDepthTransform, forKey: .captureDepthTransform)
        try container.encode(rotation, forKey: .rotation)
        try container.encode(trackingState, forKey: .trackingState)
        try container.encode(worldMappingStatus, forKey: .worldMappingStatus)
        try container.encodeIfPresent(environmentProbe, forKey: .environmentProbe)
    }
}

/// Writes test shots: full-resolution stills taken where a person would take
/// a photo, with pose, intrinsics and LiDAR depth in the scan's world frame,
/// as ground truth for AommA. Files are laid out as for keyframes, and the
/// index `shots.json` is rewritten after every shot so a crash loses nothing.
/// Until the session ends the poses are those at capture time; then
/// `applyFinalPoses` moves them into ARKit's final world map.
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
        highResolution: Bool,
        depthTimestamp: TimeInterval,
        depthTransform: simd_float4x4,
        trackingState: String,
        worldMappingStatus: String,
        anchor: PoseAnchor?
    ) throws -> String {
        let name = String(format: "%03d", shots.count)
        var frame = try FrameRecorder.write(snapshot, name: name, to: folder, context: context)
        let depthPose = flatten(snapshot.rotation.transform(depthTransform))
        frame.poseAnchor = anchor == nil ? nil : name
        shots.append(RecordedShot(
            frame: frame,
            label: label,
            role: role,
            highResolution: highResolution,
            depthTimestamp: depthTimestamp,
            depthTransform: depthPose,
            captureDepthTransform: depthPose,
            rotation: snapshot.rotation,
            trackingState: trackingState,
            worldMappingStatus: worldMappingStatus,
            anchor: anchor
        ))
        try writeIndex()
        return name
    }

    /// Moves every shot's poses (image and depth frame) into ARKit's final
    /// world map, from its own anchor in `anchors` (the pose anchors in the
    /// session's last frame, by identifier), and rewrites `shots.json`. A shot
    /// whose anchor is gone keeps its capture-time poses.
    func applyFinalPoses(_ anchors: [UUID: simd_float4x4], note: String?) throws -> PoseCorrectionSummary {
        var summary = PoseCorrectionSummary()
        for index in shots.indices {
            let shot = shots[index]
            let correction = shot.anchor.flatMap { anchor in
                anchors[anchor.identifier].map { AnchorCorrection(placed: anchor.placed, now: $0) }
            }
            summary.add(shots[index].frame.applyCorrection(correction, anchor: shot.frame.name, note: note))
            if let correction, let depthPose = matrix(fromFlat: shot.captureDepthTransform) {
                shots[index].depthTransform = flatten(correction.apply(depthPose))
            } else {
                shots[index].depthTransform = shot.captureDepthTransform
            }
        }
        try writeIndex()
        return summary
    }

    /// Records each shot's environment probe, by shot name, and rewrites `shots.json`.
    func setEnvironmentProbes(_ probes: [String: EnvironmentProbeRecord]) throws {
        for index in shots.indices {
            if let probe = probes[shots[index].frame.name] { shots[index].environmentProbe = probe }
        }
        try writeIndex()
    }

    /// Every shot as a camera for `shots.usda`, with its current poses: call
    /// after `applyFinalPoses` so they are in ARKit's final world map.
    func cameras() -> [ShotCamera] {
        shots.compactMap { shot in
            let frame = shot.frame
            guard let transform = matrix(fromFlat: frame.transform), frame.intrinsics.count == 9, frame.imageSize.count == 2 else { return nil }
            let k = frame.intrinsics
            return ShotCamera(
                name: frame.name,
                role: shot.role.rawValue,
                label: shot.label,
                transform: transform,
                intrinsics: simd_float3x3(columns: ([k[0], k[1], k[2]], [k[3], k[4], k[5]], [k[6], k[7], k[8]])),
                imageSize: SIMD2(frame.imageSize[0], frame.imageSize[1]),
                imagePath: "shots/\(frame.name).jpg",
                timestamp: frame.timestamp,
                poseSource: frame.poseSource?.rawValue,
                lightEstimate: frame.lightEstimate.map {
                    ShotCamera.Light(ambientIntensity: $0.ambientIntensity, ambientColorTemperature: $0.ambientColorTemperature)
                },
                environmentMap: shot.environmentProbe?.file
            )
        }
    }

    private func writeIndex() throws {
        try JSONEncoder().encode(shots).write(to: folder.appending(path: "shots.json"))
    }
}
