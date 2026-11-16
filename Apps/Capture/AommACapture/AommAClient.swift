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

    /// Base address of the dashboard server, e.g. `http://192.168.1.20:8765`.
    let baseAddress: String

    /// Sends `jpeg` to `POST /runs`, which saves it and starts `aomma run` on it; returns the run folder's name.
    /// A non-empty `name` becomes part of the photo's and the run folder's names.
    func startRun(jpeg: Data, name: String = "") async throws -> String {
        let trimmed = baseAddress.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed)?.appending(path: "runs"), url.scheme?.hasPrefix("http") == true else {
            throw Failure.badAddress
        }
        var request = URLRequest(url: name.isEmpty ? url : url.appending(queryItems: [URLQueryItem(name: "name", value: name)]))
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        // Starting a run also saves the photo and launches a process, so allow more than the default.
        request.timeoutInterval = 60
        let (body, response) = try await URLSession.shared.upload(for: request, from: jpeg)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard status == 201 else {
            throw Failure.rejected(status: status, detail: String(decoding: body, as: UTF8.self).strippingTags)
        }
        return try JSONDecoder().decode(Started.self, from: body).run
    }

    private struct Started: Decodable {
        let run: String
    }
}

private extension String {
    /// `http.server` error pages are HTML; keep just the message text.
    var strippingTags: String {
        replacing(/<[^>]*>/, with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
