import Foundation

/// Talks to the HTTP API of AommA's dashboard server (`aomma dashboard`): starts
/// runs, uploads scans, fetches a scan's result and sends reviews back. The
/// endpoints are specified in `docs/scan-contract.md`.
public struct AommAClient: Sendable {
    public enum Failure: LocalizedError {
        case badAddress
        case rejected(status: Int, detail: String)

        public var errorDescription: String? {
            switch self {
            case .badAddress:
                "The AommA address is not a valid http:// URL."
            case .rejected(let status, let detail):
                "AommA answered \(status)\(detail.isEmpty ? "" : ": \(detail)")"
            }
        }
    }

    /// Where the send views start before the user types an address, kept under `addressKey` once edited.
    public static let defaultAddress = "http://addisons-macbook-pro.tail02f787.ts.net:8765"
    public static let addressKey = "aommaAddress"

    /// Base address of the dashboard server, e.g. `http://192.168.1.20:8765`.
    public let baseAddress: String

    public init(baseAddress: String) {
        self.baseAddress = baseAddress
    }

    // MARK: Runs and scans

    /// Sends `jpeg` to `POST /runs`, which saves it and starts `aomma run` on it; returns the run folder's name.
    /// A non-empty `name` becomes part of the photo's and the run folder's names.
    public func startRun(jpeg: Data, name: String = "") async throws -> String {
        var request = try request(["runs"], method: "POST", name: name, contentType: "image/jpeg")
        // Starting a run also saves the photo and launches a process, so allow more than the default.
        request.timeoutInterval = 60
        let (body, response) = try await URLSession.shared.upload(for: request, from: jpeg)
        return try decode(Started.self, body: body, response: response, expecting: 201).run
    }

    /// Zips `folder`, a scan folder, and sends it to `POST /scans`, which unpacks it into AommA's `scans/`;
    /// returns the scan folder's name there. A non-empty `name` names that folder.
    public func sendScan(folder: URL, name: String = "") async throws -> String {
        try await upload(folder: folder, to: ["scans"], name: name, answer: Saved.self).scan
    }

    // MARK: Results and reviews

    /// A scan as `GET /scans` lists it.
    public struct RemoteScan: Codable, Sendable, Identifiable, Hashable {
        /// The scan folder's name in AommA's `scans/`.
        public var scan: String
        /// ISO 8601, as AommA writes it; kept as text so a format variation can't fail the whole list.
        public var created: String?
        public var platform: String?
        /// The newest run made from this scan, or nil; `runs(scan:)` lists those with a result.
        public var latestRun: String?

        public var id: String { scan }
    }

    /// The scans AommA holds, from `GET /scans`.
    public func scans() async throws -> [RemoteScan] {
        let (body, response) = try await URLSession.shared.data(for: request(["scans"], method: "GET"))
        return try decode([RemoteScan].self, body: body, response: response, expecting: 200)
    }

    /// A run of a scan that has a result, as `GET /scans/<scan>/runs` lists it.
    public struct RemoteRun: Codable, Sendable, Identifiable, Hashable {
        /// The run folder's name in AommA's `runs/`, which is also the result's `runId`.
        public var run: String
        /// ISO 8601, when the run was made; kept as text.
        public var created: String?
        /// The input shot the run was made from, such as "005".
        public var shot: String?
        /// How many objects the run places, the room's floor and walls included.
        public var objects: Int

        public var id: String { run }
    }

    /// The scan's runs that have a result, newest first, from `GET /scans/<scan>/runs`.
    public func runs(scan: String) async throws -> [RemoteRun] {
        let (body, response) = try await URLSession.shared.data(for: request(["scans", scan, "runs"], method: "GET"))
        return try decode([RemoteRun].self, body: body, response: response, expecting: 200)
    }

    /// AommA's result for a scan: of the run named `run` (`GET /scans/<scan>/runs/<run>/result`), or of the
    /// newest run with one when `run` is nil (`GET /scans/<scan>/result`).
    public func result(scan: String, run: String? = nil) async throws -> AommAResult {
        let (body, response) = try await URLSession.shared.data(for: request(Self.resultPath(scan: scan, run: run), method: "GET"))
        return try decode(AommAResult.self, body: body, response: response, expecting: 200)
    }

    /// Downloads a file of a result, such as `scene.usdz`, to `destination`: of the run named `run`, or of the
    /// newest run's when `run` is nil.
    public func downloadResultFile(scan: String, run: String? = nil, path: String, to destination: URL) async throws {
        try await download(Self.resultPath(scan: scan, run: run) + path.split(separator: "/").map(String.init), to: destination)
    }

    static func resultPath(scan: String, run: String?) -> [String] {
        run.map { ["scans", scan, "runs", $0, "result"] } ?? ["scans", scan, "result"]
    }

    /// Downloads a file of the scan folder itself (`GET /scans/<scan>/files/<path>`), such as `mesh.usda`, to `destination`.
    public func downloadScanFile(scan: String, path: String, to destination: URL) async throws {
        try await download(["scans", scan, "files"] + path.split(separator: "/").map(String.init), to: destination)
    }

    /// Zips a review folder and sends it to `POST /scans/<scan>/reviews`; returns the review folder's name there.
    public func sendReview(scan: String, folder: URL) async throws -> String {
        try await upload(folder: folder, to: ["scans", scan, "reviews"], name: "", answer: SavedReview.self).review
    }

    // MARK: Plumbing

    private func upload<Answer: Decodable>(folder: URL, to path: [String], name: String, answer: Answer.Type) async throws -> Answer {
        let zip = try await Task.detached { try Self.zip(folder) }.value
        defer { try? FileManager.default.removeItem(at: zip) }
        var request = try request(path, method: "POST", name: name, contentType: "application/zip")
        // The timeout is between packets, not for the whole upload; unpacking hundreds of MB takes a while.
        request.timeoutInterval = 300
        let (body, response) = try await URLSession.shared.upload(for: request, fromFile: zip)
        return try decode(answer, body: body, response: response, expecting: 201)
    }

    private func download(_ path: [String], to destination: URL) async throws {
        var request = try request(path, method: "GET")
        request.timeoutInterval = 300
        let (file, response) = try await URLSession.shared.download(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard status == 200 else {
            let body = (try? Data(contentsOf: file)) ?? Data()
            throw Failure.rejected(status: status, detail: String(decoding: body, as: UTF8.self).strippingTags)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func request(_ path: [String], method: String, name: String = "", contentType: String? = nil) throws -> URLRequest {
        let trimmed = baseAddress.trimmingCharacters(in: .whitespaces)
        guard var url = URL(string: trimmed), url.scheme?.hasPrefix("http") == true else {
            throw Failure.badAddress
        }
        for component in path {
            url.append(path: component)
        }
        var request = URLRequest(url: name.isEmpty ? url : url.appending(queryItems: [URLQueryItem(name: "name", value: name)]))
        request.httpMethod = method
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func decode<Answer: Decodable>(_ type: Answer.Type, body: Data, response: URLResponse, expecting expected: Int) throws -> Answer {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard status == expected else {
            throw Failure.rejected(status: status, detail: String(decoding: body, as: UTF8.self).strippingTags)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: body)
    }

    /// A zip of `folder` (holding the folder itself) in the temporary directory, made by the system's file coordinator.
    private static func zip(_ folder: URL) throws -> URL {
        var result: Result<URL, Error> = .failure(CocoaError(.fileReadUnknown))
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zipped in
            // The coordinator deletes its zip when this block returns, so keep a copy.
            let copy = URL.temporaryDirectory.appending(path: "\(folder.lastPathComponent)-\(UUID().uuidString).zip")
            result = Result { try FileManager.default.copyItem(at: zipped, to: copy); return copy }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private struct Started: Decodable {
        let run: String
    }

    private struct Saved: Decodable {
        let scan: String
    }

    private struct SavedReview: Decodable {
        let review: String
    }
}

/// AommA's latest result for a scan, as `GET /scans/<scan>/result` answers.
public struct AommAResult: Codable, Sendable, Equatable {
    /// One generated object.
    public struct Object: Codable, Sendable, Equatable, Identifiable {
        /// `aomma:objectId`, stable across re-runs.
        public var objectId: String
        /// The object's prim path in `aomma.usda`, such as `/AommA/Objects/Sofa_01`.
        public var primPath: String
        /// What AommA thinks it is, such as "sofa", or nil.
        public var label: String?

        public var id: String { objectId }

        public init(objectId: String, primPath: String, label: String? = nil) {
            self.objectId = objectId
            self.primPath = primPath
            self.label = label
        }
    }

    public var scan: String
    public var runId: String
    public var contractVersion: String
    /// Path of the flattened scene under `/scans/<scan>/result/`, normally "scene.usdz".
    public var scene: String
    public var objects: [Object]
}

private extension String {
    /// `http.server` error pages are HTML; keep just the message text.
    var strippingTags: String {
        replacing(/<[^>]*>/, with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
