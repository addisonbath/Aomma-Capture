import ARKit
import Observation
import RoomPlan

/// Drives a two-pass capture of a space:
///
/// 1. Room pass (detail level 1): multi-room RoomPlan scan, parametric geometry.
/// 2. Mesh pass (detail level 2): LiDAR scene reconstruction, plus recording
///    of keyframes (image, depth, pose) as raw input for detail level 3, and
///    of test shots taken on demand as ground truth for AommA.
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
    /// Number of test shots taken in the mesh pass.
    private(set) var shotCount = 0
    /// True from pressing "Test shot" until the shot is written.
    private(set) var isTakingShot = false
    /// Brief confirmation after a shot is saved, cleared after a few seconds.
    private(set) var shotMessage: String?
    /// Label stored with the next test shot, kept between shots.
    var shotLabel = ""
    /// Role of the next test shot. Reference shots come first, with the marker up.
    var shotRole = ShotRole.reference
    /// Whether the printed marker is up in the room, stored with each shot.
    var isMarkerUp = true
    /// Test shots taken so far, by role.
    private(set) var referenceShotCount = 0
    private(set) var inputShotCount = 0
    /// One printed square of the marker as measured with a ruler, in millimetres,
    /// as typed. Kept as the next scan's default, since the same print is usually reused,
    /// and starts at the designed size until something else is typed.
    var measuredSquareText = UserDefaults.standard.string(forKey: MarkerBoard.measuredSquareKey)
        .flatMap { $0.isEmpty ? nil : $0 } ?? String(format: "%g", MarkerBoard().squareMillimetres) {
        didSet { UserDefaults.standard.set(measuredSquareText, forKey: MarkerBoard.measuredSquareKey) }
    }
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
    /// Session events not yet written to `diagnostics.json`.
    private var hasUnwrittenEvents = false

    private let startDate = Date.now
    /// Everything from this scan is written here: keyframes and shots during the mesh pass, the rest on export.
    let scanFolder: URL
    private var frameRecorder: FrameRecorder?
    private var shotRecorder: ShotRecorder?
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
        scanFolder = URL.documentsDirectory.appending(path: "Scan-\(Int(startDate.timeIntervalSince1970))")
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

        meshRenderer.onSessionEvent = { [weak self] kind, detail in
            Task { @MainActor in self?.recordSessionEvent(kind, detail) }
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
        // Lets test shots be full-resolution stills.
        if let videoFormat = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            configuration.videoFormat = videoFormat
        }
        arSession.run(configuration)
        isTrackingNormal = false
        phase = .scanningMesh

        do {
            frameRecorder = try FrameRecorder(folder: scanFolder.appending(path: "frames"))
            shotRecorder = try ShotRecorder(folder: scanFolder.appending(path: "shots"))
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

    /// Adds an event to the diagnostics; they are written within a second
    /// (by `refreshSessionStatus`) so they survive the app being killed.
    func recordSessionEvent(_ kind: String, _ detail: String = "") {
        guard phase == .scanningMesh else { return }
        diagnostics.sessionEvents.append(.init(
            time: ProcessInfo.processInfo.systemUptime,
            kind: kind,
            detail: detail,
            meshAnchors: meshAnchorCount
        ))
        hasUnwrittenEvents = true
        if kind == "failed" {
            errorMessage = "The AR session failed: \(detail). Finish the mesh pass to keep what was captured."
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

        let snapshot = FrameSnapshot(frame, estimatedBlur: blur, rotation: rotation(for: transform))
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

    /// Turns stored images upright from gravity, falling back to the interface
    /// orientation when the camera points nearly straight up or down.
    private func rotation(for transform: simd_float4x4) -> ImageRotation {
        let orientation = meshView?.window?.windowScene?.interfaceOrientation ?? .landscapeRight
        return ImageRotation(transform: transform, orientation: orientation)
    }

    /// Takes a full-resolution still with its pose, intrinsics and LiDAR depth
    /// and writes it to the scan's `shots/` folder.
    func takeTestShot() async {
        guard let shotRecorder, !isTakingShot else { return }
        // Same settling time after relocalization as for keyframes.
        guard stableTrackingChecks > 20 else {
            shotMessage = "Hold on: tracking is still settling"
            return
        }
        isTakingShot = true
        defer { isTakingShot = false }

        guard let current = arSession.currentFrame else { return }
        let frame: ARFrame
        let highResolution: Bool
        do {
            frame = try await arSession.captureHighResolutionFrame()
            highResolution = true
        } catch {
            frame = current
            highResolution = false
        }
        // The high-resolution frame may carry no depth; then use the latest video frame's.
        let depthFrame = frame.sceneDepth == nil ? (arSession.currentFrame ?? current) : frame

        var blur: Float = 0
        if let previousPose, frame.timestamp > previousPose.time {
            blur = Self.estimatedBlur(from: previousPose, to: (frame.timestamp, frame.camera.transform), camera: frame.camera)
        }
        let snapshot = FrameSnapshot(frame, depthFrame: depthFrame, estimatedBlur: blur, rotation: rotation(for: frame.camera.transform))
        let trackingState = String(describing: frame.camera.trackingState)
        let worldMappingStatus = Self.name(of: frame.worldMappingStatus)
        do {
            try await shotRecorder.write(
                snapshot,
                label: shotLabel,
                role: shotRole,
                markerUp: isMarkerUp,
                highResolution: highResolution,
                depthTimestamp: depthFrame.timestamp,
                depthTransform: depthFrame.camera.transform,
                trackingState: trackingState,
                worldMappingStatus: worldMappingStatus
            )
            shotCount = await shotRecorder.count
            switch shotRole {
            case .input: inputShotCount += 1
            case .reference: referenceShotCount += 1
            }
            var message = "Saved \(shotRole.rawValue) shot \(shotCount)" + (highResolution ? "" : " (video resolution)")
            // Warned, not blocked: the user may know the marker is out of view.
            let markerInInput = shotRole == .input && isMarkerUp
            if markerInInput {
                message += ". Marker up is on: a run must not see the marker"
            }
            shotMessage = message
            Task {
                try? await Task.sleep(for: .seconds(markerInInput ? 6 : 3))
                if shotMessage == message { shotMessage = nil }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The typed square size, if it reads as a positive number (a comma is taken as a decimal point).
    var measuredSquareMillimetres: Double? {
        let text = measuredSquareText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(text), value > 0 else { return nil }
        return value
    }

    /// What to do next with the marker and shot role, following the protocol:
    /// reference shots with the marker up first, then input shots with it down.
    var shotGuidance: String {
        switch (shotRole, isMarkerUp) {
        case (.reference, false):
            "Reference shots need the marker up"
        case (.reference, true) where referenceShotCount >= 4:
            "\(referenceShotCount) reference shots. When done, take the marker down and switch to Input"
        case (.reference, true):
            "Reference shot \(referenceShotCount + 1) of 4–6, marker in view, unlike the input positions"
        case (.input, true):
            "Take the marker down, then turn off Marker up"
        case (.input, false):
            "Input shots: where a person would take a photo"
        }
    }

    private static func name(of status: ARFrame.WorldMappingStatus) -> String {
        switch status {
        case .notAvailable: "notAvailable"
        case .limited: "limited"
        case .extending: "extending"
        case .mapped: "mapped"
        @unknown default: "unknown"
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
        // Let in-flight keyframes and shots finish so the indexes list them.
        while pendingFrameCount > 0 || isTakingShot {
            try? await Task.sleep(for: .milliseconds(50))
        }
        do {
            try await frameRecorder?.writeIndex()
        } catch {
            errorMessage = error.localizedDescription
        }
        await export()
    }

    /// Writes each captured detail level to its own file in the scan folder.
    /// Runs after every room and after the mesh pass, so the folder is always
    /// complete for what has been captured so far.
    private func export() async {
        phase = .processing
        defer { phase = .review }
        do {
            let folder = scanFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var urls: [URL] = []

            if !rooms.isEmpty {
                // RoomPlan's own rooms in ARKit world space, the frame of the
                // keyframe and shot poses, before StructureBuilder places them.
                let roomsURL = folder.appending(path: "rooms.json")
                try JSONEncoder().encode(rooms).write(to: roomsURL)
                urls.append(roomsURL)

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

            urls.append(try writeDiagnostics())

            let captureURL = folder.appending(path: "capture.json")
            try await captureInfo().write(to: captureURL)
            urls.append(captureURL)

            exportURLs = urls
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func writeDiagnostics() throws -> URL {
        diagnostics.rawWalls = rooms.map { $0.walls.map(CaptureDiagnostics.Wall.init) }
        let url = scanFolder.appending(path: "diagnostics.json")
        try JSONEncoder().encode(diagnostics).write(to: url)
        hasUnwrittenEvents = false
        return url
    }

    /// Contents of `capture.json`: what made the scan and what it holds.
    private func captureInfo() async throws -> Data {
        struct App: Encodable { var version: String; var build: String }
        struct Info: Encodable {
            var app: App
            var device: String
            var os: String
            var created: Date
            var rooms: Int
            var shots: Int
            var keyframes: Int
            var marker: MarkerBoard
            var files: [String]
        }

        let bundle = Bundle.main.infoDictionary ?? [:]
        // Everything in the scan folder, including keyframes and shots, except this file.
        var files: [String] = []
        let enumerator = FileManager.default.enumerator(atPath: scanFolder.path(percentEncoded: false))
        while let path = enumerator?.nextObject() as? String {
            if enumerator?.fileAttributes?[.type] as? FileAttributeType == .typeRegular, path != "capture.json" {
                files.append(path)
            }
        }
        files.sort()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Info(
            app: App(version: bundle["CFBundleShortVersionString"] as? String ?? "", build: bundle["CFBundleVersion"] as? String ?? ""),
            device: deviceModel,
            os: UIDevice.current.systemVersion,
            created: startDate,
            rooms: rooms.count,
            shots: await shotRecorder?.count ?? 0,
            keyframes: recordedFrameCount,
            marker: MarkerBoard(measuredSquareMillimetres: measuredSquareMillimetres),
            files: files
        ))
    }

    /// Rewrites `capture.json` after the marker's square is measured in review,
    /// so the measurement need not wait for another export.
    func updateMarkerMeasurement() async {
        guard phase == .review, FileManager.default.fileExists(atPath: scanFolder.appending(path: "capture.json").path(percentEncoded: false)) else { return }
        do {
            try await captureInfo().write(to: scanFolder.appending(path: "capture.json"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshSessionStatus() {
        guard let frame = arSession.currentFrame else { return }
        let count = frame.anchors.count { $0 is ARMeshAnchor }
        if count < meshAnchorCount {
            recordSessionEvent("meshAnchorCountDropped", "\(meshAnchorCount) -> \(count)")
        }
        meshAnchorCount = count
        if hasUnwrittenEvents {
            _ = try? writeDiagnostics()
        }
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
            phase = rooms.isEmpty ? .idle : .review
            return
        }
        await export()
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
