import ARKit
import CaptureKit
import ImageIO
import Metal
import UniformTypeIdentifiers

/// What `shots.json` records about a shot's environment probe.
struct EnvironmentProbeRecord: Encodable, Sendable {
    /// The lat-long EXR, relative to the scan folder; nil if none was written.
    var file: String?
    /// The probe's centre in the final world map (its anchor's position when the scan ended).
    var center: [Float]
    /// The probe's extent in metres, as given to ARKit.
    var extent: [Float]
    /// Edge length of ARKit's cube-map faces, in texels.
    var cubeSize: Int?
    /// ARKit's texture pixel format, such as "rgba16Float".
    var pixelFormat: String?
    /// Why there is no file: "noTexture" (ARKit never filled the probe) or "failed: <error>".
    var note: String?
}

/// Environment probes at test shots: ARKit builds a cube map of the
/// surroundings at each one, which is saved as a lat-long EXR when the scan ends.
enum EnvironmentProbe {
    /// UserDefaults key for whether scans place probes.
    static let enabledKey = "environmentProbesEnabled"
    /// Every probe anchor's name starts with this, followed by its shot's name.
    static let namePrefix = "aommaProbe:"
    /// Room-sized: the region ARKit treats the probe as describing.
    static let extent = SIMD3<Float>(repeating: 4)
    /// Largest lat-long height written; the width is twice the height.
    static let maximumMapHeight = 512

    enum Failure: LocalizedError {
        case unsupported(String)
        case metal(String)
        case write

        var errorDescription: String? {
            switch self {
            case .unsupported(let detail): "unsupported probe texture: \(detail)"
            case .metal(let detail): "could not read the probe texture: \(detail)"
            case .write: "could not write the EXR"
            }
        }
    }

    /// A probe at the camera's position, aligned with the world axes, so the
    /// cube's faces are world directions.
    static func anchor(at cameraTransform: simd_float4x4, shot: String) -> AREnvironmentProbeAnchor {
        var transform = matrix_identity_float4x4
        transform.columns.3 = cameraTransform.columns.3
        return AREnvironmentProbeAnchor(name: namePrefix + shot, transform: transform, extent: extent)
    }

    /// Copies a cube texture to the CPU as linear RGBA. Blits through a shared
    /// buffer, since ARKit's texture may be private to the GPU.
    static func readCubeMap(_ texture: any MTLTexture) throws -> CubeMap {
        guard texture.textureType == .typeCube, texture.width == texture.height else {
            throw Failure.unsupported("type \(texture.textureType.rawValue), \(texture.width) x \(texture.height)")
        }
        let size = texture.width
        let bytesPerTexel: Int
        switch texture.pixelFormat {
        case .rgba16Float: bytesPerTexel = 8
        case .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .rgba8Unorm_srgb: bytesPerTexel = 4
        default: throw Failure.unsupported(name(of: texture.pixelFormat))
        }
        let bytesPerRow = size * bytesPerTexel
        let bytesPerImage = bytesPerRow * size
        let device = texture.device
        guard let queue = device.makeCommandQueue(),
              let buffer = device.makeBuffer(length: bytesPerImage * 6, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder()
        else { throw Failure.metal("no command queue or buffer") }
        for slice in 0..<6 {
            blit.copy(
                from: texture, sourceSlice: slice, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: size, height: size, depth: 1),
                to: buffer, destinationOffset: slice * bytesPerImage,
                destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerImage
            )
        }
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw Failure.metal(error.localizedDescription) }

        let count = size * size
        var faces: [[SIMD4<Float>]] = []
        switch texture.pixelFormat {
        case .rgba16Float:
            let halves = buffer.contents().bindMemory(to: Float16.self, capacity: count * 6 * 4)
            for slice in 0..<6 {
                faces.append((0..<count).map { i in
                    let p = halves + (slice * count + i) * 4
                    return SIMD4(Float(p[0]), Float(p[1]), Float(p[2]), Float(p[3]))
                })
            }
        default:
            let bytes = buffer.contents().bindMemory(to: UInt8.self, capacity: count * 6 * 4)
            let bgra = texture.pixelFormat == .bgra8Unorm || texture.pixelFormat == .bgra8Unorm_srgb
            let srgb = texture.pixelFormat == .bgra8Unorm_srgb || texture.pixelFormat == .rgba8Unorm_srgb
            func channel(_ value: UInt8) -> Float {
                let v = Float(value) / 255
                guard srgb else { return v }
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            for slice in 0..<6 {
                faces.append((0..<count).map { i in
                    let p = bytes + (slice * count + i) * 4
                    let (r, b) = bgra ? (p[2], p[0]) : (p[0], p[2])
                    return SIMD4(channel(r), channel(p[1]), channel(b), Float(p[3]) / 255)
                })
            }
        }
        return CubeMap(size: size, faces: faces)
    }

    /// ARKit's cube texture is addressed with the probe's z negated (the
    /// left-handed frame of Metal's cube table). Found on device (scan
    /// Scan-1796668451): without the flip every map came out mirrored left to
    /// right, objects at the shot camera's direction mirrored about world X.
    static let cubeFromProbe = simd_float3x3(diagonal: [1, 1, -1])

    /// Writes `cube` as a half-float lat-long EXR in OpenEXR's (and UsdLux's)
    /// orientation, world +Y up. `worldToProbe` turns world directions into the
    /// probe's own (the inverse of its anchor's rotation).
    static func writeLatLong(_ cube: CubeMap, worldToProbe: simd_float3x3, to url: URL) throws {
        let height = min(2 * cube.size, maximumMapHeight)
        let width = 2 * height
        let pixels = cube.latLong(height: height, rotation: cubeFromProbe * worldToProbe)
        var halves = [Float16](repeating: 0, count: pixels.count * 4)
        for (i, p) in pixels.enumerated() {
            // Opaque: an environment has no coverage to blend.
            halves[i * 4] = Float16(p.x)
            halves[i * 4 + 1] = Float16(p.y)
            halves[i * 4 + 2] = Float16(p.z)
            halves[i * 4 + 3] = 1
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: halves.withUnsafeBytes { Data($0) } as CFData),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                  space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.exr.identifier as CFString, 1, nil)
        else { throw Failure.write }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.write }
    }

    static func name(of format: MTLPixelFormat) -> String {
        switch format {
        case .rgba16Float: "rgba16Float"
        case .bgra8Unorm: "bgra8Unorm"
        case .bgra8Unorm_srgb: "bgra8Unorm_srgb"
        case .rgba8Unorm: "rgba8Unorm"
        case .rgba8Unorm_srgb: "rgba8Unorm_srgb"
        default: "MTLPixelFormat \(format.rawValue)"
        }
    }
}
