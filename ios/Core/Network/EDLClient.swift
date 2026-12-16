import Foundation

struct EDLClient: Sendable {
    enum ClientError: LocalizedError {
        case invalidResponse
        case http(Int)
        case timeout
        case transport(URLError)
        case invalidEDL

        var errorDescription: String? {
            switch self {
            case .invalidResponse: "The editing service didn’t return an HTTP response."
            case .http(let status): "The editing service returned HTTP \(status). Try again."
            case .timeout: "The edit took longer than 30 seconds. Please try again."
            case .transport(let error): error.localizedDescription
            case .invalidEDL: "The editing service returned an unreadable cut. Please regenerate it."
            }
        }
    }

    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func generate(_ request: EDLRequest) async throws -> EDLResponse {
        var post = URLRequest(url: AppConfig.edlBaseURL.appendingPathComponent("v1/edl"),
                              timeoutInterval: 30)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONEncoder().encode(request)
        do {
            let (data, response) = try await session.data(for: post)
            guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw ClientError.http(http.statusCode) }
            let result = try JSONDecoder().decode(EDLResponse.self, from: data)
            var seen = Set<Int>()
            guard result.clauses.allSatisfy({
                $0.startMs >= 0 && $0.endMs > $0.startMs && seen.insert($0.id).inserted
            }) else { throw ClientError.invalidEDL }
            return result
        } catch is DecodingError {
            throw ClientError.invalidEDL
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw ClientError.timeout
            case .cancelled: throw CancellationError()
            default: throw ClientError.transport(error)
            }
        }
    }
}
