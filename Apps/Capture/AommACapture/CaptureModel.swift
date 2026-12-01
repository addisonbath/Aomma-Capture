import ARKit
import CaptureKit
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
    /// Role of the next test shot. Reference shots come first, with the marker
    /// up; input shots follow, with it down.
    var shotRole = ShotRole.reference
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
    /// How usable the latest LiDAR depth map was, for hints while scanning.
    private(set) var depthQuality: DepthQuality?
    /// Share of the surfaces seen so far that are well measured.
    private(set) var wellMeasuredFraction: Float = 0
    var errorMessage: String?

    let arSession: ARSession
    let captureView: RoomCaptureView
    /// Shows the mesh pass. Created when that pass starts because attaching it
    /// takes over the shared session, after which no more rooms can be scanned.
    private(set) var meshView: ARSCNView?
    private let meshRenderer = MeshRenderer()
    /// How well each part of the space has been measured, from the mesh pass's depth maps.
    private let coverage = CoverageTracker()
    private var isMeasuringCoverage = false
    private var lastCoverageTime: TimeInterval = 0
    /// Coverage timings since the last `meshPerformance` sample.
    private var coverageFrames = 0
    private var coverageSeconds: Double = 0
    private var maxCoverageSeconds: Double = 0
    private var lastPerformanceSample: TimeInterval?
    private var diagnostics = CaptureDiagnostics()
    /// Session events not yet written to `diagnostics.json`.
    private var hasUnwrittenEvents = false

    private let folder = ScanFolder()
    /// Everything from this scan is written here: keyframes and shots during the mesh pass, the rest on export.
    var scanFolder: URL { folder.url }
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
    /// Largest estimated motion blur at which depth still counts towards coverage.
    /// LiDAR depth tolerates far more motion than a sharp colour image; at 2
    /// pixels most depth maps in the first test were skipped.
    private static let maximumCoverageBlur: Float = 8
    /// Estimated motion blur at the latest keyframe check, in pixels.
    private var estimatedBlur: Float = 0
    /// Time and camera position of the last keyframe given an anchor.
    private var lastAnchoredKeyframe: (time: TimeInterval, position: SIMD3<Float>)?
    /// A keyframe gets an anchor when it is this far (metres) or this long
    /// (seconds) from the last one that did. Every shot gets one.
    private static let keyframeAnchorSpacing: Float = 0.5
    private static let keyframeAnchorInterval: TimeInterval = 2
    /// Shot names by their anchor, for the diagnostics.
    private var shotAnchorNames: [UUID: String] = [:]
    /// Each pose anchor's transform at the last check, to log when ARKit moves them.
    private var poseAnchorTransforms: [UUID: simd_float4x4] = [:]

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

        meshRenderer.onSessionEvent = { [weak self] kind, detail in
            Task { @MainActor in self?.recordSessionEvent(kind, detail) }
        }
        meshRenderer.coverage = coverage
        let meshView = ARSCNView(frame: .zero)
        meshView.session = arSession
        meshView.delegate = meshRenderer
        self.meshView = meshView

        diagnostics.switchSamples = []
        recordSwitchSample()
        let configuration = ARWorldTrackingConfiguration()
        // Classified, so mesh.usda carries what each face is (wall, floor, table...).
        configuration.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            ? .meshWithClassification : .mesh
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
                measureCoverageIfDue()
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
        estimatedBlur = blur
        isMovingTooFast = blur > Self.maximumBlur
        guard !isMovingTooFast, stableTrackingChecks > 20, pendingFrameCount < 4 else { return }

        if let last = lastKeyframeTransform {
            let moved = simd_distance(transform.columns.3, last.columns.3)
            let turned = acos(min(1, simd_dot(transform.columns.2, last.columns.2)))
            guard moved > 0.05 || turned > .pi / 36 else { return }
        }
        lastKeyframeTransform = transform

        var anchor: PoseAnchor?
        if lastAnchoredKeyframe.map({ last in
            frame.timestamp - last.time >= Self.keyframeAnchorInterval
                || simd_distance(transform.position, last.position) >= Self.keyframeAnchorSpacing
        }) ?? true {
            anchor = addPoseAnchor(at: transform)
            lastAnchoredKeyframe = (frame.timestamp, transform.position)
        }

        let snapshot = FrameSnapshot(frame, estimatedBlur: blur, rotation: rotation(for: transform))
        pendingFrameCount += 1
        Task {
            do {
                try await frameRecorder.write(snapshot, anchor: anchor)
                recordedFrameCount += 1
            } catch {
                errorMessage = error.localizedDescription
            }
            pendingFrameCount -= 1
        }
    }

    /// Adds an anchor at a camera pose. ARKit keeps anchors in step with its
    /// world map as it refines it, so when the session ends the anchor tells
    /// where that pose is in the final map.
    private func addPoseAnchor(at transform: simd_float4x4) -> PoseAnchor {
        let anchor = ARAnchor(name: PoseAnchor.name, transform: transform)
        arSession.add(anchor: anchor)
        poseAnchorTransforms[anchor.identifier] = transform
        return PoseAnchor(identifier: anchor.identifier, placed: transform)
    }

    /// The pose anchors in a frame, by identifier.
    private static func poseAnchors(in frame: ARFrame) -> [UUID: simd_float4x4] {
        var anchors: [UUID: simd_float4x4] = [:]
        for anchor in frame.anchors where anchor.name == PoseAnchor.name {
            anchors[anchor.identifier] = anchor.transform
        }
        return anchors
    }

    /// Logs a session event when ARKit has moved pose anchors since the last
    /// check (a world-map correction), with the largest move and the shots moved.
    private func recordPoseAnchorMoves(in frame: ARFrame) {
        let anchors = Self.poseAnchors(in: frame)
        var moved = 0
        var largest = PoseCorrection(translationCm: 0, rotationDegrees: 0)
        var shots: [String] = []
        for (identifier, now) in anchors {
            guard let before = poseAnchorTransforms[identifier] else { continue }
            let movement = AnchorCorrection(placed: before, now: now).movement(of: before)
            guard movement.translationCm >= 0.2 || movement.rotationDegrees >= 0.1 else { continue }
            poseAnchorTransforms[identifier] = now
            moved += 1
            largest.translationCm = max(largest.translationCm, movement.translationCm)
            largest.rotationDegrees = max(largest.rotationDegrees, movement.rotationDegrees)
            if let shot = shotAnchorNames[identifier] { shots.append(shot) }
        }
        guard moved > 0 else { return }
        var detail = String(format: "%d of %d moved, largest %.1f cm, %.2f degrees", moved, anchors.count, largest.translationCm, largest.rotationDegrees)
        if !shots.isEmpty { detail += "; shots " + shots.sorted().joined(separator: ",") }
        recordSessionEvent("poseAnchorsMoved", detail)
    }

    /// About ten times a second, adds the latest depth map to the coverage grid.
    /// Depth only counts once tracking has settled and while blur is under
    /// `maximumCoverageBlur`; the depth hints update regardless.
    private func measureCoverageIfDue() {
        guard !isMeasuringCoverage, let frame = arSession.currentFrame, frame.timestamp - lastCoverageTime >= 0.1,
              let observation = DepthObservation(frame)
        else { return }
        lastCoverageTime = frame.timestamp
        var isTrackingSettled = false
        if case .normal = frame.camera.trackingState { isTrackingSettled = stableTrackingChecks > 20 }
        let counts = isTrackingSettled && estimatedBlur <= Self.maximumCoverageBlur
        isMeasuringCoverage = true
        let coverage = coverage
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                let start = ContinuousClock.now
                let quality = counts ? coverage.add(observation) : CoverageGrid.quality(of: observation)
                let elapsed = ContinuousClock.now - start
                let fraction = coverage.read { $0.wellMeasuredFraction }
                return (quality, fraction, Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds))
            }.value
            isMeasuringCoverage = false
            depthQuality = result.0
            wellMeasuredFraction = result.1
            if counts {
                coverageFrames += 1
                coverageSeconds += result.2
                maxCoverageSeconds = max(maxCoverageSeconds, result.2)
            }
        }
    }

    /// A hint when the depth in view is poor, or nil when it is fine.
    var depthHint: String? {
        guard phase == .scanningMesh, let quality = depthQuality, quality.validSamples > 0 else { return nil }
        if quality.medianDepth > 3 { return "Too far: move within 3 m of what you are scanning" }
        if quality.medianDepth < 0.4 { return "Too close: step back a little" }
        if quality.highConfidenceFraction < 0.5 { return "Low depth confidence: dark, shiny or glass surfaces, or dim light" }
        return nil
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
        let anchor = addPoseAnchor(at: frame.camera.transform)
        let trackingState = String(describing: frame.camera.trackingState)
        let worldMappingStatus = Self.name(of: frame.worldMappingStatus)
        do {
            let name = try await shotRecorder.write(
                snapshot,
                label: shotLabel,
                role: shotRole,
                highResolution: highResolution,
                depthTimestamp: depthFrame.timestamp,
                depthTransform: depthFrame.camera.transform,
                trackingState: trackingState,
                worldMappingStatus: worldMappingStatus,
                anchor: anchor
            )
            shotAnchorNames[anchor.identifier] = name
            shotCount = await shotRecorder.count
            switch shotRole {
            case .input: inputShotCount += 1
            case .reference: referenceShotCount += 1
            }
            let message = "Saved \(shotRole.rawValue) shot \(shotCount)" + (highResolution ? "" : " (video resolution)")
            shotMessage = message
            Task {
                try? await Task.sleep(for: .seconds(3))
                if shotMessage == message { shotMessage = nil }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Stops the camera and LiDAR once the scan can no longer grow, that is after
    /// the mesh pass, as when it is sent to AommA. After the room pass alone the
    /// session keeps running: more rooms and the mesh pass need its coordinate frame.
    func stopSessionIfScanComplete() {
        guard phase == .review, meshView != nil else { return }
        arSession.pause()
    }

    /// The typed square size, if it reads as a positive number (a comma is taken as a decimal point).
    var measuredSquareMillimetres: Double? {
        let text = measuredSquareText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(text), value > 0 else { return nil }
        return value
    }

    /// What to do next, following the protocol: reference shots with the
    /// marker up first, then input shots with it down. The role is all that is
    /// recorded; AommA detects the board in the images.
    var shotGuidance: String {
        switch shotRole {
        case .reference where referenceShotCount >= 4:
            "\(referenceShotCount) reference shots. When done, take the marker down and switch to Input"
        case .reference:
            "Reference shot \(referenceShotCount + 1) of 4–6, marker up and in view, unlike the input positions"
        case .input where inputShotCount == 0:
            "Marker down? Input shots must not see it. Then shoot where a person would take a photo"
        case .input:
            "Input shots, marker down: where a person would take a photo"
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
        phase = .processing
        let chunks = anchors.map(MeshChunk.init)
        // Each face's coverage goes into mesh.usda, so AommA can tell measured
        // surfaces from guessed ones. Off the main actor: a whole home has
        // hundreds of thousands of faces.
        let coverage = coverage
        meshChunks = await Task.detached(priority: .userInitiated) {
            coverage.read { grid in
                chunks.map { chunk in
                    var chunk = chunk
                    chunk.coverage = grid.faceScores(for: chunk)
                    return chunk
                }
            }
        }.value
        // Let in-flight keyframes and shots finish so the indexes list them.
        while pendingFrameCount > 0 || isTakingShot {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await applyFinalPoses()
        do {
            try await frameRecorder?.writeIndex()
        } catch {
            errorMessage = error.localizedDescription
        }
        await export()
    }

    /// Moves keyframe and shot poses into ARKit's final world map, from the
    /// anchors placed when they were taken. The session is still running here.
    /// Without a frame every pose keeps its capture-time value.
    private func applyFinalPoses() async {
        let frame = arSession.currentFrame
        let anchors = frame.map(Self.poseAnchors) ?? [:]
        var note: String?
        var trackingState = "noFrame"
        if let frame {
            trackingState = String(describing: frame.camera.trackingState)
            if case .normal = frame.camera.trackingState {} else { note = "tracking: \(trackingState)" }
        }
        var summary = CaptureDiagnostics.FinalPoses(trackingState: trackingState, poseAnchors: anchors.count)
        summary.keyframes = await frameRecorder?.applyFinalPoses(anchors, note: note) ?? .init()
        do {
            summary.shots = try await shotRecorder?.applyFinalPoses(anchors, note: note) ?? .init()
        } catch {
            errorMessage = error.localizedDescription
        }
        diagnostics.finalPoses = summary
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

            try self.folder.writeManifest()
            urls.append(folder.appending(path: "manifest.json"))
            try await writeCaptureInfo()
            urls.append(folder.appending(path: "capture.json"))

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

    /// Writes `capture.json`: what made the scan and what it holds.
    private func writeCaptureInfo() async throws {
        try folder.writeCaptureInfo(CaptureInfo(
            created: folder.created,
            rooms: rooms.count,
            shots: await shotRecorder?.count ?? 0,
            keyframes: recordedFrameCount,
            marker: MarkerBoard(measuredSquareMillimetres: measuredSquareMillimetres)
        ))
    }

    /// Rewrites `capture.json` after the marker's square is measured in review,
    /// so the measurement need not wait for another export.
    func updateMarkerMeasurement() async {
        guard phase == .review, FileManager.default.fileExists(atPath: scanFolder.appending(path: "capture.json").path(percentEncoded: false)) else { return }
        do {
            try await writeCaptureInfo()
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
        if phase == .scanningMesh { recordPoseAnchorMoves(in: frame) }
        recordPerformanceSampleIfDue(at: frame.timestamp)
        if hasUnwrittenEvents {
            _ = try? writeDiagnostics()
        }
        if case .normal = frame.camera.trackingState {
            isTrackingNormal = true
        } else {
            isTrackingNormal = false
        }
    }

    /// Every 5 seconds of the mesh pass, adds the renderer's and the coverage
    /// grid's load to the diagnostics.
    private func recordPerformanceSampleIfDue(at time: TimeInterval) {
        guard phase == .scanningMesh else { return }
        guard let last = lastPerformanceSample else {
            lastPerformanceSample = time
            _ = meshRenderer.takeStats()
            return
        }
        guard time - last >= 5 else { return }
        lastPerformanceSample = time
        let stats = meshRenderer.takeStats()
        let cells = coverage.read { $0.cellCount }
        diagnostics.meshPerformance.append(.init(
            time: time,
            interval: time - last,
            meshAnchors: meshAnchorCount,
            poseAnchors: poseAnchorTransforms.count,
            anchorUpdates: stats.anchorUpdates,
            recolours: stats.recolours,
            vertices: stats.vertices,
            colourMilliseconds: stats.colourSeconds * 1000,
            maxColourMilliseconds: stats.maxColourSeconds * 1000,
            applyMilliseconds: stats.applySeconds * 1000,
            maxApplyMilliseconds: stats.maxApplySeconds * 1000,
            renderedFrames: stats.renderedFrames,
            coverageFrames: coverageFrames,
            coverageMilliseconds: coverageSeconds * 1000,
            maxCoverageMilliseconds: maxCoverageSeconds * 1000,
            coverageCells: cells,
            wellMeasuredFraction: wellMeasuredFraction
        ))
        coverageFrames = 0
        coverageSeconds = 0
        maxCoverageSeconds = 0
        hasUnwrittenEvents = true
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
