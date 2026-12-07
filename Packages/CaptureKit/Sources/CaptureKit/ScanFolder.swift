import Foundation

/// The scan contract's version, written to `manifest.json`, `review.json` and `edits.usda`.
/// Keep it equal to the version at the top of `docs/scan-contract.md`.
public let scanContractVersion = "0.11"

/// A scan folder, `Documents/Scan-<unix timestamp>/`.
public struct ScanFolder: Sendable {
    public let url: URL
    public let created: Date

    public init(created: Date = .now, in parent: URL = URL.documentsDirectory) {
        self.created = created
        url = parent.appending(path: "Scan-\(Int(created.timeIntervalSince1970))")
    }

    public var name: String { url.lastPathComponent }

    /// Every regular file in the folder, relative to it, sorted, except those in `excluding`.
    public func files(excluding: Set<String> = []) -> [String] {
        var files: [String] = []
        let enumerator = FileManager.default.enumerator(atPath: url.path(percentEncoded: false))
        while let path = enumerator?.nextObject() as? String {
            if enumerator?.fileAttributes?[.type] as? FileAttributeType == .typeRegular, !excluding.contains(path) {
                files.append(path)
            }
        }
        return files.sorted()
    }

    public func contains(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appending(path: path).path(percentEncoded: false))
    }

    /// Writes `capture.json`, listing every file in the folder but itself.
    public func writeCaptureInfo(_ info: CaptureInfo) throws {
        var info = info
        info.files = files(excluding: ["capture.json"])
        try Self.jsonEncoder.encode(info).write(to: url.appending(path: "capture.json"))
    }

    /// Writes `manifest.json`, naming the files of each role that the folder holds.
    public func writeManifest() throws {
        var roles: [String: String] = [:]
        for (role, path) in Manifest.knownFiles where contains(path) {
            roles[role] = path
        }
        let manifest = Manifest(
            contractVersion: scanContractVersion,
            scanId: name,
            createdAt: created,
            producer: .init(
                app: "AommACapture",
                version: DeviceInfo.appVersion,
                build: DeviceInfo.appBuild,
                device: DeviceInfo.model,
                platform: DeviceInfo.platform
            ),
            files: roles
        )
        try Self.jsonEncoder.encode(manifest).write(to: url.appending(path: "manifest.json"))
    }

    /// Pretty, sorted keys, ISO 8601 dates: the encoding of `capture.json` and `manifest.json`.
    public static var jsonEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

/// Contents of `capture.json`: what made the scan and what it holds.
/// Counts that a platform does not produce are nil and left out.
public struct CaptureInfo: Encodable, Sendable {
    public struct App: Encodable, Sendable {
        public var version: String
        public var build: String
    }

    public var app = App(version: DeviceInfo.appVersion, build: DeviceInfo.appBuild)
    public var device = DeviceInfo.model
    public var os = DeviceInfo.osVersion
    public var platform = DeviceInfo.platform
    public var created: Date
    /// visionOS: room anchors in `roomsVision.json`. iOS scans before 0.8: rooms in `rooms.json`.
    public var rooms: Int?
    public var shots: Int?
    public var keyframes: Int?
    /// visionOS: plane anchors in `planes.json`.
    public var planes: Int?
    /// visionOS: head poses in `poses.json`.
    public var poses: Int?
    public var marker: MarkerBoard?
    /// Filled in by `ScanFolder.writeCaptureInfo`.
    public var files: [String] = []

    public init(created: Date, rooms: Int? = nil, shots: Int? = nil, keyframes: Int? = nil, planes: Int? = nil, poses: Int? = nil, marker: MarkerBoard? = nil) {
        self.created = created
        self.rooms = rooms
        self.shots = shots
        self.keyframes = keyframes
        self.planes = planes
        self.poses = poses
        self.marker = marker
    }
}

/// Contents of `manifest.json`.
public struct Manifest: Codable, Sendable {
    public struct Producer: Codable, Sendable {
        public var app: String
        public var version: String
        public var build: String
        public var device: String
        public var platform: String
    }

    public var contractVersion: String
    public var scanId: String
    public var createdAt: Date
    public var producer: Producer
    /// Role to path, for the roles in `knownFiles` that the scan holds.
    public var files: [String: String]

    /// Every role a scan may hold, and its path.
    public static let knownFiles: [String: String] = [
        "parametric": "parametric.usdz",
        "rooms": "rooms.json",
        "mesh": "mesh.usda",
        "frames": "frames/frames.json",
        "shots": "shots/shots.json",
        "shotCameras": "shots.usda",
        "diagnostics": "diagnostics.json",
        "planes": "planes.json",
        "roomsVision": "roomsVision.json",
        "poses": "poses.json",
    ]
}
