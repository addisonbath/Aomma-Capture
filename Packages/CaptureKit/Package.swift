// swift-tools-version: 6.2
import PackageDescription

// Code shared by the capture apps that depends on no capture API: the scan folder
// format, USD text writers and reader, alignment maths and the AommA client.
// `CaptureKit` must not import ARKit, RealityKit or UIKit, so it also builds and
// tests on the Mac (`swift test` in this folder).
let package = Package(
    name: "CaptureKit",
    platforms: [.iOS(.v18), .visionOS(.v26), .macOS(.v15)],
    products: [
        .library(name: "CaptureKit", targets: ["CaptureKit"]),
        .library(name: "CaptureKitUI", targets: ["CaptureKitUI"]),
    ],
    targets: [
        .target(name: "CaptureKit"),
        .target(name: "CaptureKitUI", dependencies: ["CaptureKit"]),
        .testTarget(name: "CaptureKitTests", dependencies: ["CaptureKit"]),
    ]
)
