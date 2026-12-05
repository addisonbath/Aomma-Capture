import Foundation
import simd

/// One test shot as `ShotUSDWriter` writes it: a camera in the scan's world
/// frame, with the photo it took and ARKit's light estimate.
public struct ShotCamera: Sendable, Equatable {
    /// Base name of the shot's files, such as "003".
    public var name: String
    /// "input" or "reference".
    public var role: String
    public var label: String
    /// Camera-to-world, in the scan's world frame (the final pose), for the
    /// upright image: x right, y up, looking down -z, as a USD camera.
    public var transform: simd_float4x4
    /// 3x3 intrinsics in pixels of the upright image.
    public var intrinsics: simd_float3x3
    /// Upright image size in pixels.
    public var imageSize: SIMD2<Int>
    /// The image's path relative to the scan folder, such as "shots/003.jpg".
    public var imagePath: String
    public var timestamp: TimeInterval
    /// "anchor" or "capture", as in `shots.json`.
    public var poseSource: String?
    public var lightEstimate: Light?
    /// The shot's environment probe as a lat-long EXR, relative to the scan folder, or nil.
    public var environmentMap: String?

    public struct Light: Sendable, Equatable {
        /// Lumens; about 1000 is a well-lit scene.
        public var ambientIntensity: Double
        /// Kelvin; 6500 is neutral.
        public var ambientColorTemperature: Double

        public init(ambientIntensity: Double, ambientColorTemperature: Double) {
            self.ambientIntensity = ambientIntensity
            self.ambientColorTemperature = ambientColorTemperature
        }
    }

    public init(
        name: String, role: String, label: String, transform: simd_float4x4, intrinsics: simd_float3x3,
        imageSize: SIMD2<Int>, imagePath: String, timestamp: TimeInterval, poseSource: String?, lightEstimate: Light?,
        environmentMap: String? = nil
    ) {
        self.name = name
        self.role = role
        self.label = label
        self.transform = transform
        self.intrinsics = intrinsics
        self.imageSize = imageSize
        self.imagePath = imagePath
        self.timestamp = timestamp
        self.poseSource = poseSource
        self.lightEstimate = lightEstimate
        self.environmentMap = environmentMap
    }
}

/// A USD camera's lens and filmback, from pinhole intrinsics.
public struct Filmback: Sendable, Equatable {
    public var focalLength: Double
    public var horizontalAperture: Double
    public var verticalAperture: Double
    public var horizontalApertureOffset: Double
    public var verticalApertureOffset: Double

    /// Width of the filmback; a 35 mm-style 36. Only ratios matter for projection.
    public static let width = 36.0

    /// USD projects a camera-space point to film coordinates `focalLength * (x, y) / -z`,
    /// shown in the window `offset ± aperture / 2`, film y up. The principal
    /// point (`cx`, `cy`, image y down) is where the optical axis lands, so the
    /// offsets put the window's centre that far from it.
    public init(intrinsics k: simd_float3x3, imageSize: SIMD2<Int>) {
        let w = Double(imageSize.x), h = Double(imageSize.y)
        let fx = Double(k.columns.0.x), fy = Double(k.columns.1.y)
        let cx = Double(k.columns.2.x), cy = Double(k.columns.2.y)
        let scale = Self.width / w  // film units per pixel, horizontally
        focalLength = fx * scale
        horizontalAperture = Self.width
        // fy may differ slightly from fx; keep the vertical field of view exact.
        verticalAperture = h * focalLength / fy
        horizontalApertureOffset = (w / 2 - cx) * scale
        verticalApertureOffset = (cy - h / 2) * focalLength / fy
    }
}

/// Writes test shots as a text USD layer, `shots.usda`: one `Camera` prim per
/// shot at its final pose, so a viewer shows each shot lined up with
/// `mesh.usda`, with its photo on a plane in front of the camera and ARKit's
/// light estimate as attributes.
///
/// Stopgap like `MeshUSDWriter`, until the OpenUSD core is integrated.
public enum ShotUSDWriter {
    /// How far in front of each camera its photo is shown, in metres.
    public static let imageDistance: Float = 0.3

    public static func write(_ shots: [ShotCamera], to url: URL) throws {
        try Data(usda(shots).utf8).write(to: url)
    }

    public static func usda(_ shots: [ShotCamera]) -> String {
        var text = """
        #usda 1.0
        (
            defaultPrim = "Shots"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Xform "Shots"
        {

        """
        for shot in shots {
            text += camera(shot)
        }
        text += "}\n"
        return text
    }

    private static func camera(_ shot: ShotCamera) -> String {
        let film = Filmback(intrinsics: shot.intrinsics, imageSize: shot.imageSize)
        let prim = "Shot_" + shot.name.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        var light = ""
        if let estimate = shot.lightEstimate {
            light = """
                    custom double aomma:light:ambientIntensity = \(estimate.ambientIntensity)
                    custom double aomma:light:ambientColorTemperature = \(estimate.ambientColorTemperature)

            """
        }
        if let map = shot.environmentMap {
            // An image like a DomeLight's latlong texture, not a light: dome lights add up.
            light += "        custom asset aomma:light:environment = @\(map)@\n"
        }
        var poseSource = ""
        if let source = shot.poseSource {
            poseSource = "        custom string aomma:shot:poseSource = \(quoted(source))\n"
        }
        return """
            def Camera "\(prim)"
            {
                matrix4d xformOp:transform = \(matrix(shot.transform))
                uniform token[] xformOpOrder = ["xformOp:transform"]
                float focalLength = \(film.focalLength)
                float horizontalAperture = \(film.horizontalAperture)
                float verticalAperture = \(film.verticalAperture)
                float horizontalApertureOffset = \(film.horizontalApertureOffset)
                float verticalApertureOffset = \(film.verticalApertureOffset)
                float2 clippingRange = (0.01, 100)
                custom string aomma:shot:name = \(quoted(shot.name))
                custom string aomma:shot:role = \(quoted(shot.role))
                custom string aomma:shot:label = \(quoted(shot.label))
                custom asset aomma:shot:image = @\(shot.imagePath)@
                custom double aomma:shot:timestamp = \(shot.timestamp)
        \(poseSource)\(light)
        \(imagePlane(shot))
            }


        """
    }

    /// The photo on a quad `imageDistance` in front of the camera, exactly
    /// filling its view, textured by a `UsdPreviewSurface` that emits the image
    /// so it shows unlit. Purpose "guide": a visual aid, not scene content, so
    /// viewers hide it unless guides are shown and consumers can skip it.
    private static func imagePlane(_ shot: ShotCamera) -> String {
        let k = shot.intrinsics
        let d = imageDistance
        let w = Float(shot.imageSize.x), h = Float(shot.imageSize.y)
        // Camera-space point at depth d for pixel (u, v), image y down.
        func corner(_ u: Float, _ v: Float) -> String {
            let x = (u - k.columns.2.x) / k.columns.0.x * d
            let y = -(v - k.columns.2.y) / k.columns.1.y * d
            return "(\(x), \(y), \(-d))"
        }
        // Bottom-left, bottom-right, top-right, top-left; counter-clockwise seen from the camera.
        let points = [corner(0, h), corner(w, h), corner(w, 0), corner(0, 0)].joined(separator: ", ")
        return """
                def Mesh "Image" (
                    prepend apiSchemas = ["MaterialBindingAPI"]
                )
                {
                    int[] faceVertexCounts = [4]
                    int[] faceVertexIndices = [0, 1, 2, 3]
                    point3f[] points = [\(points)]
                    texCoord2f[] primvars:st = [(0, 0), (1, 0), (1, 1), (0, 1)] (
                        interpolation = "vertex"
                    )
                    uniform token subdivisionScheme = "none"
                    uniform bool doubleSided = 1
                    uniform token purpose = "guide"
                    rel material:binding = <Material>
                    def Material "Material"
                    {
                        token outputs:surface.connect = <Surface.outputs:surface>
                        def Shader "Surface"
                        {
                            uniform token info:id = "UsdPreviewSurface"
                            color3f inputs:diffuseColor = (0, 0, 0)
                            color3f inputs:emissiveColor.connect = <../Texture.outputs:rgb>
                            float inputs:roughness = 1
                            token outputs:surface
                        }
                        def Shader "Texture"
                        {
                            uniform token info:id = "UsdUVTexture"
                            asset inputs:file = @\(shot.imagePath)@
                            float2 inputs:st.connect = <../UV.outputs:result>
                            token inputs:sourceColorSpace = "sRGB"
                            float3 outputs:rgb
                        }
                        def Shader "UV"
                        {
                            uniform token info:id = "UsdPrimvarReader_float2"
                            string inputs:varname = "st"
                            float2 outputs:result
                        }
                    }
                }
        """
    }

    /// USD matrices are row-vector: each row is one simd column.
    private static func matrix(_ m: simd_float4x4) -> String {
        let rows = [m.columns.0, m.columns.1, m.columns.2, m.columns.3].map { "(\($0.x), \($0.y), \($0.z), \($0.w))" }
        return "( " + rows.joined(separator: ", ") + " )"
    }

    private static func quoted(_ string: String) -> String {
        var escaped = ""
        for character in string {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return "\"" + escaped + "\""
    }
}
