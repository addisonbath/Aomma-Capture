import ARKit
import CaptureKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Metadata for one recorded keyframe. Its files share `name` as their base
/// name: `<name>.jpg`, `<name>.depth` and `<name>.conf`.
struct RecordedFrame: Codable, Sendable {
    var name: String
    var timestamp: TimeInterval
    /// Camera-to-world transform, column-major, in the scan's world frame.
    /// ARKit camera axes relative to the stored image: x right, y up, looking
    /// down -z. Images are stored upright for how the device was held.
    var transform: [Float]
    /// 3x3 camera intrinsics, column-major, in pixels of the colour image.
    var intrinsics: [Float]
    /// Exposure time of the colour image, in seconds.
    var exposureDuration: TimeInterval
    /// Estimated motion blur in pixels of the colour image when it was taken.
    var estimatedBlur: Float
    /// Width and height of the colour image.
    var imageSize: [Int]
    /// Width and height of the depth and confidence maps; empty if there is no depth.
    var depthSize: [Int]
    /// `transform` as it was when the frame was taken. `transform` is replaced
    /// by the pose in ARKit's final world map when the session ends.
    var captureTransform: [Float]?
    /// Whether `transform` is the anchor-corrected final pose or the capture-time one.
    var poseSource: PoseSource?
    /// How far `transform` moved from `captureTransform`; absent if it was not corrected.
    var poseCorrection: PoseCorrection?
    /// Name of the keyframe or shot whose anchor gave the correction.
    var poseAnchor: String?
    /// Why the pose is not, or may not be, ARKit's final one: "notCorrected"
    /// (the session did not finish), "anchorMissing", or "tracking: <state>"
    /// (the session ended without normal tracking).
    var poseNote: String?
    /// ARKit's ambient light estimate, or nil if it gave none.
    var lightEstimate: LightEstimate?
    /// The camera's focus when the frame was taken; nil before contract 0.11.
    var focus: FocusState?
}

/// Whether the camera's focus was fixed for the scan, and where its lens was.
/// Lens distortion and focal length shift as the lens moves, so frames with
/// one lens position can share one distortion fit.
struct FocusState: Codable, Sendable {
    /// True when the scan ran with ARKit's autofocus off.
    var locked: Bool
    /// `AVCaptureDevice.lensPosition` (0 nearest, 1 farthest) when the frame
    /// was recorded; nil if ARKit gave no capture device.
    var lensPosition: Float?
}

/// ARKit's ambient light estimate for a keyframe or shot (`ARLightEstimate`).
struct LightEstimate: Codable, Sendable {
    /// Ambient intensity in lumens; about 1000 is a well-lit scene.
    var ambientIntensity: Double
    /// Ambient colour temperature in kelvin; 6500 is neutral (daylight).
    var ambientColorTemperature: Double
    /// Timestamp of the frame the estimate came from.
    var timestamp: TimeInterval

    /// Nil when the frame has no estimate, or an all-zero one: ARKit gives
    /// zeros before it has estimated (seen on the first shot of a scan, from
    /// its high-resolution frame).
    init?(_ frame: ARFrame) {
        guard let estimate = frame.lightEstimate,
              estimate.ambientIntensity > 0 || estimate.ambientColorTemperature > 0
        else { return nil }
        ambientIntensity = Double(estimate.ambientIntensity)
        ambientColorTemperature = Double(estimate.ambientColorTemperature)
        timestamp = frame.timestamp
    }
}

/// An anchor placed at a keyframe's or shot's camera pose, so its pose can be
/// corrected to ARKit's final world map when the session ends.
struct PoseAnchor: Sendable {
    /// Every pose anchor carries this name, telling it from ARKit's own anchors.
    static let name = "aommaPose"

    var identifier: UUID
    /// The anchor's transform when it was placed: the raw (unrotated) camera pose.
    var placed: simd_float4x4
}

/// What finishing a recorder's poses did, for `diagnostics.json`.
struct PoseCorrectionSummary: Codable, Sendable {
    var total = 0
    /// Poses corrected from an anchor.
    var anchored = 0
    var maxTranslationCm: Float = 0
    var maxRotationDegrees: Float = 0

    mutating func add(_ correction: PoseCorrection?) {
        total += 1
        guard let correction else { return }
        anchored += 1
        maxTranslationCm = max(maxTranslationCm, correction.translationCm)
        maxRotationDegrees = max(maxRotationDegrees, correction.rotationDegrees)
    }
}

extension RecordedFrame {
    /// Replaces the pose with the final one, keeping the capture-time pose.
    /// Returns the correction, or nil if there is none (the pose is unchanged).
    @discardableResult
    mutating func applyCorrection(_ correction: AnchorCorrection?, anchor: String?, note: String?) -> PoseCorrection? {
        let captured = captureTransform ?? transform
        captureTransform = captured
        guard let correction, let pose = matrix(fromFlat: captured) else {
            transform = captured
            poseSource = .capture
            poseCorrection = nil
            poseAnchor = nil
            poseNote = "anchorMissing"
            return nil
        }
        transform = flatten(correction.apply(pose))
        poseSource = .anchor
        poseCorrection = correction.movement(of: pose)
        poseAnchor = anchor
        poseNote = note
        return poseCorrection
    }
}

/// The parts of an `ARFrame` to record, taken out so the frame itself is not retained.
struct FrameSnapshot: @unchecked Sendable {
    var image: CVPixelBuffer
    var depth: CVPixelBuffer?
    var confidence: CVPixelBuffer?
    var timestamp: TimeInterval
    var transform: simd_float4x4
    var intrinsics: simd_float3x3
    var exposureDuration: TimeInterval
    var estimatedBlur: Float
    var rotation: ImageRotation
    /// EXIF metadata of the colour image, as ARKit reports it.
    var exif: [String: Any]
    /// ARKit's ambient light estimate, from `frame` by default.
    var lightEstimate: LightEstimate?
    /// The camera's focus, set by the caller.
    var focus: FocusState?

    /// Depth and confidence come from `depthFrame`, by default `frame` itself.
    init(_ frame: ARFrame, depthFrame: ARFrame? = nil, estimatedBlur: Float, rotation: ImageRotation) {
        let depthFrame = depthFrame ?? frame
        image = frame.capturedImage
        depth = depthFrame.sceneDepth?.depthMap
        confidence = depthFrame.sceneDepth?.confidenceMap
        timestamp = frame.timestamp
        transform = frame.camera.transform
        intrinsics = frame.camera.intrinsics
        exposureDuration = frame.camera.exposureDuration
        self.estimatedBlur = estimatedBlur
        self.rotation = rotation
        exif = frame.exifData
        lightEstimate = LightEstimate(frame)
    }
}

/// Writes keyframes (colour image, LiDAR depth, confidence and camera pose) to
/// a folder as they are captured. This is the raw input for mesh colour and
/// for training a Gaussian splat (detail level 3).
///
/// Depth is raw little-endian Float32 metres and confidence is raw UInt8
/// (`ARConfidenceLevel`), both row-major with no header.
actor FrameRecorder {
    private let folder: URL
    private let context = CIContext()
    private var frames: [RecordedFrame] = []
    /// Keyframes that carry an anchor, by index into `frames`, in capture order.
    private var anchored: [(frame: Int, anchor: PoseAnchor)] = []

    init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Writes a keyframe. Only some keyframes carry an `anchor`; the others
    /// are corrected by the nearest one in time.
    func write(_ snapshot: FrameSnapshot, anchor: PoseAnchor? = nil) throws {
        let frame = try Self.write(snapshot, name: String(format: "%06d", frames.count), to: folder, context: context)
        if let anchor { anchored.append((frames.count, anchor)) }
        frames.append(frame)
    }

    /// Moves every keyframe's pose into ARKit's final world map, from `anchors`
    /// (the pose anchors in the session's last frame, by identifier). Each
    /// keyframe takes the correction of the anchored keyframe nearest in time
    /// whose anchor is still there. Call `writeIndex` afterwards.
    func applyFinalPoses(_ anchors: [UUID: simd_float4x4], note: String?) -> PoseCorrectionSummary {
        var sources: [(time: TimeInterval, name: String, correction: AnchorCorrection)] = []
        for (index, anchor) in anchored {
            guard let now = anchors[anchor.identifier] else { continue }
            sources.append((frames[index].timestamp, frames[index].name, AnchorCorrection(placed: anchor.placed, now: now)))
        }
        sources.sort { $0.time < $1.time }
        let times = sources.map(\.time)
        var summary = PoseCorrectionSummary()
        for index in frames.indices {
            let source = AnchorCorrection.nearestIndex(to: frames[index].timestamp, in: times).map { sources[$0] }
            summary.add(frames[index].applyCorrection(source?.correction, anchor: source?.name, note: note))
        }
        return summary
    }

    /// Writes the index of all frames recorded so far.
    func writeIndex() throws {
        try JSONEncoder().encode(frames).write(to: folder.appending(path: "frames.json"))
    }

    /// Writes a snapshot's image, depth and confidence files to `folder` and
    /// returns its metadata. Shared with `ShotRecorder`.
    static func write(_ snapshot: FrameSnapshot, name: String, to folder: URL, context: CIContext) throws -> RecordedFrame {
        let rotation = snapshot.rotation
        let imageWidth = CVPixelBufferGetWidth(snapshot.image)
        let imageHeight = CVPixelBufferGetHeight(snapshot.image)
        let imageSize = rotation.size(width: imageWidth, height: imageHeight)
        try writeJPEG(
            CIImage(cvPixelBuffer: snapshot.image).oriented(rotation.imageOrientation),
            exif: snapshot.exif,
            size: imageSize,
            to: folder.appending(path: "\(name).jpg"),
            context: context
        )

        var depthSize: [Int] = []
        if let depth = snapshot.depth {
            try pixels(of: depth, bytesPerPixel: 4, rotation: rotation).write(to: folder.appending(path: "\(name).depth"))
            let size = rotation.size(width: CVPixelBufferGetWidth(depth), height: CVPixelBufferGetHeight(depth))
            depthSize = [size.width, size.height]
        }
        if let confidence = snapshot.confidence {
            try pixels(of: confidence, bytesPerPixel: 1, rotation: rotation).write(to: folder.appending(path: "\(name).conf"))
        }

        let k = rotation.intrinsics(snapshot.intrinsics, width: Float(imageWidth), height: Float(imageHeight))
        return RecordedFrame(
            name: name,
            timestamp: snapshot.timestamp,
            transform: flatten(rotation.transform(snapshot.transform)),
            intrinsics: [k.columns.0, k.columns.1, k.columns.2].flatMap { [$0.x, $0.y, $0.z] },
            exposureDuration: snapshot.exposureDuration,
            estimatedBlur: snapshot.estimatedBlur,
            imageSize: [imageSize.width, imageSize.height],
            depthSize: depthSize,
            captureTransform: flatten(rotation.transform(snapshot.transform)),
            poseSource: .capture,
            poseNote: "notCorrected",
            lightEstimate: snapshot.lightEstimate,
            focus: snapshot.focus
        )
    }

    /// Writes an sRGB JPEG at quality 0.95 with ARKit's EXIF, plus TIFF make,
    /// model and software. The pixels are already upright, so the orientation
    /// tag is 1 and the EXIF pixel dimensions are those of the stored image.
    private static func writeJPEG(_ image: CIImage, exif: [String: Any], size: (width: Int, height: Int), to url: URL, context: CIContext) throws {
        guard let cgImage = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
        var exif = exif
        exif[kCGImagePropertyExifPixelXDimension as String] = size.width
        exif[kCGImagePropertyExifPixelYDimension as String] = size.height
        let bundle = Bundle.main.infoDictionary ?? [:]
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyOrientation: CGImagePropertyOrientation.up.rawValue,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: DeviceInfo.model,
                kCGImagePropertyTIFFSoftware: "AommACapture \(bundle["CFBundleShortVersionString"] as? String ?? "")",
                kCGImagePropertyTIFFOrientation: CGImagePropertyOrientation.up.rawValue,
            ],
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
    }

    /// Copies a single-plane pixel buffer, rotated, as tightly packed rows.
    private static func pixels(of buffer: CVPixelBuffer, bytesPerPixel: Int, rotation: ImageRotation) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
        let sourceWidth = CVPixelBufferGetWidth(buffer)
        let sourceHeight = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let size = rotation.size(width: sourceWidth, height: sourceHeight)
        var data = Data(count: size.width * size.height * bytesPerPixel)
        data.withUnsafeMutableBytes { output in
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let source = rotation.sourcePixel(x: x, y: y, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
                    output.baseAddress!.advanced(by: (y * size.width + x) * bytesPerPixel)
                        .copyMemory(from: base + source.y * bytesPerRow + source.x * bytesPerPixel, byteCount: bytesPerPixel)
                }
            }
        }
        return data
    }
}
