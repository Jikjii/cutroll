import AVFoundation
import UIKit
import XCTest
import os
@testable import CutRoll

private final class V2MediaProtocol: URLProtocol, @unchecked Sendable {
    static let counts = OSAllocatedUnfairLock(initialState: [String: Int]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let attempt = Self.counts.withLock { counts in
            counts[url.pathExtension, default: 0] += 1
            return counts[url.pathExtension] ?? 0
        }
        let failed = url.pathExtension == "jpg" || (url.pathExtension == "gif" && attempt == 1)
        let response = HTTPURLResponse(url: url, statusCode: failed ? 503 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("media".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class V2CompositorAndCarouselTests: XCTestCase {
    private func fixture() throws -> DirectResponse {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "v2_direct_response.fixture", withExtension: "json"))
        return try JSONDecoder().decode(DirectResponse.self, from: Data(contentsOf: url))
    }

    private func clause(_ id: Int, _ a: Int, _ b: Int, retake: Bool = false) -> EDLClause {
        EDLClause(id: id, text: "Coffee first.", startMs: a, endMs: b, priority: 1, role: .body,
                  isRetake: retake, visualQuery: nil)
    }

    func testWAVsHaveDistinctAudiblePCMAndExpectedDurations() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = V2SfxEngine(directory: directory)
        let silence = await engine.url(for: .none)
        XCTAssertNil(silence)
        let durations: [SfxCue: Int] = [.whoosh: 220, .pop: 90, .riser: 450, .vineBoom: 550,
                                        .cameraShutter: 140, .chime: 380]
        var waves = Set<Data>()
        for cue in SfxCue.allCases where cue != .none {
            let file = await engine.url(for: cue)
            let url = try XCTUnwrap(file)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            XCTAssertEqual(String(decoding: data[8..<16], as: UTF8.self), "WAVEfmt ")
            XCTAssertEqual(String(decoding: data[36..<40], as: UTF8.self), "data")
            XCTAssertEqual(Array(data[20..<24]), [1, 0, 1, 0])
            XCTAssertEqual(Array(data[34..<36]), [16, 0])
            let audio = try AVAudioFile(forReading: url)
            XCTAssertEqual(audio.fileFormat.sampleRate, 44100)
            XCTAssertEqual(audio.fileFormat.channelCount, 1)
            let count = try XCTUnwrap(durations[cue]) * 44100 / 1000
            XCTAssertEqual(audio.length, AVAudioFramePosition(count))
            XCTAssertEqual(data.count, 44 + count * 2)
            XCTAssertTrue(data.dropFirst(44).contains { $0 != 0 })
            XCTAssertEqual(Array(data.suffix(2)), [0, 0])
            waves.insert(data)
            let cached = await engine.url(for: cue)
            XCTAssertEqual(cached, url)
        }
        XCTAssertEqual(waves.count, 6)
        XCTAssertEqual(20 * log10(V2SfxEngine.mixGain), -12, accuracy: 0.01)
    }

    func testCacheSharesConcurrentRequestsRetriesAndReopensFromDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        V2MediaProtocol.counts.withLock { $0.removeAll() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [V2MediaProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let cache = V2MediaCache(directory: directory, session: session)
        let plan = try fixture()
        async let first = cache.prefetch(plan: plan)
        async let second = cache.prefetch(plan: plan)
        let (a, b) = await (first, second)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, 2)
        let mp4 = try XCTUnwrap(a["https://media.example.com/empty-mug.mp4"])
        XCTAssertEqual(mp4.lastPathComponent, "84034ef86c4d801b8891195bc5928d0910769bed0f5d94e335a23bb146bc94e2.mp4")
        XCTAssertEqual(try Data(contentsOf: mp4), Data("media".utf8))
        XCTAssertEqual(a["https://media.example.com/yawn.gif"]?.pathExtension, "gif")
        XCTAssertNil(a["https://media.example.com/empty-mug.jpg"])
        XCTAssertEqual(V2MediaProtocol.counts.withLock { $0 }, ["mp4": 1, "jpg": 2, "gif": 2])
        let reopened = V2MediaCache(directory: directory, session: session)
        let reused = await reopened.prefetch(plan: plan)
        XCTAssertEqual(reused, a)
        XCTAssertEqual(V2MediaProtocol.counts.withLock { $0 }, ["mp4": 1, "jpg": 4, "gif": 2])
    }

    func testSourceClockMapsToKeptAudioAndFillsGaps() throws {
        let plan = try fixture()
        let segments = V2TimelineMath.segments([clause(10, -100, 1450), clause(42, 1450, 1500, retake: true),
                                                clause(11, 1500, 2900), clause(99, 3100, 3200)], durationMs: 2600)
        XCTAssertEqual(segments.map(\.sourceStartMs), [0, 1500])
        XCTAssertEqual(segments.map(\.sourceEndMs), [1450, 2600])
        let windows = V2TimelineMath.windows(plan.beats.reversed(), segments: segments)
        XCTAssertEqual(windows.map(\.start), [0, 1400, 1450])
        XCTAssertEqual(windows.map(\.end), [1400, 1450, 2550])
        XCTAssertEqual(windows.compactMap { $0.beat?.sfx }, [.pop, .chime])
        XCTAssertNil(windows[1].beat)
        XCTAssertEqual(windows.last?.sourceStart, 1500)
    }

    func testWindowGeometryAndMotionAfterRotation() {
        let full = V2TimelineMath.canvas
        XCTAssertEqual(V2TimelineMath.rects(.fullscreen).visual, full)
        let split = V2TimelineMath.rects(.splitScreen)
        XCTAssertEqual(split.visual.height, 960)
        XCTAssertEqual(split.primary.minY, 960)
        XCTAssertEqual(split.visual.union(split.primary), full)
        XCTAssertEqual(V2TimelineMath.rects(.topOverlay).visual.height / full.height, 0.46, accuracy: 0.001)
        let pip = V2TimelineMath.rects(.pipCorner)
        XCTAssertEqual(pip.primary, full)
        XCTAssertTrue(full.contains(pip.visual))
        XCTAssertGreaterThan(pip.visual.minX, full.midX)
        let input = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        for layout in BeatLayout.allCases {
            let rect = V2TimelineMath.rects(layout).visual
            for motion in CameraMotion.allCases {
                let ramp = V2TimelineMath.ramp(size: input.size, preferred: rotation, rect: rect, motion: motion)
                let a = input.applying(ramp.from), b = input.applying(ramp.to)
                XCTAssertTrue(a.insetBy(dx: -0.01, dy: -0.01).contains(rect))
                XCTAssertTrue(b.insetBy(dx: -0.01, dy: -0.01).contains(rect))
                switch motion {
                case .none: XCTAssertEqual(a, b)
                case .panLr: XCTAssertLessThan(a.midX, b.midX)
                case .punchIn: XCTAssertEqual(b.width / a.width, 1.12, accuracy: 0.0001)
                case .slowZoomIn: XCTAssertEqual(b.width / a.width, 1.08, accuracy: 0.0001)
                case .slowZoomOut: XCTAssertEqual(a.width / b.width, 1.08, accuracy: 0.0001)
                }
            }
        }
    }

    func testWideMemesFitWithoutMotionAboveCaptions() {
        let canvas = V2TimelineMath.canvas
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1920, ty: 0)
        let examples: [(CGSize, CGAffineTransform)] = [
            (CGSize(width: 1920, height: 1080), .identity),
            (CGSize(width: 1080, height: 1920), rotation),
            (CGSize(width: 900, height: 900), .identity),
            (CGSize(width: 760, height: 1000), .identity)
        ]
        for (size, orientation) in examples {
            let ramp = V2MultiTrackCompositor.visualRamp(size: size, preferred: orientation, rect: canvas,
                                                         motion: .punchIn, source: .memeClip)
            let input = CGRect(origin: .zero, size: size)
            let frame = input.applying(ramp.from)
            let oriented = input.applying(orientation)
            XCTAssertEqual(ramp.from, ramp.to)
            XCTAssertTrue(ramp.rect.insetBy(dx: -0.01, dy: -0.01).contains(frame))
            XCTAssertEqual(frame.width / frame.height, oriented.width / oriented.height, accuracy: 0.001)
            XCTAssertEqual(frame.midX, canvas.midX, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(frame.minY, -0.01)
            XCTAssertLessThan(frame.maxY, V2OverlayLayerBuilder.captionTop)
            if oriented.width >= oriented.height { XCTAssertEqual(frame.width, canvas.width, accuracy: 0.01) }
        }
        let landscape = CGSize(width: 1920, height: 1080)
        for source in [BeatSource.stockVideo, .cameraRoll, .aiVideo, .memeClip] {
            let preferred = source == .memeClip ? rotation : .identity
            let ramp = V2MultiTrackCompositor.visualRamp(size: landscape, preferred: preferred, rect: canvas,
                                                         motion: .punchIn, source: source)
            XCTAssertEqual(ramp.rect, canvas)
            XCTAssertNotEqual(ramp.from, ramp.to)
        }
    }

    func testEveryOverlayTypeAndPositionUsesEditedTime() throws {
        let art = V2Artwork(nil)
        let image = V2Artwork.renderer(CGSize(width: 16, height: 16)).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        for position in OverlayPosition.allCases {
            let items = OverlayType.allCases.compactMap { type in
                V2OverlayLayerBuilder.overlay(
                    BeatOverlay(type: type, text: "42%", subtext: "More", position: position,
                                startOffsetMs: 175, durationMs: 850),
                    beatStart: 1300, image: image, art: art
                )
            }
            let root = V2OverlayLayerBuilder.layers(items)
            XCTAssertTrue(root.isGeometryFlipped)
            XCTAssertEqual(root.frame, V2TimelineMath.canvas)
            let layers = try XCTUnwrap(root.sublayers)
            XCTAssertEqual(layers.compactMap(\.name), OverlayType.allCases.filter { $0 != .none }.map(\.rawValue))
            for layer in layers {
                XCTAssertNotNil(layer.contents)
                XCTAssertTrue(root.bounds.contains(layer.frame))
                XCTAssertEqual(layer.opacity, 0)
                let show = try XCTUnwrap(layer.animation(forKey: "visibility"))
                let pop = try XCTUnwrap(layer.animation(forKey: "pop"))
                XCTAssertEqual(show.beginTime, AVCoreAnimationBeginTimeAtZero + 1.475, accuracy: 0.0001)
                XCTAssertEqual(show.duration, 0.85, accuracy: 0.0001)
                XCTAssertEqual(pop.beginTime, show.beginTime)
                XCTAssertEqual(pop.duration, 0.16, accuracy: 0.0001)
            }
        }
    }

    func testCleanedCaptionTimingRedistributionAndRawFallback() {
        let segments = V2TimelineMath.segments([clause(1, 500, 1500)], durationMs: 1500)
        let words = [WordToken(id: 1, text: "152nd", startMs: 530, endMs: 800),
                     WordToken(id: 2, text: "video", startMs: 900, endMs: 1400)]
        func caption(_ cleaned: String?) -> [TimedCaptionWord] {
            let beat = EDLBeat(id: 1, clauseId: 1, startMs: 500, endMs: 1500, source: .stockVideo,
                               layout: .fullscreen, motion: .none, sfx: .none, visualPrompt: "Card",
                               confidence: 1, cleanedText: cleaned)
            return V2OverlayLayerBuilder.captionGroups(segments, words: words, beats: [beat]).flatMap { $0.words }
        }
        XCTAssertEqual(caption(nil).map(\.text), ["152nd", "video"])
        XCTAssertEqual(caption("15-second video"), [
            TimedCaptionWord(text: "15-second", startMs: 30, endMs: 300),
            TimedCaptionWord(text: "video", startMs: 400, endMs: 900)
        ])
        let changed = caption("12 views, bro")
        XCTAssertEqual(changed.map(\.text), ["12", "views", "bro"])
        XCTAssertEqual(changed.first?.startMs, 0)
        XCTAssertEqual(changed.last?.endMs, 1000)
        XCTAssertEqual(changed[0].endMs, changed[1].startMs)
    }

    func testCaptionsStopAtCutsAndSkipTextCardsWithOrWithoutCleanedCopy() {
        let segments = V2TimelineMath.segments([clause(1, 500, 1700)], durationMs: 1700)
        let words = [WordToken(id: 1, text: "One,", startMs: 510, endMs: 850),
                     WordToken(id: 2, text: "Card.", startMs: 850, endMs: 1050),
                     WordToken(id: 3, text: "3.14...", startMs: 1050, endMs: 1260),
                     WordToken(id: 4, text: "Why?", startMs: 1270, endMs: 1440),
                     WordToken(id: 5, text: "Yes!", startMs: 1450, endMs: 1690)]
        let sources: [BeatSource] = [.cameraRoll, .textCard, .memeClip, .stockVideo]
        let copy = ["First.", "Card!", "3.14, Why?", "Yes!"]
        for corrected in [false, true] {
            let beats = sources.enumerated().map { i, source in
                EDLBeat(id: i, clauseId: 1, startMs: 500 + i * 300, endMs: 800 + i * 300, source: source,
                        layout: .fullscreen, motion: .none, sfx: .none, visualPrompt: "Test", confidence: 1,
                        cleanedText: corrected ? copy[i] : nil)
            }
            let groups = V2OverlayLayerBuilder.captionGroups(segments, words: words, beats: beats)
            let tokens = groups.flatMap { $0.words }
            XCTAssertEqual(tokens.map(\.text), [corrected ? "First" : "One", "3.14", "Why", "Yes"])
            XCTAssertEqual(tokens.map(\.startMs), [10, 600, 770, 950])
            XCTAssertEqual(tokens.map(\.endMs), [300, 760, 900, 1190])
            for style in CaptionStyle.allCases {
                let items = V2OverlayLayerBuilder.captions(segments, words: words, beats: beats,
                                                          art: V2Artwork(nil, style: style))
                XCTAssertEqual(items.first?.end, 300)
                XCTAssertTrue(items.contains { $0.start == 600 })
                XCTAssertTrue(items.contains { $0.start == 950 })
                XCTAssertTrue(items.allSatisfy {
                    $0.end <= 300 || ($0.start >= 600 && $0.end <= 900) || ($0.start >= 900 && $0.end <= 1200)
                })
            }
        }
    }

    func testCaptionStylesRespectWordTimesAndClauseFallback() throws {
        let segments = V2TimelineMath.segments([clause(10, 500, 1100), clause(11, 1600, 2000)], durationMs: 2000)
        let words = [WordToken(id: 1, text: "Keep.", startMs: 550, endMs: 890),
                     WordToken(id: 2, text: "Skip.", startMs: 1200, endMs: 1400)]
        for style in CaptionStyle.allCases {
            let items = V2OverlayLayerBuilder.captions(segments, words: words, art: V2Artwork(nil, style: style))
            XCTAssertEqual(items.first?.start, 50)
            XCTAssertEqual(items.last?.end, 1000)
            XCTAssertTrue(items.contains { $0.start == 600 })
            if style == .kineticPop {
                XCTAssertEqual(items.first?.end, 390)
                XCTAssertEqual(items.count, 3)
            }
        }
    }

    func testCanonicalCarouselRendersBothPixelSizes() async throws {
        let plan = try fixture()
        for aspect in TargetAspect.allCases {
            let urls = try await V2CarouselExporter.render(plan.carouselSlides, dna: nil, aspect: aspect, files: [:])
            XCTAssertEqual(urls.count, 2)
            for (index, url) in urls.enumerated() {
                defer { try? FileManager.default.removeItem(at: url) }
                XCTAssertEqual(url.lastPathComponent, "slide-0\(index + 1).png")
                let data = try Data(contentsOf: url)
                XCTAssertEqual(Array(data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
                let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
                XCTAssertEqual(image.width, 1080)
                XCTAssertEqual(image.height, aspect == .feed ? 1350 : 1920)
            }
        }
    }

    func testRapidMontageExtendsExportBeforeFirstBeat() async throws {
        let voice = SyntheticAudioFixture.temporaryURL("intro-voice")
        defer { try? FileManager.default.removeItem(at: voice) }
        let samples = SyntheticAudioFixture.render(durationMs: 800, bursts: [
            .init(startMs: 0, endMs: 800, amplitude: 0.4)
        ], noise: [])
        try SyntheticAudioFixture.writeWAV(samples, to: voice)
        let head = try await BlankVideoSource.blackClip(size: CGSize(width: 180, height: 320))
        let beat = EDLBeat(id: 1, clauseId: 1, startMs: 0, endMs: 800, source: .talkingHead,
                           layout: .fullscreen, motion: .none, sfx: .none, visualPrompt: "First", confidence: 1)
        let plan = DirectResponse(outputFormat: .video, clauses: [clause(1, 0, 800)], beats: [beat],
                                  loopCrossfadeMs: 40, fulfillmentSummary: try fixture().fulfillmentSummary)
        let json = """
        {"formats":[{"id":"diary","title":"Diary","vibe_tag":"Soft light"}],
         "signature_intro":{"type":"rapid_montage","title_text":" ","clip_count":6,"clip_duration_ms":450}}
        """
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: Data(json.utf8))
        let url = try await V2ExportPipeline().exportVideo(plan: plan, voiceoverURL: voice, talkingHeadURL: head.url,
                                                           creatorDNA: dna)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 3.5, accuracy: 0.05)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
    }

    func testMixedAudioAndMissingMediaExportPlayablePortraitMP4() async throws {
        let voice = SyntheticAudioFixture.temporaryURL("v2-voice")
        defer { try? FileManager.default.removeItem(at: voice) }
        let samples = SyntheticAudioFixture.render(durationMs: 900, bursts: [
            .init(startMs: 0, endMs: 900, amplitude: 0.4)
        ], noise: [])
        try SyntheticAudioFixture.writeWAV(samples, to: voice)
        let beats = [
            EDLBeat(id: 1, clauseId: 1, startMs: 0, endMs: 300, source: .textCard,
                    layout: .fullscreen, motion: .none, sfx: .vineBoom, visualPrompt: "First", confidence: 1),
            EDLBeat(id: 2, clauseId: 2, startMs: 500, endMs: 800, source: .stockVideo,
                    layout: .splitScreen, motion: .punchIn, sfx: .pop, visualPrompt: "Second", confidence: 1)
        ]
        let plan = DirectResponse(outputFormat: .video, clauses: [clause(1, 0, 300), clause(2, 500, 800)],
                                  beats: beats, loopCrossfadeMs: 40, fulfillmentSummary: try fixture().fulfillmentSummary)
        let progress = OSAllocatedUnfairLock(initialState: [Double]())
        let bridge: any V2ExportBridge = V2ExportPipeline()
        let words = [WordToken(id: 0, text: "First", startMs: 10, endMs: 290),
                     WordToken(id: 1, text: "Second", startMs: 510, endMs: 790)]
        let url = try await bridge.exportVideo(plan: plan, voiceoverURL: voice, talkingHeadURL: nil,
                                               pinnedURLs: [], words: words, creatorDNA: nil) { value in
            progress.withLock { $0.append(value) }
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(video.first)
        let (size, rate, formats) = try await track.load(.naturalSize, .nominalFrameRate, .formatDescriptions)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(audio.count, 1)
        XCTAssertEqual(size, V2TimelineMath.canvas.size)
        XCTAssertEqual(rate, 30, accuracy: 1)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kCMVideoCodecType_H264)
        XCTAssertEqual(duration.seconds, 0.6, accuracy: 0.05)
        let values = progress.withLock { $0 }
        XCTAssertEqual(values.first, 0)
        XCTAssertEqual(values.last, 1)
        XCTAssertEqual(values, values.sorted())
    }
}
