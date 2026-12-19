import CoreGraphics
import Foundation
import ImageIO
import Photos
import XCTest
@testable import CutRoll

// MARK: - URLProtocol stub

final class V2StubURLProtocol: URLProtocol {
    struct Reply {
        var status = 200
        var body = Data()
    }

    struct Captured {
        let request: URLRequest
        let body: Data?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: ((URLRequest, Data?) throws -> Reply)?
    nonisolated(unsafe) private static var _captured: [Captured] = []

    static var handler: ((URLRequest, Data?) throws -> Reply)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); defer { lock.unlock() }; _handler = newValue }
    }

    static var captured: [Captured] {
        lock.lock(); defer { lock.unlock() }
        return _captured
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        _handler = nil
        _captured = []
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [V2StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession hands bodies to protocols as a stream.
        let body = request.httpBody ?? request.httpBodyStream.map(Self.drain)
        Self.lock.lock()
        Self._captured.append(Captured(request: request, body: body))
        Self.lock.unlock()
        do {
            guard let handler = Self.handler, let url = request.url else { throw URLError(.badServerResponse) }
            let reply = try handler(request, body)
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func drain(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private actor V2ConcurrencyGauge {
    private(set) var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}

final class V2IndexerAndClientTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        V2StubURLProtocol.reset()
    }

    override func tearDown() {
        V2StubURLProtocol.reset()
        for directory in temporaryDirectories { try? FileManager.default.removeItem(at: directory) }
        temporaryDirectories = []
        super.tearDown()
    }

    // MARK: Helpers

    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: V2IndexerAndClientTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "v2_\(name).fixture", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("v2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryDirectories.append(url)
        return url
    }

    private func makeClient() -> CutRollV2Client {
        CutRollV2Client(baseURL: URL(string: "https://api.test.example")!, session: V2StubURLProtocol.makeSession())
    }

    private func dna(_ id: String = "creator-17", vibe: String = "Warm handheld", version: Int = 1) -> CreatorDNA {
        CreatorDNA(
            profileId: id, displayName: "Test", avgShotMs: 1500, cutEnergy: .fast, humorStyle: .dryDeadpan,
            memeDensity: 0.2, overlayFrequency: 0.4, captionStyle: .cleanBold, visualVibe: vibe,
            pacingNotes: "Quick", preferredSources: [.cameraRoll, .textCard], avoidTags: ["glitch"],
            version: version
        )
    }

    private func template(_ id: String, format: OutputFormat) -> TemplateBlueprint {
        TemplateBlueprint(
            templateId: id, name: id.capitalized, format: format, category: "test", description: "A template",
            targetAspect: format == .carousel ? .feed : .portrait, hookWindowMs: 1500, defaultBeatMs: 1800,
            recommendedDNATags: ["fast"],
            slots: [TemplateSlotSpec(slotIndex: 0, role: "hook", layout: .fullscreen, minMs: 800, maxMs: 2000,
                                     suggestedOverlay: .headlineCard, suggestedMotion: .punchIn)]
        )
    }

    private func meta(
        _ id: String, durationMs: Int = 6000, createdAt: Double = 0, hasLocation: Bool = false
    ) -> IndexedClipMeta {
        IndexedClipMeta(
            localIdentifier: id, durationMs: durationMs, createdAt: createdAt, aspectRatio: 0.5625,
            keyframeTimesMs: KeyframeSampling.times(durationMs: durationMs), hasLocation: hasLocation
        )
    }

    private func hit(_ id: String, _ score: Float, createdAt: Double = 0, hasLocation: Bool = false) -> ClipSearchHit {
        ClipSearchHit(meta: meta(id, createdAt: createdAt, hasLocation: hasLocation), score: score)
    }

    private func candidate(_ id: String, score: Double = 0.3, hasLocation: Bool = false) -> ShortlistCandidate {
        ShortlistCandidate(
            localIdentifier: id, durationMs: 5000, aspectRatio: 0.5625, keyframeTimesMs: [1000, 2500, 4000],
            hasLocation: hasLocation, createdAt: 1_700_000_000, similarity: Float(score), score: score
        )
    }

    private func solidImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// A photo-like frame: smooth gradients plus deterministic grain.
    private func texturedImage(width: Int, height: Int, seed: UInt32) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state = seed | 1
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                let grain = Int(state >> 29)
                let i = (y * width + x) * 4
                pixels[i] = UInt8(clamping: x * 255 / max(1, width) + grain)
                pixels[i + 1] = UInt8(clamping: y * 255 / max(1, height) + grain)
                pixels[i + 2] = UInt8(clamping: 128 + grain * 3)
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    /// RGB at (x, y) measured from the top-left.
    private func pixel(_ image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
        var buffer = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &buffer, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return (Int(buffer[0]), Int(buffer[1]), Int(buffer[2]))
    }

    // MARK: - CutRollV2Client

    func testDirectPostsEncodedRequestAndDecodesResponse() async throws {
        let request = try JSONDecoder().decode(DirectRequest.self, from: fixture("direct_request"))
        let responseData = try fixture("direct_response")
        V2StubURLProtocol.handler = { _, _ in .init(body: responseData) }

        let response = try await makeClient().direct(request)

        XCTAssertEqual(response, try JSONDecoder().decode(DirectResponse.self, from: responseData))
        let sent = try XCTUnwrap(V2StubURLProtocol.captured.last)
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.url?.absoluteString, "https://api.test.example/v2/direct")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(sent.request.timeoutInterval, 45, accuracy: 0.001)
        let body = try XCTUnwrap(sent.body)
        XCTAssertEqual(try JSONDecoder().decode(DirectRequest.self, from: body), request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNotNil(json["output_format"])
        XCTAssertNotNil(json["creator_dna"])
        XCTAssertNil(json["outputFormat"], "v2 wire keys are snake_case")
    }

    @MainActor
    func testPinnedVoiceoverDirectsOnlyNarrationAndPassesImportsToPreview() async throws {
        let directory = try makeTemporaryDirectory()
        let store = CreatorDNAStore(directory: directory)
        store.updateDefaults { $0.outputFormat = .carousel; $0.templateId = "slides" }
        let voice = directory.appending(path: "voice.m4a")
        let movies = PinnedMovies(["second.mov", "first.mov"].map { directory.appending(path: $0) })
        let words = [WordToken(id: 0, text: "Coffee", startMs: 0, endMs: 650)]
        let response = try fixture("direct_response")
        V2StubURLProtocol.handler = { _, _ in .init(body: response) }
        let director = OneTapDirector(index: VectorIndex(directory: directory, dimension: 4),
                                      encoder: MobileCLIPEncoder(directory: directory), store: store,
                                      client: makeClient(), transcribe: { url in
            XCTAssertEqual(url, voice)
            return words
        })
        let take = try await director.direct(recording: voice, mode: .voiceoverBRoll, pinned: movies)
        let sent = try XCTUnwrap(V2StubURLProtocol.captured.last)
        XCTAssertEqual(sent.request.url?.path, "/v2/direct")
        let request = try JSONDecoder().decode(DirectRequest.self, from: XCTUnwrap(sent.body))
        XCTAssertEqual(request.mode, VideoMode.voiceoverBRoll.rawValue)
        XCTAssertEqual(request.words, words)
        XCTAssertEqual(request.creatorDNA, store.activeDNA)
        XCTAssertEqual(request.outputFormat, .video)
        XCTAssertNil(request.templateId)
        XCTAssertTrue(request.candidates.isEmpty)
        XCTAssertFalse(request.allowAIGeneration)
        XCTAssertEqual(take.voiceoverURL, voice)
        XCTAssertFalse(take.plan.beats.isEmpty)
        XCTAssertTrue(take.plan.beats.allSatisfy {
            $0.source == .cameraRoll && $0.remoteAssetURL == nil && $0.overlay == nil && !take.canSwap($0)
        })
        let bridge = PreviewTestBridge()
        await PreviewRender().render(take, using: bridge, dna: store.activeDNA)
        let rendered = await bridge.pinned
        XCTAssertEqual(rendered, movies.urls)
    }

    func testRequestBuilderAppliesPerEndpointTimeouts() throws {
        let client = makeClient()
        let direct = try client.makeRequest(
            path: "v2/direct", method: "POST", body: DirectRequest(words: [], mode: "voiceover_broll"),
            timeout: CutRollV2Client.directTimeout
        )
        XCTAssertEqual(direct.timeoutInterval, 45)
        XCTAssertEqual(CutRollV2Client.directTimeout, 45)
        let presets = try client.makeRequest(path: "v2/profile/presets", method: "GET")
        XCTAssertEqual(presets.timeoutInterval, CutRollV2Client.defaultTimeout)
        XCTAssertNil(presets.httpBody)
        XCTAssertNil(presets.value(forHTTPHeaderField: "Content-Type"))
    }

    func testFetchTemplatesSendsFormatQueryAndUnwrapsList() async throws {
        let templates = [template("listicle-5", format: .carousel)]
        let payload = try JSONEncoder().encode(TemplatesListResponse(templates: templates))
        V2StubURLProtocol.handler = { _, _ in .init(body: payload) }

        let fetched = try await makeClient().fetchTemplates(format: .carousel)

        XCTAssertEqual(fetched, templates)
        let sent = try XCTUnwrap(V2StubURLProtocol.captured.last?.request)
        XCTAssertEqual(sent.httpMethod, "GET")
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(sent.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/v2/templates")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "format", value: "carousel")])
    }

    func testFetchTemplatesWithoutFormatOmitsQuery() async throws {
        let payload = try JSONEncoder().encode(TemplatesListResponse(templates: []))
        V2StubURLProtocol.handler = { _, _ in .init(body: payload) }

        let fetched = try await makeClient().fetchTemplates(format: nil)

        XCTAssertEqual(fetched, [])
        XCTAssertEqual(V2StubURLProtocol.captured.last?.request.url?.absoluteString, "https://api.test.example/v2/templates")
    }

    func testFetchPresetsDecodesSnakeCaseDNAList() async throws {
        let fixtureDNA = try fixture("creator_dna")
        let payload = Data("[".utf8) + fixtureDNA + Data("]".utf8)
        V2StubURLProtocol.handler = { _, _ in .init(body: payload) }

        let presets = try await makeClient().fetchPresets()

        XCTAssertEqual(presets, [try JSONDecoder().decode(CreatorDNA.self, from: fixtureDNA)])
        XCTAssertEqual(V2StubURLProtocol.captured.last?.request.url?.path, "/v2/profile/presets")
    }

    func testAnalyzeAndFeedbackPostToProfileRoutes() async throws {
        let learned = dna(version: 2)
        V2StubURLProtocol.handler = { request, _ in
            switch request.url?.path ?? "" {
            case "/v2/profile/analyze":
                return .init(body: try JSONEncoder().encode(AnalyzeProfileResponse(dna: learned)))
            case "/v2/profile/feedback":
                return .init(body: try JSONEncoder().encode(
                    ProfileFeedbackResponse(dna: learned, appliedDeltaSummary: "Reduce overlays to 32%.")
                ))
            default:
                return .init(status: 404, body: Data(#"{"detail":"Not Found"}"#.utf8))
            }
        }
        let client = makeClient()

        let analyzed = try await client.analyzeProfile(AnalyzeProfileRequest(
            profileId: "creator-17", displayName: "Test", referenceFramesJPEGBase64: ["AAAA"],
            referenceTranscripts: ["hello"], styleNotes: "no memes"
        ))
        let feedback = try await client.sendFeedback(ProfileFeedbackRequest(
            profileId: "creator-17", eventType: .deletedOverlay, beatId: 3, source: .cameraRoll,
            overlayType: .memePopup, currentDNA: analyzed.dna
        ))

        XCTAssertEqual(analyzed.dna, learned)
        XCTAssertEqual(feedback.appliedDeltaSummary, "Reduce overlays to 32%.")
        let calls = V2StubURLProtocol.captured
        XCTAssertEqual(calls.map { $0.request.url?.path }, ["/v2/profile/analyze", "/v2/profile/feedback"])
        XCTAssertEqual(calls.map(\.request.httpMethod), ["POST", "POST"])
        let analyzeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(calls[0].body)) as? [String: Any])
        XCTAssertEqual(analyzeJSON["reference_frames_jpeg_base64"] as? [String], ["AAAA"])
        XCTAssertEqual(analyzeJSON["style_notes"] as? String, "no memes")
        let feedbackJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(calls[1].body)) as? [String: Any])
        XCTAssertEqual(feedbackJSON["event_type"] as? String, "deleted_overlay")
        XCTAssertEqual(feedbackJSON["overlay_type"] as? String, "meme_popup")
        XCTAssertEqual(feedbackJSON["beat_id"] as? Int, 3)
        let snapshot = try XCTUnwrap(feedbackJSON["current_dna"] as? [String: Any])
        XCTAssertEqual(snapshot["profile_id"] as? String, learned.profileId)
        XCTAssertEqual(snapshot["version"] as? Int, learned.version)
    }

    func testHTTPErrorSurfacesFastAPIDetail() async throws {
        V2StubURLProtocol.handler = { _, _ in .init(status: 422, body: Data(#"{"detail":[{"msg":"field required"}]}"#.utf8)) }
        do {
            _ = try await makeClient().fetchPresets()
            XCTFail("Expected an HTTP error")
        } catch let error as CutRollV2Client.ClientError {
            XCTAssertEqual(error, .http(status: 422, detail: "field required"))
        }

        V2StubURLProtocol.handler = { _, _ in .init(body: Data("not json".utf8)) }
        do {
            _ = try await makeClient().fetchPresets()
            XCTFail("Expected a decoding error")
        } catch CutRollV2Client.ClientError.decoding {
            // expected
        }
    }

    // MARK: - CreatorDNAStore

    @MainActor
    func testShopStyleSurvivesFirstLaunchAndMigratesEmptyProfile() throws {
        let directory = try makeTemporaryDirectory()
        let store = CreatorDNAStore(directory: directory)
        let initial = try XCTUnwrap(store.activeDNA)
        XCTAssertEqual(initial.profileId, store.profileId)
        XCTAssertEqual(initial.displayName, "TikTok Shop / UGC")
        XCTAssertEqual(initial.avgShotMs, 2200)
        XCTAssertEqual(initial.humorStyle, .founderDirect)
        XCTAssertEqual(initial.overlayFrequency, 0.2)
        let file = directory.appendingPathComponent(CreatorDNAStore.fileName)
        var legacy = try JSONDecoder().decode(CreatorDNAStore.Snapshot.self, from: Data(contentsOf: file))
        legacy.activeDNA = nil
        try JSONEncoder().encode(legacy).write(to: file)
        XCTAssertEqual(CreatorDNAStore(directory: directory).activeDNA, initial)
    }

    @MainActor
    func testStorePersistsDNATemplatesAndDefaultsAcrossLaunches() throws {
        let directory = try makeTemporaryDirectory()
        let store = CreatorDNAStore(directory: directory)
        let profileId = store.profileId
        XCTAssertTrue(profileId.hasPrefix("creator-"))
        XCTAssertEqual(store.activeDNA, CreatorDNA.shopUGC.reassigned(to: store.profileId))
        XCTAssertEqual(store.defaults, OneTapDefaults())

        store.setActiveDNA(dna(profileId, version: 3))
        store.cacheTemplates([template("quick-reveal", format: .video), template("listicle-5", format: .carousel)])
        store.cachePresets([dna("founder_vlog")])
        store.updateDefaults {
            $0.outputFormat = .carousel
            $0.mode = .talkingHeadBRoll
            $0.templateId = "listicle-5"
        }

        let reloaded = CreatorDNAStore(directory: directory)
        XCTAssertEqual(reloaded.profileId, profileId)
        XCTAssertEqual(reloaded.activeDNA, dna(profileId, version: 3))
        XCTAssertEqual(reloaded.templates.map(\.templateId), ["quick-reveal", "listicle-5"])
        XCTAssertEqual(reloaded.templates(for: .carousel).map(\.templateId), ["listicle-5"])
        XCTAssertEqual(reloaded.presets.map(\.profileId), ["founder_vlog"])
        XCTAssertEqual(reloaded.defaults, OneTapDefaults(outputFormat: .carousel, templateId: "listicle-5",
                                                         mode: .talkingHeadBRoll))
        XCTAssertEqual(reloaded.selectedTemplate?.templateId, "listicle-5")
        XCTAssertFalse(reloaded.templatesAreStale())
        XCTAssertNil(reloaded.lastError)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(CreatorDNAStore.fileName).path
        ))
    }

    @MainActor
    func testPresetIsRekeyedAndStaleOrForeignServerUpdatesAreIgnored() throws {
        let store = CreatorDNAStore(directory: try makeTemporaryDirectory())
        store.setActiveDNA(dna("luxury_minimal", vibe: "Soft shadows", version: 2))
        XCTAssertEqual(store.activeDNA?.profileId, store.profileId, "Presets learn under the install's own profile")
        XCTAssertEqual(store.activeDNA?.visualVibe, "Soft shadows")

        XCTAssertTrue(store.applyServerUpdate(dna(store.profileId, vibe: "Soft shadows", version: 3)))
        XCTAssertEqual(store.activeDNA?.version, 3)
        XCTAssertFalse(store.applyServerUpdate(dna(store.profileId, vibe: "Soft shadows", version: 1)), "stale")
        XCTAssertFalse(store.applyServerUpdate(dna("someone-else", vibe: "Soft shadows", version: 9)), "foreign")
        XCTAssertTrue(store.applyServerUpdate(dna(store.profileId, vibe: "Updated style", version: 4)))
        XCTAssertEqual(store.activeDNA?.version, 4)
    }

    @MainActor
    func testPresetSwitchPersistsAndReplacesOlderServerStyleOnce() async throws {
        let directory = try makeTemporaryDirectory()
        let store = CreatorDNAStore(directory: directory)
        store.setActiveDNA(dna(store.profileId, version: 7))
        store.selectPreset(dna("luxury_minimal", vibe: "Soft shadows"))
        let restored = CreatorDNAStore(directory: directory)
        let saved = dna(store.profileId, vibe: "Soft shadows", version: 8)
        V2StubURLProtocol.handler = { _, _ in .init(body: try JSONEncoder().encode(saved)) }
        let client = makeClient()
        try await restored.syncPreset(using: client)
        try await restored.syncPreset(using: client)
        XCTAssertEqual(restored.activeDNA, saved)
        XCTAssertEqual(V2StubURLProtocol.captured.count, 1)
        let call = try XCTUnwrap(V2StubURLProtocol.captured.first)
        XCTAssertEqual(call.request.httpMethod, "PUT")
        XCTAssertEqual(call.request.url?.path, "/v2/profile/\(store.profileId)")
        let sent = try JSONDecoder().decode(CreatorDNA.self, from: XCTUnwrap(call.body))
        XCTAssertEqual(sent, store.activeDNA)
    }

    @MainActor
    func testFeedbackSendsRekeyedDNAAndAppliesLearnedVersion() async throws {
        let store = CreatorDNAStore(directory: try makeTemporaryDirectory())
        store.setActiveDNA(dna("luxury_minimal", vibe: "Soft shadows"))
        let selected = try XCTUnwrap(store.activeDNA)
        let learned = dna(store.profileId, vibe: "Soft shadows", version: 2)
        V2StubURLProtocol.handler = { _, _ in
            .init(body: try JSONEncoder().encode(ProfileFeedbackResponse(dna: learned, appliedDeltaSummary: "Saved")))
        }
        try await store.sendFeedback(.exported, using: makeClient())
        let call = try XCTUnwrap(V2StubURLProtocol.captured.first)
        let request = try JSONDecoder().decode(ProfileFeedbackRequest.self, from: XCTUnwrap(call.body))
        XCTAssertEqual(request.currentDNA, selected)
        XCTAssertEqual(request.profileId, store.profileId)
        XCTAssertEqual(store.activeDNA, learned)
    }

    @MainActor
    func testTemplateCacheMergesFormatsAndDropsMissingSelection() throws {
        let store = CreatorDNAStore(directory: try makeTemporaryDirectory())
        store.cacheTemplates([template("quick-reveal", format: .video), template("listicle-5", format: .carousel)])
        store.updateDefaults { $0.templateId = "quick-reveal" }

        store.cacheTemplates([template("talking-hook", format: .video)])

        XCTAssertEqual(Set(store.templates.map(\.templateId)), ["listicle-5", "talking-hook"])
        XCTAssertNil(store.defaults.templateId, "A template that no longer exists falls back to Auto")
        XCTAssertTrue(store.templatesAreStale(now: Date().addingTimeInterval(7 * 60 * 60)))
    }

    @MainActor
    func testCorruptStoreFileStartsFresh() throws {
        let directory = try makeTemporaryDirectory()
        try Data("{ not json".utf8).write(to: directory.appendingPathComponent(CreatorDNAStore.fileName))
        let store = CreatorDNAStore(directory: directory)
        XCTAssertEqual(store.activeDNA, CreatorDNA.shopUGC.reassigned(to: store.profileId))
        XCTAssertEqual(store.defaults, OneTapDefaults())
        XCTAssertEqual(CreatorDNAStore(directory: directory).profileId, store.profileId)
    }

    func testReferenceFaceIsStoredAs256SquareJPEG() throws {
        let manager = ReferenceFaceManager(directory: try makeTemporaryDirectory())
        XCTAssertNil(manager.loadBase64())
        try manager.save(image: texturedImage(width: 640, height: 480, seed: 7))

        let base64 = try XCTUnwrap(manager.loadBase64())
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8])
        let image = try XCTUnwrap(FrameImaging.decode(data))
        XCTAssertEqual(image.width, 256)
        XCTAssertEqual(image.height, 256)

        let crop = ReferenceFaceManager.squareCrop(
            around: CGRect(x: 580, y: 20, width: 100, height: 120), in: CGSize(width: 640, height: 480)
        )
        XCTAssertEqual(crop.width, crop.height)
        XCTAssertLessThanOrEqual(crop.maxX, 640)
        XCTAssertGreaterThanOrEqual(crop.minY, 0)
        manager.clear()
        XCTAssertFalse(manager.hasReference)
    }

    // MARK: - ContactStripPacker

    func testStitchLaysThreeAspectFilledPanelsInto540x320() throws {
        let frames = [
            solidImage(width: 1920, height: 1080, red: 1, green: 0, blue: 0),
            solidImage(width: 1080, height: 1920, red: 0, green: 1, blue: 0),
            solidImage(width: 500, height: 500, red: 0, green: 0, blue: 1)
        ]

        let strip = try XCTUnwrap(ContactStripPacker.stitch(frames))

        XCTAssertEqual(strip.width, 540)
        XCTAssertEqual(strip.height, 320)
        XCTAssertEqual(ContactStripPacker.stripSize, CGSize(width: 540, height: 320))
        // Color management may shift pure primaries slightly (e.g. red -> 255,38,0),
        // so assert which channel dominates each panel rather than exact values.
        func dominant(_ color: (r: Int, g: Int, b: Int)) -> Int {
            let channels = [color.r, color.g, color.b]
            let top = channels.max() ?? 0
            let rest = channels.sorted(by: >).dropFirst().first ?? 0
            return top >= 200 && top - rest >= 120 ? channels.firstIndex(of: top) ?? -1 : -1
        }
        for (x, channel) in [(90, 0), (270, 1), (450, 2)] {
            for y in [2, 160, 317] {
                XCTAssertEqual(dominant(pixel(strip, x: x, y: y)), channel, "panel at x=\(x), y=\(y)")
            }
        }
        // Panel seams: no bleed from neighbors (aspect fill is clipped per panel).
        XCTAssertEqual(dominant(pixel(strip, x: 178, y: 160)), 0)
        XCTAssertEqual(dominant(pixel(strip, x: 182, y: 160)), 1)

        let short = try XCTUnwrap(ContactStripPacker.stitch(Array(frames.prefix(1))))
        XCTAssertEqual(short.width, 540)
        let empty = pixel(short, x: 450, y: 160)
        XCTAssertLessThan(max(empty.r, empty.g, empty.b), 12, "missing panels stay black")
    }

    func testPackProducesCompactBase64JPEGStripsInInputOrder() async throws {
        let frames = (0..<3).map { texturedImage(width: 960, height: 540, seed: UInt32($0 + 1)) }
        let packer = ContactStripPacker(frameSource: { _, _ in frames })
        let inputs = [candidate("a", score: 0.41, hasLocation: true), candidate("b", score: 0.33), candidate("c", score: 0.29)]

        let packed = await packer.pack(inputs)

        XCTAssertEqual(packed.map(\.localIdentifier), ["a", "b", "c"])
        let first = try XCTUnwrap(packed.first)
        XCTAssertEqual(first.clipScore, 0.41, accuracy: 1e-9)
        XCTAssertTrue(first.hasLocation)
        XCTAssertEqual(first.keyframeTimesMs, [1000, 2500, 4000])
        XCTAssertEqual(first.durationMs, 5000)
        XCTAssertEqual(first.aspectRatio, 0.5625, accuracy: 1e-9)
        for input in packed {
            let jpeg = try XCTUnwrap(Data(base64Encoded: input.stripJPEGBase64))
            XCTAssertEqual(Array(jpeg.prefix(3)), [0xFF, 0xD8, 0xFF], "JPEG SOI marker")
            XCTAssertLessThan(jpeg.count, 60_000, "strip should stay compact (~15–25 KB on real footage)")
            let decoded = try XCTUnwrap(FrameImaging.decode(jpeg))
            XCTAssertEqual(decoded.width, 540)
            XCTAssertEqual(decoded.height, 320)
        }

        // 0.55 is a real compression setting, not a passthrough.
        let strip = try XCTUnwrap(ContactStripPacker.stitch(frames))
        let atPackerQuality = try XCTUnwrap(FrameImaging.jpegData(strip, quality: ContactStripPacker.jpegQuality))
        let nearLossless = try XCTUnwrap(FrameImaging.jpegData(strip, quality: 0.95))
        XCTAssertEqual(ContactStripPacker.jpegQuality, 0.55)
        XCTAssertLessThan(atPackerQuality.count, nearLossless.count)
    }

    func testPackRecomputesMissingKeyframesAndCapsAtTwenty() async throws {
        let frame = solidImage(width: 64, height: 64, red: 0.5, green: 0.5, blue: 0.5)
        let packer = ContactStripPacker(frameSource: { _, _ in [frame] })
        let legacy = ShortlistCandidate(
            localIdentifier: "legacy", durationMs: 10_000, aspectRatio: 1, keyframeTimesMs: [5000],
            hasLocation: false, createdAt: 0, similarity: 0.2, score: 0.2
        )
        let many = [legacy] + (0..<30).map { candidate("clip-\($0)") }

        let packed = await packer.pack(many)

        XCTAssertEqual(packed.count, 20)
        XCTAssertEqual(packed.first?.keyframeTimesMs, [2000, 5000, 8000])
    }

    func testPackRunsBoundedConcurrentTasksAndDropsUndecodableClips() async throws {
        let gauge = V2ConcurrencyGauge()
        let frame = solidImage(width: 32, height: 32, red: 1, green: 1, blue: 1)
        let packer = ContactStripPacker(maxConcurrent: 4, frameSource: { candidate, _ in
            await gauge.enter()
            try? await Task.sleep(for: .milliseconds(40))
            await gauge.leave()
            return candidate.localIdentifier == "clip-3" ? [] : [frame]
        })

        let packed = await packer.pack((0..<12).map { candidate("clip-\($0)") })

        let peak = await gauge.peak
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertGreaterThan(peak, 1, "clips should be decoded concurrently")
        XCTAssertEqual(packed.count, 11)
        XCTAssertFalse(packed.contains { $0.localIdentifier == "clip-3" })
        XCTAssertEqual(packed.map(\.localIdentifier), (0..<12).filter { $0 != 3 }.map { "clip-\($0)" })
    }

    // MARK: - Shortlist ranking

    func testShortlistDeduplicatesAndKeepsEachClipsBestScore() {
        let ranked = BRollMatcher.rankShortlist([
            [hit("a", 0.30), hit("b", 0.25), hit("c", 0.20)],
            [hit("b", 0.35), hit("a", 0.10), hit("d", 0.15)]
        ], maxCandidates: 20)

        XCTAssertEqual(ranked.map(\.localIdentifier), ["b", "a", "c", "d"])
        XCTAssertEqual(Set(ranked.map(\.localIdentifier)).count, ranked.count)
        XCTAssertEqual(ranked.first?.similarity ?? 0, 0.35, accuracy: 1e-6)
        XCTAssertEqual(ranked.first?.keyframeTimesMs, [1200, 3000, 4800])
    }

    func testLocationBoostWinsTiesButNotClearMisses() {
        let ranked = BRollMatcher.rankShortlist([[
            hit("screen-grab", 0.300),
            hit("filmed", 0.295, hasLocation: true),
            hit("best", 0.400)
        ]])

        XCTAssertEqual(ranked.map(\.localIdentifier), ["best", "filmed", "screen-grab"])
        let filmed = ranked[1]
        XCTAssertEqual(filmed.score, Double(Float(0.295)) + BRollMatcher.locationBoost, accuracy: 1e-9)
        XCTAssertTrue(filmed.hasLocation)
    }

    func testShortlistKeepsEveryQuerysBestClipWhenCapped() {
        let ranked = BRollMatcher.rankShortlist([
            [hit("a", 0.90), hit("b", 0.85), hit("c", 0.80)],
            [hit("d", 0.30)]
        ], maxCandidates: 2)

        XCTAssertEqual(ranked.map(\.localIdentifier), ["a", "d"])
        XCTAssertTrue(BRollMatcher.rankShortlist([[hit("a", 0.9)]], maxCandidates: 0).isEmpty)
    }

    func testShortlistTieBreaksByNewestThenIdentifier() {
        let ranked = BRollMatcher.rankShortlist([[
            hit("old", 0.3, createdAt: 100), hit("new", 0.3, createdAt: 200),
            hit("z", 0.2), hit("y", 0.2)
        ]])
        XCTAssertEqual(ranked.map(\.localIdentifier), ["new", "old", "y", "z"])
    }

    func testShortlistQueriesSplitSentencesAndLongRuns() {
        let transcript = "I woke up at five. Then I made coffee! " +
            Array(repeating: "and", count: 25).joined(separator: " ") + " ok"
        let queries = BRollMatcher.shortlistQueries(from: transcript)
        XCTAssertEqual(queries.first, "I woke up at five")
        XCTAssertEqual(queries[1], "Then I made coffee")
        XCTAssertTrue(queries.allSatisfy { $0.split(separator: " ").count <= 12 })

        let long = (0..<40).map { "Sentence number \($0)." }.joined(separator: " ")
        let sampled = BRollMatcher.shortlistQueries(from: long, maxQueries: 8)
        XCTAssertEqual(sampled.count, 8)
        XCTAssertEqual(sampled.first, "Sentence number 0")
        XCTAssertEqual(sampled.last, "Sentence number 35")
        XCTAssertTrue(BRollMatcher.shortlistQueries(from: "  ").isEmpty)
    }

    func testVectorIndexSearchFeedsShortlistRanking() async throws {
        let index = VectorIndex(directory: try makeTemporaryDirectory(), dimension: 4)
        await index.append(meta: meta("beach", hasLocation: true), embedding: [1, 0, 0, 0])
        await index.append(meta: meta("city"), embedding: [0.8, 0.6, 0, 0])
        await index.append(meta: meta("tiny", durationMs: 600), embedding: [1, 0, 0, 0])
        await index.append(meta: meta("dog"), embedding: [0, 0, 1, 0])

        let first = await index.search(query: [1, 0, 0, 0], topK: 20, minDurationMs: BRollMatcher.shortlistMinDurationMs)
        let second = await index.search(query: [0, 0.2, 1, 0], topK: 20, minDurationMs: BRollMatcher.shortlistMinDurationMs)
        let ranked = BRollMatcher.rankShortlist([first, second], maxCandidates: 3)

        XCTAssertFalse(ranked.contains { $0.localIdentifier == "tiny" }, "sub-second clips never qualify")
        XCTAssertEqual(ranked.map(\.localIdentifier), ["beach", "dog", "city"])
        XCTAssertEqual(ranked.first?.similarity ?? 0, 1, accuracy: 1e-5)
    }

    // MARK: - 3-keyframe indexer & VectorIndex migration

    func testKeyframeTimesAndAveragedEmbedding() throws {
        XCTAssertEqual(KeyframeSampling.times(durationMs: 10_000), [2000, 5000, 8000])
        XCTAssertEqual(KeyframeSampling.times(durationMs: 1001), [200, 501, 801])

        let averaged = try XCTUnwrap(KeyframeSampling.averagedEmbedding(
            [[2, 0, 0], [0, 5, 0], [0, 0, .nan], [1, 1]], dimension: 3
        ))
        XCTAssertEqual(averaged[0], Float(1 / 2.0.squareRoot()), accuracy: 1e-6)
        XCTAssertEqual(averaged[1], Float(1 / 2.0.squareRoot()), accuracy: 1e-6)
        XCTAssertEqual(averaged[2], 0, accuracy: 1e-6)
        let norm = averaged.reduce(0) { $0 + $1 * $1 }.squareRoot()
        XCTAssertEqual(norm, 1, accuracy: 1e-5)
        XCTAssertNil(KeyframeSampling.averagedEmbedding([], dimension: 3))
    }

    func testLocalVideoOptionsAndSocialFilenameFilters() {
        for options in [KeyframeSampling.localOptions(.fastFormat), KeyframeSampling.localOptions(.mediumQualityFormat)] {
            XCTAssertEqual(options.version, .current)
            XCTAssertFalse(options.isNetworkAccessAllowed)
        }
        XCTAssertEqual(CameraRollIndexer.scanLimit, 150)
        for name in ["TikTok", "rPReplay", "ScreenRecording", "SCREEN_RECORDING", "snaptik", "ssstik",
                     "SaveInsta", "ReelsDownloader", "Twitter", "YouTube"] {
            XCTAssertTrue(CameraRollIndexer.isUndeniableJunk(durationSeconds: 6,
                                                             originalFilename: "copy_\(name)_123.MP4"), name)
        }
    }

    func testScanSearchAndCheckpointsBeforeCompletion() async throws {
        let directory = try makeTemporaryDirectory()
        let index = VectorIndex(directory: directory, dimension: 2)
        try await index.beginScan()
        for i in 1...31 {
            let meta = IndexedClipMeta(localIdentifier: "clip-\(i)", durationMs: 3000, createdAt: 0,
                                       aspectRatio: 1, keyframeTimesMs: [600, 1500, 2400], hasLocation: false)
            try await index.appendScanned(meta: meta, embedding: [1, 0])
            if [1, 14, 15, 29, 30, 31].contains(i) {
                let hits = await index.search(query: [1, 0], topK: 50)
                XCTAssertEqual(hits.count, i)
                let snapshot = VectorIndex(directory: directory, dimension: 2)
                try await snapshot.load()
                let saved = await snapshot.count
                XCTAssertEqual(saved, i / 15 * 15)
            }
        }
        try await index.flushScan()
        let snapshot = VectorIndex(directory: directory, dimension: 2)
        try await snapshot.load()
        let saved = await snapshot.count
        XCTAssertEqual(saved, 31)
    }

    func testOnlyUndeniableJunkIsSkipped() {
        XCTAssertTrue(CameraRollIndexer.isUndeniableJunk(durationSeconds: 0.6, originalFilename: "IMG_0001.MOV"))
        XCTAssertTrue(CameraRollIndexer.isUndeniableJunk(durationSeconds: 30, originalFilename: "RPReplay_Final1712.MP4"))
        XCTAssertTrue(CameraRollIndexer.isUndeniableJunk(durationSeconds: .nan, originalFilename: nil))
        // Missing metadata and ordinary exports are admitted.
        XCTAssertFalse(CameraRollIndexer.isUndeniableJunk(durationSeconds: 1.0, originalFilename: "IMG_0001.MOV"))
        XCTAssertFalse(CameraRollIndexer.isUndeniableJunk(durationSeconds: 12, originalFilename: nil))
        XCTAssertFalse(CameraRollIndexer.isUndeniableJunk(durationSeconds: 12, originalFilename: "trimmed-export.mp4"))
    }

    func testV1CacheReloadsAndIsUpgradedInPlace() async throws {
        let directory = try makeTemporaryDirectory()
        let v1Meta = #"""
        [{"localIdentifier":"clip-a","durationMs":5000,"createdAt":1700000000,"aspectRatio":0.5625,"keyframeTimeMs":2500,"cameraVerified":true},
         {"localIdentifier":"clip-b","durationMs":8000,"createdAt":1700000100,"aspectRatio":1.7778,"keyframeTimeMs":4000}]
        """#
        try Data(v1Meta.utf8).write(to: directory.appendingPathComponent("clip_meta.json"))
        let v1Vectors: [Float] = [1, 0, 0, 0, 0, 1, 0, 0]
        try v1Vectors.withUnsafeBufferPointer { Data(buffer: $0) }
            .write(to: directory.appendingPathComponent("clip_vectors.bin"))

        let index = VectorIndex(directory: directory, dimension: 4)
        try await index.beginScan()
        let count = await index.count
        let legacy = await index.legacyCount
        XCTAssertEqual(count, 2)
        XCTAssertEqual(legacy, 2)
        let statusA = await index.checkCache("clip-a")
        let statusNew = await index.checkCache("clip-new")
        XCTAssertEqual(statusA, .needsUpgrade)
        XCTAssertEqual(statusNew, .missing)

        let upgraded = IndexedClipMeta(
            localIdentifier: "clip-a", durationMs: 5000, createdAt: 1_700_000_000, aspectRatio: 0.5625,
            keyframeTimesMs: [1000, 2500, 4000], hasLocation: true
        )
        await index.append(meta: upgraded, embedding: [0, 0, 3, 0])
        try await index.save()

        let reloaded = VectorIndex(directory: directory, dimension: 4)
        try await reloaded.load()
        let reloadedCount = await reloaded.count
        let reloadedLegacy = await reloaded.legacyCount
        let status = await reloaded.checkCache("clip-a")
        let stored = await reloaded.meta(for: "clip-a")
        XCTAssertEqual(reloadedCount, 2, "upgrade replaces in place instead of duplicating")
        XCTAssertEqual(reloadedLegacy, 1)
        XCTAssertEqual(status, .admitted)
        XCTAssertEqual(stored?.keyframeTimesMs, [1000, 2500, 4000])
        XCTAssertEqual(stored?.keyframeTimeMs, 2500)
        XCTAssertEqual(stored?.hasLocation, true)
        let hits = await reloaded.search(query: [0, 0, 1, 0], topK: 1, minDurationMs: 0)
        XCTAssertEqual(hits.first?.meta.localIdentifier, "clip-a")
        XCTAssertEqual(hits.first?.score ?? 0, 1, accuracy: 1e-5)
    }

    func testUnreadableCacheIsDiscardedInsteadOfBlockingIndexing() async throws {
        let directory = try makeTemporaryDirectory()
        try Data("garbage".utf8).write(to: directory.appendingPathComponent("clip_meta.json"))
        try Data([1, 2, 3]).write(to: directory.appendingPathComponent("clip_vectors.bin"))

        let index = VectorIndex(directory: directory, dimension: 4)
        try await index.beginScan()

        let count = await index.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("clip_meta.json").path))
    }

    // MARK: - Preview edits (silent taste loop)

    @MainActor
    func testPreviewCachesMovieUntilEditAndReleasesOldRender() async throws {
        let plan = try JSONDecoder().decode(DirectResponse.self, from: fixture("direct_response"))
        let take = DirectedTake(plan: plan, mode: .voiceoverBRoll, words: [],
                                recordingURL: URL(fileURLWithPath: "/tmp/voice.m4a"), candidates: [])
        let render = PreviewRender()
        let bridge = PreviewTestBridge()
        await render.render(take, using: bridge, dna: .founderVlog)
        let first = try XCTUnwrap(render.cached(for: take)?.url)
        XCTAssertEqual(render.progress, 1)
        await render.render(take, using: bridge, dna: .founderVlog)
        XCTAssertEqual(render.cached(for: take)?.url, first)
        XCTAssertNotNil(take.removeOverlay(beatId: 1))
        XCTAssertNil(render.cached(for: take))
        await render.render(take, using: bridge, dna: .founderVlog)
        let next = try XCTUnwrap(render.cached(for: take)?.url)
        XCTAssertNotEqual(next, first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(take.transcript(for: take.plan.beats[0]), "Coffee first.")
        let calls = await bridge.calls
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testPreviewSwapRemoveOverlayAndRejectMeme() throws {
        let plan = try JSONDecoder().decode(DirectResponse.self, from: fixture("direct_response"))
        let clips = ["coffee-01/L0/001", "mug-02", "kitchen-03"].map { id in
            CandidateClipInput(localIdentifier: id, durationMs: 6000, aspectRatio: 0.5625, clipScore: 0.3,
                               stripJPEGBase64: "", keyframeTimesMs: [1200, 3000, 4800], hasLocation: true,
                               createdAt: 0)
        }
        let take = DirectedTake(plan: plan, mode: .voiceoverBRoll, words: [],
                                recordingURL: URL(fileURLWithPath: "/tmp/voice.m4a"), candidates: clips)
        XCTAssertEqual(take.voiceoverURL?.lastPathComponent, "voice.m4a")
        XCTAssertNil(take.talkingHeadURL)

        // Beat 1 shows a meme popup over camera roll.
        XCTAssertTrue(take.hasMeme(plan.beats[0]))
        let rejected = try XCTUnwrap(take.rejectMeme(beatId: 1))
        XCTAssertEqual(rejected.overlay?.memeId, "yawn-12", "feedback gets the original meme")
        XCTAssertNil(take.plan.beats[0].overlay)
        XCTAssertEqual(take.plan.beats[0].source, .cameraRoll)

        // Swapping the stock beat pulls the next unused shortlisted clip.
        let swapped = try XCTUnwrap(take.swap(beatId: 2))
        XCTAssertEqual(swapped.source, .stockVideo)
        let beat = take.plan.beats[1]
        XCTAssertEqual(beat.source, .cameraRoll)
        XCTAssertEqual(beat.assetLocalIdentifier, "mug-02")
        XCTAssertEqual(beat.cleanedText, "Always.")
        XCTAssertNil(beat.remoteAssetURL)
        XCTAssertEqual(beat.clipStartMs, 3000 - 700)
        XCTAssertEqual(take.plan.fulfillmentSummary.cameraRollCount, 2)
        XCTAssertEqual(take.plan.fulfillmentSummary.stockCount, 0)

        XCTAssertNil(take.removeOverlay(beatId: 2), "no overlay to remove")
        XCTAssertNil(take.swap(beatId: 99))
        XCTAssertEqual(take.revision, 2)
    }
}

private actor PreviewTestBridge: V2ExportBridge {
    private(set) var calls = 0
    private(set) var pinned: [URL] = []
    func exportVideo(plan: DirectResponse, voiceoverURL: URL?, talkingHeadURL: URL?, pinnedURLs: [URL], words: [WordToken],
                     creatorDNA: CreatorDNA?, progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        calls += 1
        pinned = pinnedURLs
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("render".utf8).write(to: url)
        progress?(1)
        return url
    }

    func exportCarousel(plan: DirectResponse, creatorDNA: CreatorDNA?, targetAspect: TargetAspect,
                        progress: (@Sendable (Double) -> Void)?) async throws -> [URL] {
        throw V2ExportBridgeError.nothingToExport
    }
}
