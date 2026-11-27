@testable import CaptureKit
import Foundation
import simd
import Testing

/// The review app's calls against a running AommA dashboard, through `AommAClient`, as the
/// headset makes them. Skipped unless `AOMMA_ADDRESS` (e.g. `http://127.0.0.1:8765`) and
/// `AOMMA_SCAN` (a scan with a result) are set:
///
///     AOMMA_ADDRESS=http://127.0.0.1:8765 AOMMA_SCAN=Scan-OfficeScan-1795136900 \
///       AOMMA_LIVE_OUT=/tmp/live swift test --filter LiveAommA
///
/// It sends one review, with one object moved, one deleted and one approved. With
/// `AOMMA_LIVE_OUT` set, the downloads and `sent.json` (what was sent and the review's
/// name on AommA) are kept there, for AommA's side to check the review composes.
private let liveAddress = ProcessInfo.processInfo.environment["AOMMA_ADDRESS"]
private let liveScan = ProcessInfo.processInfo.environment["AOMMA_SCAN"]

@Suite(.enabled(if: liveAddress != nil && liveScan != nil))
struct LiveAommATests {
    static let address = liveAddress
    static let scan = liveScan

    /// The moved object's new transform relative to its parent: half a metre along x, a quarter turn about y.
    static let moved = simd_float4x4(simd_quatf(angle: .pi / 2, axis: [0, 1, 0])) * simd_float4x4(columns: (
        [1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0.5, 0, 0, 1]
    ))

    @Test func reviewRoundTrip() async throws {
        let client = AommAClient(baseAddress: try #require(Self.address))
        let scan = try #require(Self.scan)
        let out = ProcessInfo.processInfo.environment["AOMMA_LIVE_OUT"].map { URL(filePath: $0) }
            ?? URL.temporaryDirectory.appending(path: "aomma-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // GET /scans
        let listed = try await client.scans()
        let entry = try #require(listed.first { $0.scan == scan }, "\(scan) is not in GET /scans")
        #expect(entry.latestRun != nil)

        // GET /scans/<scan>/runs, newest first; the newest's result is also GET /scans/<scan>/result.
        let runs = try await client.runs(scan: scan)
        let newest = try #require(runs.first, "\(scan) has no run with a result")
        #expect(runs.map(\.run) == runs.map(\.run).sorted(by: >), "runs are not newest first")
        #expect(try await client.result(scan: scan).runId == newest.run)

        // GET /scans/<scan>/runs/<run>/result, for the run with the most objects (as a person would choose
        // one with furniture over a shell-only run).
        let chosen = try #require(runs.max { $0.objects < $1.objects })
        let result = try await client.result(scan: scan, run: chosen.run)
        #expect(result.runId == chosen.run)
        #expect(result.objects.count == chosen.objects, "the listing and the result disagree on the object count")
        await #expect(throws: AommAClient.Failure.self) { try await client.result(scan: scan, run: "no-such-run") }
        #expect(result.scan == scan)
        #expect(result.contractVersion == scanContractVersion)
        #expect(result.objects.count >= 3, "the test needs three objects to move, delete and approve")
        #expect(Set(result.objects.map(\.objectId)).count == result.objects.count, "object ids repeat")
        for object in result.objects {
            #expect(object.primPath.hasPrefix("/AommA/Objects/"), "\(object.primPath)")
            #expect(object.primPath.split(separator: "/").allSatisfy { EditsUSDWriter.isIdentifier(String($0)) },
                    "\(object.primPath) is not a valid prim path, so edits.usda would leave it out")
        }

        // GET /scans/<scan>/runs/<run>/result/scene.usdz and /files/mesh.usda
        let sceneURL = out.appending(path: result.scene)
        try await client.downloadResultFile(scan: scan, run: chosen.run, path: result.scene, to: sceneURL)
        try JSONEncoder().encode(result).write(to: out.appending(path: "result.json"))
        let usdz = try Data(contentsOf: sceneURL)
        #expect(usdz.starts(with: [0x50, 0x4B, 0x03, 0x04]), "scene.usdz is not a zip package")
        let meshURL = out.appending(path: "mesh.usda")
        try await client.downloadScanFile(scan: scan, path: "mesh.usda", to: meshURL)
        let chunks = try MeshUSDReader.read(meshURL)
        #expect(!chunks.isEmpty && chunks.allSatisfy { !$0.indices.isEmpty })

        // POST /scans/<scan>/reviews
        var objects = result.objects.map { ObjectReview(objectId: $0.objectId, primPath: $0.primPath) }
        objects[0].parentFromObject = Self.flat(Self.moved)
        objects[0].judgment = .wrongPosition
        objects[1].deleted = true
        objects[1].judgment = .shouldNotExist
        objects[2].judgment = .approved
        let report = AlignmentReport(rms: 0.012, inlierFraction: 0.8, coverage: 0.6, wellConstrained: true, iterations: 9, sourcePoints: 4000)
        let review = Review(
            scan: scan, runId: result.runId,
            alignment: .init(headsetFromScan: Self.flat(matrix_identity_float4x4), report: report, placement: "auto", scope: "whole"),
            objects: objects, note: "LiveAommATests"
        )
        let folder = out.appending(path: "review-\(scan)-\(Int(Date.now.timeIntervalSince1970))")
        try review.write(to: folder)
        let name = try await client.sendReview(scan: scan, folder: folder)
        #expect(!name.isEmpty)

        // A review for another scan is refused.
        var wrong = review
        wrong.scan = "Scan-Elsewhere"
        let wrongFolder = out.appending(path: "review-wrong-scan")
        try wrong.write(to: wrongFolder)
        await #expect(throws: AommAClient.Failure.self) { try await client.sendReview(scan: scan, folder: wrongFolder) }

        let sent: [String: Any] = [
            "scan": scan, "runId": result.runId, "review": name,
            "moved": objects[0].primPath, "movedMatrix": Self.flat(Self.moved),
            "deleted": objects[1].primPath, "approved": objects[2].primPath,
        ]
        try JSONSerialization.data(withJSONObject: sent, options: [.prettyPrinted, .sortedKeys])
            .write(to: out.appending(path: "sent.json"))
    }

    static func flat(_ m: simd_float4x4) -> [Float] {
        [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }
}
