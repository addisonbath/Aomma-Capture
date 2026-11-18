import ARKit
import CoreImage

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

    init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func write(_ snapshot: FrameSnapshot) throws {
        frames.append(try Self.write(snapshot, name: String(format: "%06d", frames.count), to: folder, context: context))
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
        try context.writeJPEGRepresentation(
            of: CIImage(cvPixelBuffer: snapshot.image).oriented(rotation.imageOrientation),
            to: folder.appending(path: "\(name).jpg"),
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95]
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
        let imageSize = rotation.size(width: imageWidth, height: imageHeight)
        return RecordedFrame(
            name: name,
            timestamp: snapshot.timestamp,
            transform: flatten(rotation.transform(snapshot.transform)),
            intrinsics: [k.columns.0, k.columns.1, k.columns.2].flatMap { [$0.x, $0.y, $0.z] },
            exposureDuration: snapshot.exposureDuration,
            estimatedBlur: snapshot.estimatedBlur,
            imageSize: [imageSize.width, imageSize.height],
            depthSize: depthSize
        )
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

/// A 4x4 matrix as 16 floats, column-major.
func flatten(_ t: simd_float4x4) -> [Float] {
    [t.columns.0, t.columns.1, t.columns.2, t.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
}
