import Foundation

/// Async client for the CutRoll v2 endpoints (director, creator DNA,
/// templates). Inject a `URLSession` to stub the network in tests.
public struct CutRollV2Client: Sendable {
    public enum ClientError: LocalizedError, Equatable {
        case invalidResponse
        case http(status: Int, detail: String?)
        case timeout
        case transport(String)
        case decoding(String)

        public var errorDescription: String? {
            switch self {
            case .invalidResponse: "The editing service didn’t return an HTTP response."
            case .http(let status, let detail):
                detail.map { "The editing service returned HTTP \(status): \($0)" }
                    ?? "The editing service returned HTTP \(status). Try again."
            case .timeout: "The director took too long. Please try again."
            case .transport(let message): message
            case .decoding: "The editing service returned an unreadable response."
            }
        }
    }

    public static let directTimeout: TimeInterval = 45
    public static let analyzeTimeout: TimeInterval = 60
    public static let defaultTimeout: TimeInterval = 20

    public let baseURL: URL
    public let session: URLSession

    public init(baseURL: URL = AppConfig.edlBaseURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    /// `POST /v2/direct`: the multi-track directed plan (or carousel).
    public func direct(_ request: DirectRequest) async throws -> DirectResponse {
        try await send(makeRequest(path: "v2/direct", method: "POST", body: request, timeout: Self.directTimeout))
    }

    /// `POST /v2/profile/analyze`: builds a `CreatorDNA` from reference frames/transcripts.
    public func analyzeProfile(_ request: AnalyzeProfileRequest) async throws -> AnalyzeProfileResponse {
        try await send(makeRequest(path: "v2/profile/analyze", method: "POST", body: request,
                                   timeout: Self.analyzeTimeout))
    }

    /// Replace a previously learned profile when the creator chooses a new starter.
    public func saveProfile(_ dna: CreatorDNA) async throws -> CreatorDNA {
        try await send(makeRequest(path: "v2/profile/\(dna.profileId)", method: "PUT", body: dna))
    }

    /// `POST /v2/profile/feedback`: one silent taste signal; returns the updated DNA.
    public func sendFeedback(_ request: ProfileFeedbackRequest) async throws -> ProfileFeedbackResponse {
        try await send(makeRequest(path: "v2/profile/feedback", method: "POST", body: request))
    }

    /// `GET /v2/templates[?format=video|carousel]`.
    public func fetchTemplates(format: OutputFormat? = nil) async throws -> [TemplateBlueprint] {
        let query = format.map { [URLQueryItem(name: "format", value: $0.rawValue)] } ?? []
        let response: TemplatesListResponse = try await send(
            makeRequest(path: "v2/templates", method: "GET", query: query)
        )
        return response.templates
    }

    /// `GET /v2/profile/presets`: starter vibes.
    public func fetchPresets() async throws -> [CreatorDNA] {
        try await send(makeRequest(path: "v2/profile/presets", method: "GET"))
    }

    // MARK: - Plumbing

    func makeRequest(
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        timeout: TimeInterval = CutRollV2Client.defaultTimeout
    ) throws -> URLRequest {
        try makeRequest(path: path, method: method, query: query, bodyData: nil, timeout: timeout)
    }

    func makeRequest<Body: Encodable>(
        path: String,
        method: String,
        body: Body,
        timeout: TimeInterval = CutRollV2Client.defaultTimeout
    ) throws -> URLRequest {
        try makeRequest(path: path, method: method, query: [], bodyData: JSONEncoder().encode(body), timeout: timeout)
    }

    private func makeRequest(
        path: String, method: String, query: [URLQueryItem], bodyData: Data?, timeout: TimeInterval
    ) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path),
                                             resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bodyData {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }
        return request
    }

    private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw ClientError.timeout
            case .cancelled: throw CancellationError()
            default: throw ClientError.transport(error.localizedDescription)
            }
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.http(status: http.statusCode, detail: Self.detail(from: data))
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw ClientError.decoding(String(describing: error))
        }
    }

    /// FastAPI errors look like `{"detail": "..."}` (or a validation list).
    static func detail(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let text = object["detail"] as? String { return text }
        if let list = object["detail"] as? [[String: Any]] {
            let messages = list.compactMap { $0["msg"] as? String }
            return messages.isEmpty ? nil : messages.joined(separator: "; ")
        }
        return nil
    }
}
