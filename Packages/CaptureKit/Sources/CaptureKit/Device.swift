import Foundation
import simd

/// A 4x4 matrix as 16 floats, column-major, the encoding of every matrix in a scan.
public func flatten(_ t: simd_float4x4) -> [Float] {
    [t.columns.0, t.columns.1, t.columns.2, t.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
}

/// The matrix encoded by `flatten`, or nil if `values` does not hold 16 floats.
public func matrix(fromFlat values: [Float]) -> simd_float4x4? {
    guard values.count == 16 else { return nil }
    return simd_float4x4(columns: (
        SIMD4(values[0], values[1], values[2], values[3]),
        SIMD4(values[4], values[5], values[6], values[7]),
        SIMD4(values[8], values[9], values[10], values[11]),
        SIMD4(values[12], values[13], values[14], values[15])
    ))
}

public extension simd_float4x4 {
    /// The translation column.
    var position: SIMD3<Float> { SIMD3(columns.3.x, columns.3.y, columns.3.z) }

    /// Transforms a point.
    func transformPoint(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = self * SIMD4(p, 1)
        return SIMD3(q.x, q.y, q.z)
    }
}

/// What produced a scan: written to `capture.json` and `manifest.json`.
public enum DeviceInfo {
    /// The device's model identifier, such as "iPad8,9" or "RealityDevice14,1".
    public static let model: String = {
        var machine = utsname()
        uname(&machine)
        return withUnsafeBytes(of: machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    /// "iOS", "visionOS" or "macOS".
    public static var platform: String {
        #if os(visionOS)
        "visionOS"
        #elseif os(iOS)
        "iOS"
        #else
        "macOS"
        #endif
    }

    /// The OS version as `UIDevice.systemVersion` writes it: "18.2", or "18.2.1" when there is a patch.
    public static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// `CFBundleShortVersionString` of the running app.
    public static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    /// `CFBundleVersion` of the running app.
    public static var appBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }
}
