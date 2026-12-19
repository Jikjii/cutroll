import Foundation

struct CloneCreatorResponse: Decodable, Sendable {
    struct Breakdown: Decodable, Sendable {
        let videosAnalyzed: Int
        let totalCuts: Int
        let hookCutCadenceSec: Double
        let avgCutCadenceSec: Double
        let maxPauseMs: Int
        let styleSummary: String

        enum CodingKeys: String, CodingKey {
            case videosAnalyzed = "videos_analyzed"
            case totalCuts = "total_cuts"
            case hookCutCadenceSec = "hook_cut_cadence_sec"
            case avgCutCadenceSec = "avg_cut_cadence_sec"
            case maxPauseMs = "max_pause_ms"
            case styleSummary = "style_summary"
        }
    }

    let dna: CreatorDNA
    let breakdown: Breakdown
    let cacheHit: Bool?

    enum CodingKeys: String, CodingKey {
        case dna, breakdown
        case cacheHit = "cache_hit"
    }
}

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

    func cloneCreator(tiktokInput: String) async throws -> CloneCreatorResponse {
        try await send(makeRequest(path: "v2/dna/analyze", method: "POST",
                                   body: ["tiktok_input": tiktokInput], timeout: 210))
    }

    func cloneCreator(files: [URL]) async throws -> CloneCreatorResponse {
        guard (1...3).contains(files.count) else { throw CutError.message("Choose 1–3 videos.") }
        let boundary = UUID().uuidString
        var request = try makeRequest(path: "v2/dna/analyze", method: "POST", timeout: 210)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Stream to disk so three large Photos videos never sit in memory together.
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(boundary)
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeMultipart(files, to: body, boundary: boundary)
        return try await send(request, upload: body)
    }

    private static func writeMultipart(_ files: [URL], to body: URL, boundary: String) throws {
        try Data().write(to: body)
        let output = try FileHandle(forWritingTo: body)
        defer { try? output.close() }
        for (index, url) in files.enumerated() {
            let ext = url.pathExtension.lowercased()
            guard ["mov", "mp4"].contains(ext) else {
                throw CutError.message("Choose an MP4 or MOV from Photos.")
            }
            let type = ext == "mov" ? "video/quicktime" : "video/mp4"
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; "
                + "filename=\"reference-\(index).\(ext)\"\r\nContent-Type: \(type)\r\n\r\n"
            try output.write(contentsOf: Data(header.utf8))
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            guard try input.seekToEnd() <= 100 * 1024 * 1024 else {
                throw CutError.message("Choose videos under 100 MB each, or trim them in Photos.")
            }
            try input.seek(toOffset: 0)
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
            }
            try output.write(contentsOf: Data("\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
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

    private func send<Response: Decodable>(_ request: URLRequest, upload: URL? = nil) async throws -> Response {
        let result: (Data, URLResponse)
        do {
            if let upload {
                result = try await session.upload(for: request, fromFile: upload)
            } else {
                result = try await session.data(for: request)
            }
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
