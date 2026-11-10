import ARKit
import Observation
import RoomPlan

/// Drives a two-pass capture of a space:
///
/// 1. Room pass (detail level 1): multi-room RoomPlan scan, parametric geometry.
/// 2. Mesh pass (detail level 2): LiDAR scene reconstruction.
///
/// RoomPlan runs the session with meshing off and does not accept it being
/// turned on mid-scan, hence the separate passes. Both passes use the same
/// `ARSession`, which is never paused or reset, so everything shares one world
/// coordinate frame.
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
        arSession.run(configuration)
        isTrackingNormal = false
        phase = .scanningMesh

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

    func finishMeshPass() {
        let anchors = arSession.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        meshChunks = anchors.map(MeshChunk.init)
        phase = .review
    }

    /// Writes each captured detail level to its own file in a new folder under Documents.
    func export() async {
        phase = .processing
        defer { phase = .review }
        do {
            let folder = URL.documentsDirectory.appending(path: "Scan-\(Int(Date.now.timeIntervalSince1970))")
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
