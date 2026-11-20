import Foundation

/// Starts AommA runs over the HTTP API of its dashboard server (`aomma dashboard`).
struct AommAClient {
    enum Failure: LocalizedError {
        case badAddress
        case rejected(status: Int, detail: String)

        var errorDescription: String? {
            switch self {
            case .badAddress:
                "The AommA address is not a valid http:// URL."
            case .rejected(let status, let detail):
                "AommA answered \(status)\(detail.isEmpty ? "" : ": \(detail)")"
            }
        }
    }

    /// Where the send views start before the user types an address, kept under `addressKey` once edited.
    static let defaultAddress = "http://addisons-macbook-pro.tail02f787.ts.net:8765"
    static let addressKey = "aommaAddress"

    /// Base address of the dashboard server, e.g. `http://192.168.1.20:8765`.
    let baseAddress: String

    /// Sends `jpeg` to `POST /runs`, which saves it and starts `aomma run` on it; returns the run folder's name.
    /// A non-empty `name` becomes part of the photo's and the run folder's names.
    func startRun(jpeg: Data, name: String = "") async throws -> String {
        var request = try request(path: "runs", name: name, contentType: "image/jpeg")
        // Starting a run also saves the photo and launches a process, so allow more than the default.
        request.timeoutInterval = 60
        let (body, response) = try await URLSession.shared.upload(for: request, from: jpeg)
        return try decode(Started.self, body: body, response: response).run
    }

    /// Zips `folder`, a scan folder, and sends it to `POST /scans`, which unpacks it into AommA's `scans/`;
    /// returns the scan folder's name there. A non-empty `name` names that folder.
    func sendScan(folder: URL, name: String = "") async throws -> String {
        let zip = try await Task.detached { try Self.zip(folder) }.value
        defer { try? FileManager.default.removeItem(at: zip) }
        var request = try request(path: "scans", name: name, contentType: "application/zip")
        // The timeout is between packets, not for the whole upload; unpacking hundreds of MB takes a while.
        request.timeoutInterval = 300
        let (body, response) = try await URLSession.shared.upload(for: request, fromFile: zip)
        return try decode(Saved.self, body: body, response: response).scan
    }

    private func request(path: String, name: String, contentType: String) throws -> URLRequest {
        let trimmed = baseAddress.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed)?.appending(path: path), url.scheme?.hasPrefix("http") == true else {
            throw Failure.badAddress
        }
        var request = URLRequest(url: name.isEmpty ? url : url.appending(queryItems: [URLQueryItem(name: "name", value: name)]))
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    private func decode<Answer: Decodable>(_ type: Answer.Type, body: Data, response: URLResponse) throws -> Answer {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard status == 201 else {
            throw Failure.rejected(status: status, detail: String(decoding: body, as: UTF8.self).strippingTags)
        }
        return try JSONDecoder().decode(type, from: body)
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
}

private extension String {
    /// `http.server` error pages are HTML; keep just the message text.
    var strippingTags: String {
        replacing(/<[^>]*>/, with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
