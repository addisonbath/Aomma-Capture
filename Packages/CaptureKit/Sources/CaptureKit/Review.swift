import Foundation
import simd

/// A person's verdict on one generated object, judged in the room.
public enum Judgment: String, Codable, Sendable, CaseIterable {
    case notJudged
    case approved
    case wrongPosition
    case wrongSize
    case wrongType
    case shouldNotExist

    public var title: String {
        switch self {
        case .notJudged: "Not judged"
        case .approved: "Approved"
        case .wrongPosition: "Wrong position"
        case .wrongSize: "Wrong size"
        case .wrongType: "Wrong type"
        case .shouldNotExist: "Shouldn't exist"
        }
    }
}

/// One object's review: the judgment and any edit made to it.
public struct ObjectReview: Codable, Sendable, Equatable {
    public var objectId: String
    public var primPath: String
    public var judgment: Judgment = .notJudged
    public var note: String = ""
    public var deleted = false
    /// The object's transform relative to its parent prim after it was moved, column-major, or nil if not moved.
    public var parentFromObject: [Float]?
    /// The same, relative to the scan's world frame, so a reader need not compose the hierarchy.
    public var scanFromObject: [Float]?
    /// Distance from the object's surface to the nearest live mesh point, metres, when measured.
    public var distance: Distance?

    public struct Distance: Codable, Sendable, Equatable {
        public var median: Float
        public var p90: Float

        public init(median: Float, p90: Float) {
            self.median = median
            self.p90 = p90
        }
    }

    public init(objectId: String, primPath: String) {
        self.objectId = objectId
        self.primPath = primPath
    }

    public var isMoved: Bool { parentFromObject != nil }
}

/// Contents of `review.json`: a review of one AommA run, made in the room.
public struct Review: Codable, Sendable {
    public struct Alignment: Codable, Sendable {
        /// Scan world frame to the headset's world frame, column-major.
        public var headsetFromScan: [Float]
        public var report: AlignmentReport
        /// "auto" or "manual": how the rough placement was found.
        public var placement: String
        /// "whole" when fitted to everything seen, "room" when only to the current room.
        public var scope: String

        public init(headsetFromScan: [Float], report: AlignmentReport, placement: String, scope: String) {
            self.headsetFromScan = headsetFromScan
            self.report = report
            self.placement = placement
            self.scope = scope
        }
    }

    public var contractVersion = scanContractVersion
    public var scan: String
    public var runId: String
    public var created: Date
    public var device = DeviceInfo.model
    public var app = DeviceInfo.appVersion
    public var alignment: Alignment?
    public var objects: [ObjectReview]
    public var note: String

    public init(scan: String, runId: String, created: Date = .now, alignment: Alignment?, objects: [ObjectReview], note: String) {
        self.scan = scan
        self.runId = runId
        self.created = created
        self.alignment = alignment
        self.objects = objects
        self.note = note
    }

    /// Writes `review.json` and `edits.usda` into `folder`, creating it.
    public func write(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ScanFolder.jsonEncoder.encode(self).write(to: folder.appending(path: "review.json"))
        try Data(EditsUSDWriter.text(for: objects, scan: scan, runId: runId).utf8).write(to: folder.appending(path: "edits.usda"))
    }
}

/// Writes `edits.usda`: the user's edits as `over`s on `aomma.usda`'s prim paths.
///
/// A moved object gets a single `xformOp:transform` (its new transform relative
/// to its parent), a deleted one `active = false`, an approved one
/// `customData` `aomma:approved`. The provenance is the layer's
/// `customLayerData`: USD allows `customData` only on prims. Objects with no edit and no approval are left out.
/// Stopgap text writer until the OpenUSD core is integrated.
public enum EditsUSDWriter {
    public static func text(for objects: [ObjectReview], scan: String, runId: String) -> String {
        final class Node {
            var children: [(String, Node)] = []
            var review: ObjectReview?

            func child(_ name: String) -> Node {
                if let existing = children.first(where: { $0.0 == name }) { return existing.1 }
                let node = Node()
                children.append((name, node))
                return node
            }
        }

        let root = Node()
        for object in objects where object.isMoved || object.deleted || object.judgment == .approved {
            let names = object.primPath.split(separator: "/").map(String.init)
            guard !names.isEmpty, names.allSatisfy(isIdentifier) else { continue }
            var node = root
            for name in names {
                node = node.child(name)
            }
            node.review = object
        }

        var out = """
        #usda 1.0
        (
            customLayerData = {
                string "aomma:contractVersion" = "\(scanContractVersion)"
                string "aomma:runId" = "\(escaped(runId))"
                string "aomma:source" = "\(escaped(scan))"
            }
            metersPerUnit = 1
            upAxis = "Y"
        )

        """

        func emit(_ name: String, _ node: Node, indent: String) {
            var metadata: [String] = []
            var body: [String] = []
            if let review = node.review {
                if review.deleted {
                    metadata.append("active = false")
                }
                if review.judgment == .approved {
                    metadata.append("customData = {\n\(indent)        bool \"aomma:approved\" = 1\n\(indent)    }")
                }
                if let flat = review.parentFromObject, let m = matrix(fromFlat: flat) {
                    // USD's matrix4d is row-vector convention: its rows are simd's columns.
                    let rows = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
                        .map { "(\(Double($0.x)), \(Double($0.y)), \(Double($0.z)), \(Double($0.w)))" }
                        .joined(separator: ", ")
                    body.append("matrix4d xformOp:transform = (\(rows))")
                    body.append("uniform token[] xformOpOrder = [\"xformOp:transform\"]")
                }
            }
            out += "\n\(indent)over \"\(name)\""
            if !metadata.isEmpty {
                out += " (\n" + metadata.map { "\(indent)    \($0)" }.joined(separator: "\n") + "\n\(indent))"
            }
            out += "\n\(indent){\n"
            for line in body {
                out += "\(indent)    \(line)\n"
            }
            for (childName, child) in node.children {
                emit(childName, child, indent: indent + "    ")
            }
            out += "\(indent)}\n"
        }

        for (name, node) in root.children {
            emit(name, node, indent: "")
        }
        return out
    }

    /// A valid USD prim name: a letter or underscore, then letters, digits or underscores.
    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || CharacterSet.letters.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || CharacterSet.alphanumerics.contains($0) }
    }

    private static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
