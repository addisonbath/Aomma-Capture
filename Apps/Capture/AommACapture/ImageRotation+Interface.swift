import CaptureKit
import simd
import UIKit

extension ImageRotation {
    /// The rotation that makes an image upright for the interface orientation.
    init(_ orientation: UIInterfaceOrientation) {
        switch orientation {
        case .portrait: self = .clockwise
        case .landscapeLeft: self = .half
        case .portraitUpsideDown: self = .counterclockwise
        default: self = .none
        }
    }

    /// The gravity-based rotation, or the interface orientation's when gravity is ambiguous.
    init(transform: simd_float4x4, orientation: UIInterfaceOrientation) {
        self = ImageRotation(gravityFrom: transform) ?? ImageRotation(orientation)
    }
}
