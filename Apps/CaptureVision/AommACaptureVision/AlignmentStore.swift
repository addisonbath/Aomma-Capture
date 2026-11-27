import CaptureKit
import Foundation
import simd

/// An accepted alignment of a scan to this headset's world, saved so it comes
/// back without realigning. The world anchor sits near where the wearer stood
/// when accepting (anchors are most accurate near their content), and the
/// scan's frame is stored relative to it.
struct SavedAlignment: Codable, Sendable {
    var worldAnchorID: UUID
    /// The scan's world frame relative to the anchor, column-major.
    var anchorFromScan: [Float]
    var report: AlignmentReport
    var placement: String
    var scope: String
    var accepted: Date
}

/// Saved alignments by AommA scan name, in Application Support.
struct AlignmentStore {
    private let url = URL.applicationSupportDirectory.appending(path: "alignments.json")

    func load() -> [String: SavedAlignment] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: SavedAlignment].self, from: data)) ?? [:]
    }

    func save(_ alignments: [String: SavedAlignment]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(alignments).write(to: url)
    }
}
