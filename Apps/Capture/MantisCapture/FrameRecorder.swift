import ARKit
import CoreImage

/// Metadata for one recorded keyframe. Its files share `name` as their base
/// name: `<name>.jpg`, `<name>.depth` and `<name>.conf`.
struct RecordedFrame: Codable, Sendable {
    var name: String
    var timestamp: TimeInterval
    /// Camera-to-world transform, column-major, in the scan's world frame.
    /// ARKit camera axes: x right, y up, looking down -z, with the image in
    /// sensor (landscape) orientation.
    var transform: [Float]
    /// 3x3 camera intrinsics, column-major, in pixels of the colour image.
    var intrinsics: [Float]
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

    init(_ frame: ARFrame) {
        image = frame.capturedImage
        depth = frame.sceneDepth?.depthMap
        confidence = frame.sceneDepth?.confidenceMap
        timestamp = frame.timestamp
        transform = frame.camera.transform
        intrinsics = frame.camera.intrinsics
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
        let name = String(format: "%06d", frames.count)
        try context.writeJPEGRepresentation(
            of: CIImage(cvPixelBuffer: snapshot.image),
            to: folder.appending(path: "\(name).jpg"),
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85]
        )

        var depthSize: [Int] = []
        if let depth = snapshot.depth {
            try Self.pixels(of: depth, bytesPerPixel: 4).write(to: folder.appending(path: "\(name).depth"))
            depthSize = [CVPixelBufferGetWidth(depth), CVPixelBufferGetHeight(depth)]
        }
        if let confidence = snapshot.confidence {
            try Self.pixels(of: confidence, bytesPerPixel: 1).write(to: folder.appending(path: "\(name).conf"))
        }

        let t = snapshot.transform
        let k = snapshot.intrinsics
        frames.append(RecordedFrame(
            name: name,
            timestamp: snapshot.timestamp,
            transform: [t.columns.0, t.columns.1, t.columns.2, t.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] },
            intrinsics: [k.columns.0, k.columns.1, k.columns.2].flatMap { [$0.x, $0.y, $0.z] },
            imageSize: [CVPixelBufferGetWidth(snapshot.image), CVPixelBufferGetHeight(snapshot.image)],
            depthSize: depthSize
        ))
    }

    /// Writes the index of all frames recorded so far.
    func writeIndex() throws {
        try JSONEncoder().encode(frames).write(to: folder.appending(path: "frames.json"))
    }

    /// Copies a single-plane pixel buffer's rows without any row padding.
    private static func pixels(of buffer: CVPixelBuffer, bytesPerPixel: Int) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
        let rowLength = CVPixelBufferGetWidth(buffer) * bytesPerPixel
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        var data = Data(capacity: rowLength * CVPixelBufferGetHeight(buffer))
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            data.append(Data(bytes: base + row * bytesPerRow, count: rowLength))
        }
        return data
    }
}
