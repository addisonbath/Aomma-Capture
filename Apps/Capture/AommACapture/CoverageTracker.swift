import ARKit
import CaptureKit
import Synchronization
import UIKit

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

    /// The confidence map as a tint: red where there is no depth or it is low
    /// confidence, amber where medium, clear where high.
    func confidenceTint() -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            let (red, green, alpha): (UInt8, UInt8, UInt8) = if !(depth[index] > 0) || confidence[index] == 0 {
                (230, 40, 110)
            } else if confidence[index] == 1 {
                (240, 160, 60)
            } else {
                (0, 0, 0)
            }
            // Premultiplied alpha.
            pixels[index * 4] = UInt8(Int(red) * Int(alpha) / 255)
            pixels[index * 4 + 1] = UInt8(Int(green) * Int(alpha) / 255)
            pixels[index * 4 + 3] = alpha
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// Draws the latest depth map's confidence tint over the camera image.
@MainActor
final class ConfidenceOverlay {
    private let layer = CALayer()
    private weak var view: UIView?

    init(view: UIView) {
        self.view = view
        layer.anchorPoint = .zero
        layer.position = .zero
        layer.contentsGravity = .resize
        view.layer.addSublayer(layer)
    }

    var isHidden: Bool {
        get { layer.isHidden }
        set { layer.isHidden = newValue }
    }

    /// Shows `image`, a map in the camera's native orientation, where `frame`'s image appears in the view.
    func show(_ image: CGImage?, for frame: ARFrame) {
        guard let view else { return }
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .landscapeRight
        // displayTransform maps normalized image coordinates to normalized view coordinates.
        let display = frame.displayTransform(for: orientation, viewportSize: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.setAffineTransform(
            CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height)
                .concatenating(display)
                .concatenating(CGAffineTransform(scaleX: size.width, y: size.height))
        )
        layer.contents = image
        CATransaction.commit()
    }
}
