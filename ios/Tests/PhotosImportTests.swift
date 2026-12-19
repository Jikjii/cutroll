import AVFoundation
import XCTest
@testable import CutRoll

final class PhotosImportTests: XCTestCase {
    private func temporary(_ ext: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func narration() throws -> URL {
        let url = temporary("wav")
        let samples = SyntheticAudioFixture.render(durationMs: 1_500, bursts: [
            .init(startMs: 0, endMs: 1_500, amplitude: 0.5)
        ], noise: [])
        try SyntheticAudioFixture.writeWAV(samples, to: url)
        return url
    }

    /// Half-second movies with distinct brightness make order and black fallback
    /// observable in the actual exported frames without requiring Photos access.
    private func movie(gray: UInt8, audio: URL? = nil) async throws -> URL {
        let url = temporary("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 160
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw VideoExporterError.noMediaTracks }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 160, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels)!, Int32(gray), CVPixelBufferGetBytesPerRow(pixels) * 160)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        for i in 0..<5 {
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(i), timescale: 10)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: VideoExporter.time(500))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        guard let audio else { return url }
        let composition = AVMutableComposition()
        let range = VideoExporter.range(0, 500)
        for (source, type) in [(url, AVMediaType.video), (audio, AVMediaType.audio)] {
            let asset = AVURLAsset(url: source)
            let tracks = try await asset.loadTracks(withMediaType: type)
            let lane = try XCTUnwrap(composition.addMutableTrack(withMediaType: type,
                                                                preferredTrackID: kCMPersistentTrackID_Invalid))
            try lane.insertTimeRange(range, of: XCTUnwrap(tracks.first), at: .zero)
        }
        let result = temporary("mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
        try await session.export(to: result, as: .mov)
        return result
    }

    private func checkFrames(_ url: URL, _ samples: [(Int, Int)]) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (ms, expected) in samples {
            let frame = try await generator.image(at: VideoExporter.time(ms)).image
            let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            pixel.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
            let brightness = try XCTUnwrap(pixel.data).load(as: UInt8.self)
            XCTAssertEqual(Int(brightness), expected, accuracy: 40, "frame at \(ms) ms")
        }
    }

    func testSingleAudioAndMixedSelectionUseTalkingHeadInPickerOrder() async throws {
        let silent = try await movie(gray: 220)
        let spoken = try await movie(gray: 90, audio: narration())
        guard case .talkingHead(let single) = try await OneTapDirector.prepareImport([spoken]) else {
            return XCTFail("An audio track should route to retention")
        }
        XCTAssertEqual(single, spoken)
        guard case .talkingHead(let joined) = try await OneTapDirector.prepareImport([silent, spoken, silent]) else {
            return XCTFail("Mixed imports must keep the narration")
        }
        defer { try? FileManager.default.removeItem(at: joined) }
        try await checkFrames(joined, [(200, 220), (700, 90), (1200, 220)])
        let tracks = try await AVURLAsset(url: joined).loadTracks(withMediaType: .audio)
        XCTAssertFalse(tracks.isEmpty)
    }

    func testSilentSelectionPinsInOrderAndRendersIntroAndUncoveredSpeech() async throws {
        let first = try await movie(gray: 90)
        let second = try await movie(gray: 220)
        guard case .voiceover(let pinned) = try await OneTapDirector.prepareImport([second, first]) else {
            return XCTFail("Silent movies must bypass transcription until voiceover is recorded")
        }
        defer { withExtendedLifetime(pinned) {} }
        XCTAssertEqual(pinned.urls, [second, first])
        let clause = EDLClause(id: 1, text: "Hello", startMs: 0, endMs: 1500, priority: 1, role: .body,
                               isRetake: false, visualQuery: nil)
        let beat = EDLBeat(id: 1, clauseId: 1, startMs: 400, endMs: 900, source: .backdrop,
                           layout: .fullscreen, motion: .none, sfx: .none, visualPrompt: "", confidence: 1)
        let plan = DirectResponse(outputFormat: .video, clauses: [clause], beats: [beat],
                                  fulfillmentSummary: FulfillmentSummary(cameraRollCount: 0, aiVideoCount: 0,
                                      stockCount: 0, memeCount: 0, cardCount: 0, estimatedCostUSD: 0))
        let json = """
        {"hook_cut_cadence_sec":0.5,
         "signature_intro":{"type":"rapid_montage","clip_count":6,"clip_duration_ms":450}}
        """
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: Data(json.utf8))
        let url = try await V2ExportPipeline().exportVideo(plan: plan, voiceoverURL: narration(),
                                                          pinnedURLs: pinned.urls, creatorDNA: dna)
        defer { try? FileManager.default.removeItem(at: url) }
        try await checkFrames(url, [(200, 220), (2400, 90), (2900, 220), (3400, 90), (3900, 220)])
    }

    func testPinnedTimelineFillsEditedClockAtHookAndBodyCadence() throws {
        let json = #"{"hook_cut_cadence_sec":1.5,"target_cut_cadence_sec":2.25}"#
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: Data(json.utf8))
        let shots = V2MultiTrackCompositor.pinnedShots(durations: [6_000, 300], bodyMs: 7_800,
                                                        introMs: 2_700, dna: dna)
        XCTAssertEqual(shots.map(\.index), [0, 1, 0, 1, 0])
        XCTAssertEqual(shots.map(\.window.duration), [1500, 1500, 2250, 2250, 300])
        XCTAssertEqual(shots.map(\.window.sourceStart), [0, 0, 1500, 0, 3750])
        XCTAssertEqual(shots.first?.window.start, 2700)
        XCTAssertEqual(shots.last?.window.end, 10500)
        for (left, right) in zip(shots, shots.dropFirst()) {
            XCTAssertEqual(left.window.end, right.window.start)
        }
    }
}
