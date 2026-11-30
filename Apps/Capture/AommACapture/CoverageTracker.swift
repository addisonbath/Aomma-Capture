import ARKit
import CaptureKit
import Synchronization

/// The mesh pass's `CoverageGrid`, shared between the depth sampling (off the
/// main actor) and `MeshRenderer` (on SceneKit's render thread).
final class CoverageTracker: Sendable {
    private let grid = Mutex(CoverageGrid())

    /// Adds a depth map to the grid.
    @discardableResult
    func add(_ observation: DepthObservation) -> DepthQuality {
        grid.withLock { $0.add(observation) }
    }

    /// Runs `body` with the grid locked; keep it short, as rendering waits on it.
    func read<Result: Sendable>(_ body: (borrowing CoverageGrid) -> Result) -> Result {
        grid.withLock { body($0) }
    }

    func takeChangedBlocks() -> Set<SIMD3<Int32>> {
        grid.withLock { $0.takeChangedBlocks() }
    }
}

extension DepthObservation {
    /// The frame's LiDAR depth and confidence, with intrinsics scaled to the
    /// depth map. Nil when the frame has no scene depth.
    init?(_ frame: ARFrame) {
        guard let sceneDepth = frame.sceneDepth else { return nil }
        let depthMap = sceneDepth.depthMap
        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let depth: [Float] = Self.copy(depthMap, width: width, height: height)
        // Without a confidence map every sample counts as medium.
        let confidence: [UInt8] = sceneDepth.confidenceMap.map { Self.copy($0, width: width, height: height) }
            ?? [UInt8](repeating: 1, count: width * height)

        var k = frame.camera.intrinsics
        let sx = Float(width) / Float(frame.camera.imageResolution.width)
        let sy = Float(height) / Float(frame.camera.imageResolution.height)
        k.columns.0.x *= sx
        k.columns.1.y *= sy
        k.columns.2.x *= sx
        k.columns.2.y *= sy
        self.init(width: width, height: height, depth: depth, confidence: confidence, intrinsics: k, cameraTransform: frame.camera.transform)
    }

    private static func copy<Element>(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [Element] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        return [Element](unsafeUninitializedCapacity: width * height) { output, count in
            for row in 0..<height {
                let source = (base + row * rowBytes).assumingMemoryBound(to: Element.self)
                (output.baseAddress! + row * width).update(from: source, count: width)
            }
            count = width * height
        }
    }
}
