import ARKit
import CaptureKit
import Observation

/// Drives the capture of a space in one ARKit session (contract 0.8): LiDAR
/// scene reconstruction (detail level 2), plus recording of keyframes (image,
/// depth, pose) as raw input for detail level 3, and of test shots taken on
/// demand as ground truth for AommA.
///
/// There is no RoomPlan pass any more. RoomPlan runs the session with meshing
/// off, so it needed a second pass that restarted tracking and relocalized from
/// a world map, which put rooms in separate frames; AommA now solves walls from
/// the mesh and depth itself.
@MainActor
@Observable
final class CaptureModel: NSObject {
    enum Phase {
        case idle
        case scanning
        case processing
        case review
    }

    private(set) var phase: Phase = .idle
    private(set) var meshChunks: [MeshChunk] = []
    private(set) var exportURLs: [URL] = []
    /// Number of `ARMeshAnchor`s currently in the shared session.
    private(set) var meshAnchorCount = 0
    /// Number of keyframes recorded.
    private(set) var recordedFrameCount = 0
    /// Number of test shots taken.
    private(set) var shotCount = 0
    /// True from pressing "Test shot" until the shot is written.
    private(set) var isTakingShot = false
    /// Brief confirmation after a shot is saved, cleared after a few seconds.
    private(set) var shotMessage: String?
    /// Label stored with the next test shot, kept between shots.
    var shotLabel = ""
    /// Role of the next test shot. Input by default; reference shots, with the
    /// marker up, are only needed for scans AommA will score.
    var shotRole = ShotRole.input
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
    /// Whether the next scan places an environment probe at each shot
    /// (experimental, for testing quality and cost). Remembered between launches.
    var environmentProbesEnabled = UserDefaults.standard.bool(forKey: EnvironmentProbe.enabledKey) {
        didSet { UserDefaults.standard.set(environmentProbesEnabled, forKey: EnvironmentProbe.enabledKey) }
    }
    /// Whether the current scan places probes; fixed when it starts.
    private var scanUsesProbes = false
    /// True while the camera is moving fast enough to blur keyframes, which pauses recording.
    private(set) var isMovingTooFast = false
    /// False while ARKit is starting tracking, or relocalizing after an interruption.
    private(set) var isTrackingNormal = true
    /// How usable the latest LiDAR depth map was, for hints while scanning.
    private(set) var depthQuality: DepthQuality?
    /// Share of the surfaces seen so far that are well measured.
    private(set) var wellMeasuredFraction: Float = 0
    var errorMessage: String?

    let arSession = ARSession()
    /// Shows the camera and the mesh while scanning. Created when the scan starts.
    private(set) var meshView: ARSCNView?
    private let meshRenderer = MeshRenderer()
    /// How well each part of the space has been measured, from the LiDAR depth maps.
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
    /// Everything from this scan is written here: keyframes and shots while scanning, the rest on export.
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

    /// Whether this device can scan: scene reconstruction needs LiDAR.
    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    /// Starts the one session that records everything: mesh, depth, keyframes and shots.
    func startScan() {
        exportURLs = []
        meshRenderer.onSessionEvent = { [weak self] kind, detail in
            Task { @MainActor in self?.recordSessionEvent(kind, detail) }
        }
        meshRenderer.coverage = coverage
        let meshView = ARSCNView(frame: .zero)
        meshView.session = arSession
        meshView.delegate = meshRenderer
        self.meshView = meshView

        let configuration = ARWorldTrackingConfiguration()
        // Classified, so mesh.usda carries what each face is (wall, floor, table...).
        configuration.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            ? .meshWithClassification : .mesh
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
        // On by default; set so keyframes and shots record ARKit's ambient light estimate.
        configuration.isLightEstimationEnabled = true
        // An environment probe at each test shot (experimental, switched on the
        // start screen): ARKit builds a cube map of the surroundings there,
        // saved when the scan ends.
        scanUsesProbes = environmentProbesEnabled
        diagnostics.environmentProbes = scanUsesProbes
        if scanUsesProbes {
            configuration.environmentTexturing = .manual
            configuration.wantsHDREnvironmentTextures = true
        }
        // Lets test shots be full-resolution stills.
        if let videoFormat = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            configuration.videoFormat = videoFormat
        }
        arSession.run(configuration)
        isTrackingNormal = false
        phase = .scanning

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
    }

    /// Adds an event to the diagnostics; they are written within a second
    /// (by `refreshSessionStatus`) so they survive the app being killed.
    func recordSessionEvent(_ kind: String, _ detail: String = "") {
        guard phase == .scanning else { return }
        diagnostics.sessionEvents.append(.init(
            time: ProcessInfo.processInfo.systemUptime,
            kind: kind,
            detail: detail,
            meshAnchors: meshAnchorCount
        ))
        hasUnwrittenEvents = true
        if kind == "failed" {
            errorMessage = "The AR session failed: \(detail). Finish the scan to keep what was captured."
        }
    }

    /// Records the current frame if the camera has moved or turned enough
    /// since the last keyframe, so frames overlap without being near-duplicates.
    private func recordKeyframeIfNeeded() {
        guard let frameRecorder, let frame = arSession.currentFrame else { return }
        guard case .normal = frame.camera.trackingState else {
            stableTrackingChecks = 0
            return
        }
        // Poses are still settling for a moment after tracking starts or
        // relocalizes (after a relocalization the first keyframe was measured
        // 13 cm off the mesh), so wait about a second.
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
        guard phase == .scanning, let quality = depthQuality, quality.validSamples > 0 else { return nil }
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
        // Same settling time as for keyframes.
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
        var snapshot = FrameSnapshot(frame, depthFrame: depthFrame, estimatedBlur: blur, rotation: rotation(for: frame.camera.transform))
        let anchor = addPoseAnchor(at: frame.camera.transform)
        let trackingState = String(describing: frame.camera.trackingState)
        let worldMappingStatus = Self.name(of: frame.worldMappingStatus)
        // The high-resolution frame may carry no light estimate (or an all-zero one); then use the latest video frame's.
        if snapshot.lightEstimate == nil {
            snapshot.lightEstimate = arSession.currentFrame.flatMap(LightEstimate.init)
        }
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
            if scanUsesProbes {
                arSession.add(anchor: EnvironmentProbe.anchor(at: frame.camera.transform, shot: name))
            }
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

    /// Stops the camera and LiDAR once the scan is finished, as when it is sent to AommA.
    func stopSessionIfScanComplete() {
        guard phase == .review else { return }
        arSession.pause()
    }

    /// The typed square size, if it reads as a positive number (a comma is taken as a decimal point).
    var measuredSquareMillimetres: Double? {
        let text = measuredSquareText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(text), value > 0 else { return nil }
        return value
    }

    /// What to do next. Input shots by default, with no marker; for a scan
    /// AommA will score, reference shots with the marker up, then input shots
    /// with it down. The role is all that is recorded; AommA detects the board
    /// in the images.
    var shotGuidance: String {
        switch shotRole {
        case .reference where referenceShotCount >= 4:
            "\(referenceShotCount) reference shots. When done, take the marker down and switch to Input"
        case .reference:
            "Reference shot \(referenceShotCount + 1) of 4–6, marker up and in view, unlike the input positions"
        case .input where referenceShotCount > 0 && inputShotCount == 0:
            "Marker down? Input shots must not see it. Then shoot where a person would take a photo"
        case .input where referenceShotCount > 0:
            "Input shots, marker down: where a person would take a photo"
        case .input:
            "Input shots: where a person would take a photo. For a scan AommA will score, switch to Reference first"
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

    func finishScan() async {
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
        await saveEnvironmentProbes()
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

    /// Saves each shot's environment probe as a lat-long EXR in `probes/` and
    /// records it in `shots.json`. The session is still running here, so the
    /// probes hold ARKit's latest textures and positions in its final world map.
    private func saveEnvironmentProbes() async {
        guard let shotRecorder, let frame = arSession.currentFrame else { return }
        let probes = frame.anchors.compactMap { $0 as? AREnvironmentProbeAnchor }
            .filter { $0.name?.hasPrefix(EnvironmentProbe.namePrefix) == true }
        guard !probes.isEmpty else { return }
        let folder = scanFolder.appending(path: "probes")
        var records: [String: EnvironmentProbeRecord] = [:]
        var written = 0
        for probe in probes {
            let shot = String(probe.name!.dropFirst(EnvironmentProbe.namePrefix.count))
            let t = probe.transform
            var record = EnvironmentProbeRecord(
                center: [t.columns.3.x, t.columns.3.y, t.columns.3.z],
                extent: [probe.extent.x, probe.extent.y, probe.extent.z]
            )
            guard let texture = probe.environmentTexture else {
                record.note = "noTexture"
                records[shot] = record
                continue
            }
            record.cubeSize = texture.width
            record.pixelFormat = EnvironmentProbe.name(of: texture.pixelFormat)
            do {
                let cube = try EnvironmentProbe.readCubeMap(texture)
                // The probe was placed world-aligned, but a map correction may have turned it.
                let rotation = simd_float3x3(
                    SIMD3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                    SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                    SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
                )
                let url = folder.appending(path: "\(shot).exr")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await Task.detached(priority: .userInitiated) {
                    try EnvironmentProbe.writeLatLong(cube, worldToProbe: rotation.transpose, to: url)
                }.value
                record.file = "probes/\(shot).exr"
                written += 1
            } catch {
                record.note = "failed: \(error.localizedDescription)"
            }
            records[shot] = record
        }
        recordSessionEvent("environmentProbes", "\(written) of \(probes.count) written")
        do {
            try await shotRecorder.setEnvironmentProbes(records)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Writes the mesh, diagnostics, manifest and capture info to the scan
    /// folder, when the scan ends. Keyframes and shots are already there.
    private func export() async {
        phase = .processing
        defer { phase = .review }
        do {
            let folder = scanFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var urls: [URL] = []

            if !meshChunks.isEmpty {
                let url = folder.appending(path: "mesh.usda")
                let chunks = meshChunks
                try await Task.detached { try MeshUSDWriter.write(chunks, to: url) }.value
                urls.append(url)
            }

            // Each shot as a camera lined up with the mesh, with its photo and light estimate.
            if let cameras = await shotRecorder?.cameras(), !cameras.isEmpty {
                let url = folder.appending(path: "shots.usda")
                try ShotUSDWriter.write(cameras, to: url)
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
        let url = scanFolder.appending(path: "diagnostics.json")
        try JSONEncoder().encode(diagnostics).write(to: url)
        hasUnwrittenEvents = false
        return url
    }

    /// Writes `capture.json`: what made the scan and what it holds.
    private func writeCaptureInfo() async throws {
        try folder.writeCaptureInfo(CaptureInfo(
            created: folder.created,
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
        if phase == .scanning { recordPoseAnchorMoves(in: frame) }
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

    /// Every 5 seconds of scanning, adds the renderer's and the coverage
    /// grid's load to the diagnostics.
    private func recordPerformanceSampleIfDue(at time: TimeInterval) {
        guard phase == .scanning else { return }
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
}
