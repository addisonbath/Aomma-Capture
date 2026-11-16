import ARKit
import Observation
import RoomPlan

/// Drives a two-pass capture of a space:
///
/// 1. Room pass (detail level 1): multi-room RoomPlan scan, parametric geometry.
/// 2. Mesh pass (detail level 2): LiDAR scene reconstruction, plus recording
///    of keyframes (image, depth, pose) as raw input for detail level 3.
///
/// RoomPlan runs the session with meshing off and does not accept it being
/// turned on mid-scan, hence the separate passes. Both passes use the same
/// `ARSession`; the mesh pass relocalizes into the room pass's coordinate
/// frame through its world map.
@MainActor
@Observable
final class CaptureModel: NSObject {
    enum Phase {
        case idle
        case scanningRoom
        case scanningMesh
        case processing
        case review
    }

    private(set) var phase: Phase = .idle
    private(set) var rooms: [CapturedRoom] = []
    private(set) var meshChunks: [MeshChunk] = []
    private(set) var exportURLs: [URL] = []
    /// Number of `ARMeshAnchor`s currently in the shared session.
    private(set) var meshAnchorCount = 0
    /// Number of keyframes recorded in the mesh pass.
    private(set) var recordedFrameCount = 0
    /// True while the camera is moving fast enough to blur keyframes, which pauses recording.
    private(set) var isMovingTooFast = false
    /// False while ARKit is still relocalizing into the room pass's coordinate frame.
    private(set) var isTrackingNormal = true
    var errorMessage: String?

    let arSession: ARSession
    let captureView: RoomCaptureView
    /// Shows the mesh pass. Created when that pass starts because attaching it
    /// takes over the shared session, after which no more rooms can be scanned.
    private(set) var meshView: ARSCNView?
    private let meshRenderer = MeshRenderer()
    private var diagnostics = CaptureDiagnostics()

    /// Everything from this scan is written here: keyframes during the mesh pass, USD on export.
    private let scanFolder = URL.documentsDirectory.appending(path: "Scan-\(Int(Date.now.timeIntervalSince1970))")
    private var frameRecorder: FrameRecorder?
    private var keyframeTask: Task<Void, Never>?
    private var lastKeyframeTransform: simd_float4x4?
    /// Keyframes handed to the recorder but not yet written.
    private var pendingFrameCount = 0
    /// Consecutive keyframe checks (every 50 ms) with normal tracking.
    private var stableTrackingChecks = 0
    /// Camera pose at the previous keyframe check, for estimating motion blur.
    private var previousPose: (time: TimeInterval, transform: simd_float4x4)?
    /// Largest estimated motion blur, in pixels of the colour image, allowed in a keyframe.
    /// At 6 the median keyframe of a whole-home scan had 4 pixels of blur, which the splat reproduced.
    private static let maximumBlur: Float = 2

    override init() {
        let arSession = ARSession()
        self.arSession = arSession
        self.captureView = RoomCaptureView(frame: .zero, arSession: arSession)
        super.init()
        captureView.captureSession.delegate = self
    }

    func startRoom() {
        exportURLs = []
        captureView.captureSession.run(configuration: RoomCaptureSession.Configuration())
        phase = .scanningRoom
    }

    func finishRoom() {
        // Keep the ARSession alive so the next room stays in the same coordinate frame.
        captureView.captureSession.stop(pauseARSession: false)
        phase = .processing
    }

    func startMeshPass() async {
        exportURLs = []
        phase = .processing
        // Reconfiguring the session restarts tracking with a new world origin
        // (measured on device). Seeding it with the room pass's world map makes
        // ARKit relocalize into the original coordinate frame instead.
        let worldMap: ARWorldMap
        do {
            worldMap = try await arSession.currentWorldMap()
        } catch {
            errorMessage = error.localizedDescription
            phase = .review
            return
        }

        let meshView = ARSCNView(frame: .zero)
        meshView.session = arSession
        meshView.delegate = meshRenderer
        self.meshView = meshView

        diagnostics.switchSamples = []
        recordSwitchSample()
        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = .mesh
        configuration.initialWorldMap = worldMap
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
        arSession.run(configuration)
        isTrackingNormal = false
        phase = .scanningMesh

        do {
            frameRecorder = try FrameRecorder(folder: scanFolder.appending(path: "frames"))
        } catch {
            errorMessage = error.localizedDescription
        }
        keyframeTask = Task {
            while !Task.isCancelled {
                recordKeyframeIfNeeded()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        Task {
            for _ in 0..<150 {
                try? await Task.sleep(for: .milliseconds(33))
                recordSwitchSample()
            }
        }
    }

    private func recordSwitchSample() {
        guard let frame = arSession.currentFrame else { return }
        diagnostics.switchSamples.append(.init(frame))
    }

    /// Records the current frame if the camera has moved or turned enough
    /// since the last keyframe, so frames overlap without being near-duplicates.
    private func recordKeyframeIfNeeded() {
        guard let frameRecorder, let frame = arSession.currentFrame else { return }
        guard case .normal = frame.camera.trackingState else {
            stableTrackingChecks = 0
            return
        }
        // Poses are still settling for a moment after relocalization (the first
        // keyframe was measured 13 cm off the mesh), so wait about a second.
        stableTrackingChecks += 1

        let transform = frame.camera.transform
        guard let previous = previousPose, frame.timestamp > previous.time else {
            previousPose = previousPose ?? (frame.timestamp, transform)
            return
        }
        previousPose = (frame.timestamp, transform)
        let blur = Self.estimatedBlur(from: previous, to: (frame.timestamp, transform), camera: frame.camera)
        isMovingTooFast = blur > Self.maximumBlur
        guard !isMovingTooFast, stableTrackingChecks > 20, pendingFrameCount < 4 else { return }

        if let last = lastKeyframeTransform {
            let moved = simd_distance(transform.columns.3, last.columns.3)
            let turned = acos(min(1, simd_dot(transform.columns.2, last.columns.2)))
            guard moved > 0.05 || turned > .pi / 36 else { return }
        }
        lastKeyframeTransform = transform

        let orientation = meshView?.window?.windowScene?.interfaceOrientation ?? .landscapeRight
        let snapshot = FrameSnapshot(frame, estimatedBlur: blur, rotation: ImageRotation(orientation))
        pendingFrameCount += 1
        Task {
            do {
                try await frameRecorder.write(snapshot)
                recordedFrameCount += 1
            } catch {
                errorMessage = error.localizedDescription
            }
            pendingFrameCount -= 1
        }
    }

    /// Estimates how many pixels the image smears during the exposure, from the
    /// camera's turn rate and speed between two poses. Translation is converted
    /// to image motion assuming surfaces about 2 m away.
    private static func estimatedBlur(
        from previous: (time: TimeInterval, transform: simd_float4x4),
        to current: (time: TimeInterval, transform: simd_float4x4),
        camera: ARCamera
    ) -> Float {
        let elapsed = Float(current.time - previous.time)
        let speed = simd_distance(current.transform.columns.3, previous.transform.columns.3) / elapsed
        let turnRate = abs(simd_quatf(previous.transform.inverse * current.transform).angle) / elapsed
        return camera.intrinsics.columns.0.x * Float(camera.exposureDuration) * (turnRate + speed / 2)
    }

    func finishMeshPass() async {
        keyframeTask?.cancel()
        let anchors = arSession.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        meshChunks = anchors.map(MeshChunk.init)
        phase = .processing
        // Let in-flight keyframes finish so the index lists them.
        while pendingFrameCount > 0 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        do {
            try await frameRecorder?.writeIndex()
        } catch {
            errorMessage = error.localizedDescription
        }
        phase = .review
    }

    /// Writes each captured detail level to its own file in the scan folder.
    func export() async {
        phase = .processing
        defer { phase = .review }
        do {
            let folder = scanFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var urls: [URL] = []

            if !rooms.isEmpty {
                // Builders are not Sendable, so each call gets its own.
                let structureBuilder = StructureBuilder(options: [.beautifyObjects])
                let structure = try await structureBuilder.capturedStructure(from: rooms)
                let url = folder.appending(path: "parametric.usdz")
                try structure.export(to: url, exportOptions: .parametric)
                urls.append(url)
            }

            if !meshChunks.isEmpty {
                let url = folder.appending(path: "mesh.usda")
                let chunks = meshChunks
                try await Task.detached { try MeshUSDWriter.write(chunks, to: url) }.value
                urls.append(url)
            }

            diagnostics.rawWalls = rooms.map { $0.walls.map(CaptureDiagnostics.Wall.init) }
            let diagnosticsURL = folder.appending(path: "diagnostics.json")
            try JSONEncoder().encode(diagnostics).write(to: diagnosticsURL)
            urls.append(diagnosticsURL)

            exportURLs = urls
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshSessionStatus() {
        guard let frame = arSession.currentFrame else { return }
        meshAnchorCount = frame.anchors.count { $0 is ARMeshAnchor }
        if case .normal = frame.camera.trackingState {
            isTrackingNormal = true
        } else {
            isTrackingNormal = false
        }
    }

    private func process(_ data: CapturedRoomData) async {
        do {
            let roomBuilder = RoomBuilder(options: [.beautifyObjects])
            rooms.append(try await roomBuilder.capturedRoom(from: data))
        } catch {
            errorMessage = error.localizedDescription
        }
        phase = rooms.isEmpty ? .idle : .review
    }
}

extension CaptureModel: RoomCaptureSessionDelegate {
    nonisolated func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: (any Error)?) {
        Task { @MainActor in
            if let error {
                errorMessage = error.localizedDescription
                phase = rooms.isEmpty ? .idle : .review
                return
            }
            await process(data)
        }
    }
}
