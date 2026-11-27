import ARKit
import CaptureKit
import Observation
import QuartzCore

/// One plane anchor in `planes.json`.
struct RecordedPlane: Codable, Sendable {
    var id: UUID
    /// Plane-to-world transform, column-major. The plane lies in its x-z plane, normal +Y.
    var transform: [Float]
    /// "horizontal", "vertical" or "slanted".
    var alignment: String
    /// A `SurfaceClass` name, such as "wall".
    var classification: String
    var extent: Extent
    /// The plane's outline as a small mesh, in world space.
    var vertices: [[Float]]
    var faces: [UInt32]
    /// The room anchor that lists this plane, if any.
    var room: UUID?

    struct Extent: Codable, Sendable {
        var width: Float
        var height: Float
        /// Extent-to-plane transform, column-major.
        var transform: [Float]
    }
}

/// One room anchor in `roomsVision.json`.
struct RecordedRoom: Codable, Sendable {
    var id: UUID
    var transform: [Float]
    var isCurrentRoom: Bool
    var planeAnchorIDs: [UUID]
    var meshAnchorIDs: [UUID]
    /// The room's boundary mesh, in world space.
    var vertices: [[Float]]
    var faces: [UInt32]
}

/// One head pose in `poses.json`.
struct RecordedPose: Codable, Sendable {
    /// Seconds since boot, the clock of ARKit timestamps.
    var timestamp: TimeInterval
    /// Device-to-world transform, column-major. Device axes: x right, y up, looking down −z.
    var transform: [Float]
}

/// Records a light scan on Apple Vision Pro: the reconstructed mesh with each face's
/// class, plane anchors, room anchors and the head-pose trajectory, all in the
/// session's world frame, and writes them as a scan folder (`docs/scan-contract.md`).
///
/// No RoomPlan, LiDAR depth or camera images exist here, so there is no
/// `parametric.usdz`, `rooms.json`, `frames/` or `shots/`.
@MainActor
@Observable
final class VisionCapture {
    enum Phase { case idle, recording, saving, saved }

    private(set) var phase = Phase.idle
    private(set) var folder = ScanFolder()
    private(set) var poses: [RecordedPose] = []
    /// Every mesh anchor seen while recording, kept even if ARKit later drops it out of range.
    private var meshes: [UUID: MeshAnchor] = [:]
    private var planes: [UUID: PlaneAnchor] = [:]
    var errorMessage: String?

    var meshCount: Int { meshes.count }
    var planeCount: Int { planes.count }

    private var poseTask: Task<Void, Never>?

    func start(session: SpatialSession) {
        folder = ScanFolder()
        poses = []
        meshes = session.meshAnchors
        planes = session.planeAnchors
        session.onMeshAnchor = { [weak self] anchor, event in
            guard let self, self.phase == .recording, event != .removed else { return }
            self.meshes[anchor.id] = anchor
        }
        session.onPlaneAnchor = { [weak self] anchor, event in
            guard let self, self.phase == .recording, event != .removed else { return }
            self.planes[anchor.id] = anchor
        }
        phase = .recording
        poseTask = Task { [weak self] in
            // 10 Hz.
            while !Task.isCancelled {
                if let pose = session.headPose() {
                    self?.poses.append(RecordedPose(timestamp: CACurrentMediaTime(), transform: flatten(pose)))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func finish(session: SpatialSession) async {
        poseTask?.cancel()
        session.onMeshAnchor = nil
        session.onPlaneAnchor = nil
        phase = .saving
        let rooms = Array(session.roomAnchors.values)
        do {
            try await write(rooms: rooms)
            phase = .saved
        } catch {
            errorMessage = error.localizedDescription
            phase = .idle
        }
    }

    func reset() {
        phase = .idle
        meshes = [:]
        planes = [:]
        poses = []
    }

    private func write(rooms: [RoomAnchor]) async throws {
        let url = folder.url
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        let chunks = meshes.values.map { $0.geometry.worldChunk($0.originFromAnchorTransform) }
        if !chunks.isEmpty {
            let meshURL = url.appending(path: "mesh.usda")
            try await Task.detached { try MeshUSDWriter.write(chunks, to: meshURL) }.value
        }

        var roomOfPlane: [UUID: UUID] = [:]
        for room in rooms {
            for plane in room.planeAnchorIDs { roomOfPlane[plane] = room.id }
        }
        let recordedPlanes = planes.values.map { plane in
            let world = plane.originFromAnchorTransform
            let extent = plane.geometry.extent
            return RecordedPlane(
                id: plane.id,
                transform: flatten(world),
                alignment: String(describing: plane.alignment),
                classification: SurfaceClass(plane.surfaceClassification).name,
                extent: .init(width: extent.width, height: extent.height, transform: flatten(extent.anchorFromExtentTransform)),
                vertices: plane.geometry.meshVertices.float3s().map { let p = world.transformPoint($0); return [p.x, p.y, p.z] },
                faces: plane.geometry.meshFaces.triangleIndices(),
                room: roomOfPlane[plane.id]
            )
        }
        let recordedRooms = rooms.map { room in
            let chunk = room.geometry.worldChunk(room.originFromAnchorTransform)
            return RecordedRoom(
                id: room.id,
                transform: flatten(room.originFromAnchorTransform),
                isCurrentRoom: room.isCurrentRoom,
                planeAnchorIDs: room.planeAnchorIDs,
                meshAnchorIDs: room.meshAnchorIDs,
                vertices: chunk.points.map { [$0.x, $0.y, $0.z] },
                faces: chunk.indices
            )
        }
        let encoder = JSONEncoder()
        try encoder.encode(recordedPlanes).write(to: url.appending(path: "planes.json"))
        try encoder.encode(recordedRooms).write(to: url.appending(path: "roomsVision.json"))
        try encoder.encode(poses).write(to: url.appending(path: "poses.json"))

        try folder.writeManifest()
        try folder.writeCaptureInfo(CaptureInfo(
            created: folder.created,
            rooms: recordedRooms.count,
            planes: recordedPlanes.count,
            poses: poses.count
        ))
    }
}
