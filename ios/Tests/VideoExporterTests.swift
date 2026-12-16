import AVFoundation
import QuartzCore
import XCTest
@testable import CutRoll

final class VideoExporterTests: XCTestCase {
    private let render = VideoExporter.renderSize

    private func clause(_ id: Int, _ startMs: Int, _ endMs: Int, text: String = "") -> EDLClause {
        EDLClause(
            id: id, text: text.isEmpty ? "clause \(id)" : text,
            startMs: startMs, endMs: endMs,
            priority: 5, role: .body, isRetake: false, visualQuery: nil
        )
    }

    private func slot(clauseId: Int, clipStartMs: Int = 0, durationMs: Int = 2000) -> ResolvedBRollSlot {
        ResolvedBRollSlot(
            clauseId: clauseId, assetLocalIdentifier: "asset-\(clauseId)",
            clipStartMs: clipStartMs, durationMs: durationMs,
            similarityScore: 0.8, query: "q"
        )
    }

    // MARK: - Segments

    func testSegmentsAreLaidEndToEndAndClampedToSource() {
        let segments = ExportTimeline.makeSegments(
            clauses: [
                clause(1, 1000, 3000),
                clause(2, 5000, 6000),
                clause(3, 9000, 12_000),   // runs past the 11 s source → clamped
                clause(4, 12_000, 13_000), // entirely past the source → dropped
                clause(5, 7000, 7000),     // empty → dropped
            ],
            sourceDurationMs: 11_000
        )
        XCTAssertEqual(segments.map(\.clauseId), [1, 2, 3])
        XCTAssertEqual(segments.map(\.compStartMs), [0, 2000, 3000])
        XCTAssertEqual(segments.map(\.compEndMs), [2000, 3000, 5000])
        XCTAssertEqual(segments[2].sourceEndMs, 11_000)
    }

    // MARK: - B-roll windows

    func testBRollCoversExactClauseWindow() {
        let segments = ExportTimeline.makeSegments(
            clauses: [clause(1, 0, 2000), clause(2, 4000, 7000), clause(3, 8000, 9000)],
            sourceDurationMs: 10_000
        )
        let windows = ExportTimeline.brollWindows(slots: [slot(clauseId: 2)], segments: segments)
        XCTAssertEqual(windows, [BRollWindow(slotIndex: 0, compStartMs: 2000, compEndMs: 5000)])
    }

    func testMultipleSlotsSplitTheirClauseEvenlyAndUnknownClausesAreIgnored() {
        let segments = ExportTimeline.makeSegments(clauses: [clause(1, 0, 3000)], sourceDurationMs: 5000)
        let windows = ExportTimeline.brollWindows(
            slots: [slot(clauseId: 1), slot(clauseId: 99), slot(clauseId: 1)],
            segments: segments
        )
        XCTAssertEqual(windows, [
            BRollWindow(slotIndex: 0, compStartMs: 0, compEndMs: 1500),
            BRollWindow(slotIndex: 2, compStartMs: 1500, compEndMs: 3000),
        ])
    }

    func testBRollSourceRangeSlidesOrStretches() {
        var r = ExportTimeline.brollSourceRange(requestedStartMs: 500, windowMs: 2000, assetDurationMs: 5000)
        XCTAssertEqual(r.startMs, 500); XCTAssertEqual(r.durationMs, 2000); XCTAssertFalse(r.needsStretch)

        r = ExportTimeline.brollSourceRange(requestedStartMs: 4000, windowMs: 2000, assetDurationMs: 5000)
        XCTAssertEqual(r.startMs, 3000); XCTAssertEqual(r.durationMs, 2000); XCTAssertFalse(r.needsStretch)

        r = ExportTimeline.brollSourceRange(requestedStartMs: -50, windowMs: 2000, assetDurationMs: 5000)
        XCTAssertEqual(r.startMs, 0)

        r = ExportTimeline.brollSourceRange(requestedStartMs: 0, windowMs: 3000, assetDurationMs: 1000)
        XCTAssertEqual(r.startMs, 0); XCTAssertEqual(r.durationMs, 1000); XCTAssertTrue(r.needsStretch)
    }

    // MARK: - 9:16 center crop

    private func assertFillsRenderCentered(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let t = ExportTimeline.aspectFillTransform(naturalSize: naturalSize, preferredTransform: preferredTransform, renderSize: render)
        let placed = CGRect(origin: .zero, size: naturalSize).applying(t)
        XCTAssertLessThanOrEqual(placed.minX, 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(placed.minY, 0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(placed.maxX, render.width - 0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(placed.maxY, render.height - 0.5, file: file, line: line)
        XCTAssertEqual(placed.midX, render.width / 2, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(placed.midY, render.height / 2, accuracy: 0.5, file: file, line: line)
        // Aspect fill: one axis matches exactly, the other overflows.
        let fitsWidth = abs(placed.width - render.width) < 0.5
        let fitsHeight = abs(placed.height - render.height) < 0.5
        XCTAssertTrue(fitsWidth || fitsHeight, "neither axis matches render size: \(placed)", file: file, line: line)
    }

    func testLandscapeClipIsCenterCroppedTo916() {
        assertFillsRenderCentered(naturalSize: CGSize(width: 1920, height: 1080), preferredTransform: .identity)
        let t = ExportTimeline.aspectFillTransform(naturalSize: CGSize(width: 1920, height: 1080), preferredTransform: .identity, renderSize: render)
        let placed = CGRect(x: 0, y: 0, width: 1920, height: 1080).applying(t)
        XCTAssertEqual(placed.height, 1920, accuracy: 0.5)
        XCTAssertEqual(placed.width, 3413.33, accuracy: 0.5)
    }

    func testRotatedPortraitPhoneClipFillsExactly() {
        // iPhone portrait recordings: 1920×1080 buffers with a 90° preferredTransform.
        let rotate90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        assertFillsRenderCentered(naturalSize: CGSize(width: 1920, height: 1080), preferredTransform: rotate90)
        let t = ExportTimeline.aspectFillTransform(naturalSize: CGSize(width: 1920, height: 1080), preferredTransform: rotate90, renderSize: render)
        let placed = CGRect(x: 0, y: 0, width: 1920, height: 1080).applying(t)
        XCTAssertEqual(placed.width, 1080, accuracy: 0.5)
        XCTAssertEqual(placed.height, 1920, accuracy: 0.5)
    }

    func testOtherAspectRatiosFillAndCenter() {
        assertFillsRenderCentered(naturalSize: CGSize(width: 1080, height: 1920), preferredTransform: .identity)
        assertFillsRenderCentered(naturalSize: CGSize(width: 1440, height: 1080), preferredTransform: .identity)
        assertFillsRenderCentered(naturalSize: CGSize(width: 720, height: 720), preferredTransform: .identity)
        assertFillsRenderCentered(naturalSize: CGSize(width: 3840, height: 2160), preferredTransform: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 3840, ty: 2160))
        assertFillsRenderCentered(naturalSize: CGSize(width: 1920, height: 1080), preferredTransform: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1920))
    }

    // MARK: - Audio crossfades

    func testAudioSplicesAlternateTracksWithFifteenMsCrossfades() {
        let segments = ExportTimeline.makeSegments(
            clauses: [clause(1, 1000, 2000), clause(2, 3000, 3500), clause(3, 5000, 6000)],
            sourceDurationMs: 10_000
        )
        let plans = VideoExporter.audioSplicePlans(segments: segments, audioEndMs: 10_000, fadeMs: 15)
        XCTAssertEqual(plans.map(\.trackIndex), [0, 1, 0])
        XCTAssertEqual(plans.map(\.compStartMs), [0, 1000, 1500])
        // Outgoing clauses borrow 15 ms of handle; the last clause does not.
        XCTAssertEqual(plans.map(\.sourceEndMs), [2015, 3515, 6000])

        // Splice at 1000 ms: outgoing ramps 1→0 and incoming ramps 0→1 over the same 15 ms.
        XCTAssertTrue(plans[0].ramps.contains(VideoExporter.VolumeRamp(from: 1, to: 0, startMs: 1000, endMs: 1015)))
        XCTAssertTrue(plans[1].ramps.contains(VideoExporter.VolumeRamp(from: 0, to: 1, startMs: 1000, endMs: 1015)))
        // Splice at 1500 ms.
        XCTAssertTrue(plans[1].ramps.contains(VideoExporter.VolumeRamp(from: 1, to: 0, startMs: 1500, endMs: 1515)))
        XCTAssertTrue(plans[2].ramps.contains(VideoExporter.VolumeRamp(from: 0, to: 1, startMs: 1500, endMs: 1515)))
        // Head and tail de-click fades.
        XCTAssertTrue(plans[0].ramps.contains(VideoExporter.VolumeRamp(from: 0, to: 1, startMs: 0, endMs: 15)))
        XCTAssertTrue(plans[2].ramps.contains(VideoExporter.VolumeRamp(from: 1, to: 0, startMs: 2485, endMs: 2500)))
    }

    func testRampsOnTheSameTrackNeverOverlap() {
        let segments = ExportTimeline.makeSegments(
            clauses: (0..<12).map { clause($0, $0 * 1000, $0 * 1000 + 20 + ($0 * 37) % 400) },
            sourceDurationMs: 20_000
        )
        let plans = VideoExporter.audioSplicePlans(segments: segments, audioEndMs: 20_000, fadeMs: 15)
        for track in 0...1 {
            let ramps = plans.filter { $0.trackIndex == track }.flatMap(\.ramps).sorted { $0.startMs < $1.startMs }
            for (a, b) in zip(ramps, ramps.dropFirst()) {
                XCTAssertLessThanOrEqual(a.endMs, b.startMs, "overlapping ramps \(a) / \(b)")
            }
            let inserts = plans.filter { $0.trackIndex == track }
            for (a, b) in zip(inserts, inserts.dropFirst()) {
                let aEnd = a.compStartMs + (a.sourceEndMs - a.sourceStartMs)
                XCTAssertLessThanOrEqual(aEnd, b.compStartMs, "overlapping audio inserts on track \(track)")
            }
        }
    }

    func testHandleIsClampedByAudioEndAndNextClauseLength() {
        let segments = ExportTimeline.makeSegments(
            clauses: [clause(1, 0, 1000), clause(2, 2000, 2010), clause(3, 2995, 3000)],
            sourceDurationMs: 3000
        )
        let plans = VideoExporter.audioSplicePlans(segments: segments, audioEndMs: 3000, fadeMs: 15)
        XCTAssertEqual(plans[0].sourceEndMs, 1010) // next clause is only 10 ms long
        XCTAssertEqual(plans[1].sourceEndMs, 2015)
        XCTAssertEqual(plans[2].sourceEndMs, 3000) // last clause, at the end of the audio
    }

    // MARK: - Instruction spans

    func testInstructionSpansAreContiguousAndFlagBRoll() {
        let spans = VideoExporter.instructionSpans(totalMs: 10_000, brollWindows: [
            BRollWindow(slotIndex: 1, compStartMs: 6000, compEndMs: 8000),
            BRollWindow(slotIndex: 0, compStartMs: 2000, compEndMs: 4000),
        ])
        XCTAssertEqual(spans, [
            VideoExporter.InstructionSpan(startMs: 0, endMs: 2000, isBRoll: false),
            VideoExporter.InstructionSpan(startMs: 2000, endMs: 4000, isBRoll: true),
            VideoExporter.InstructionSpan(startMs: 4000, endMs: 6000, isBRoll: false),
            VideoExporter.InstructionSpan(startMs: 6000, endMs: 8000, isBRoll: true),
            VideoExporter.InstructionSpan(startMs: 8000, endMs: 10_000, isBRoll: false),
        ])
        XCTAssertEqual(
            VideoExporter.instructionSpans(totalMs: 3000, brollWindows: [BRollWindow(slotIndex: 0, compStartMs: 0, compEndMs: 3000)]),
            [VideoExporter.InstructionSpan(startMs: 0, endMs: 3000, isBRoll: true)]
        )
    }

    // MARK: - Captions

    func testCaptionWordsAreRemappedOntoTheEditTimeline() {
        let segments = ExportTimeline.makeSegments(
            clauses: [clause(1, 1000, 2000, text: "hello world"), clause(2, 5000, 6000, text: "fresh start")],
            sourceDurationMs: 10_000
        )
        let transcript = [
            WordToken(id: 0, text: "hello", startMs: 1000, endMs: 1400),
            WordToken(id: 1, text: "world", startMs: 1500, endMs: 1950),
            WordToken(id: 2, text: "cut", startMs: 3000, endMs: 3300), // not in a kept clause
            WordToken(id: 3, text: "fresh", startMs: 5100, endMs: 5500),
            WordToken(id: 4, text: "start", startMs: 5600, endMs: 5900),
        ]
        let words = ExportTimeline.captionWords(segments: segments, transcript: transcript)
        XCTAssertEqual(words, [
            TimedCaptionWord(text: "hello", startMs: 0, endMs: 400),
            TimedCaptionWord(text: "world", startMs: 500, endMs: 950),
            TimedCaptionWord(text: "fresh", startMs: 1100, endMs: 1500),
            TimedCaptionWord(text: "start", startMs: 1600, endMs: 1900),
        ])
    }

    func testCaptionWordsFallBackToEstimatedTimingFromClauseText() {
        let segments = ExportTimeline.makeSegments(clauses: [clause(1, 0, 1000, text: "ab abcd ab")], sourceDurationMs: 1000)
        let words = ExportTimeline.captionWords(segments: segments, transcript: [])
        XCTAssertEqual(words.map(\.text), ["ab", "abcd", "ab"])
        XCTAssertEqual(words.map(\.startMs), [0, 250, 750])
        XCTAssertEqual(words.last?.endMs, 1000)
    }

    private func words(_ texts: [String], spacingMs: Int = 300, startMs: Int = 0) -> [TimedCaptionWord] {
        texts.enumerated().map { i, text in
            TimedCaptionWord(text: text, startMs: startMs + i * spacingMs, endMs: startMs + i * spacingMs + 250)
        }
    }

    func testCleanBoldPagesHoldAtMostThreeWordsAndBreakOnSentences() {
        let pages = ExportTimeline.pages(
            words: words(["this", "is", "how", "we", "cut.", "Next", "one"]),
            preset: .cleanBold,
            totalMs: 3000
        )
        XCTAssertEqual(pages.map(\.text), ["this is how", "we cut.", "Next one"])
        XCTAssertTrue(pages.allSatisfy { $0.words.count <= 3 })
    }

    func testMinimalSubPagesAreLonger() {
        let pages = ExportTimeline.pages(
            words: words(["this", "is", "how", "we", "cut", "it", "today"]),
            preset: .minimalSub,
            totalMs: 3000
        )
        XCTAssertEqual(pages.map(\.text), ["this is how we cut it today"])
    }

    func testPagesBreakOnLongPausesAndNeverOverlap() {
        let early = words(["one", "two"])
        let late = words(["three", "four"], startMs: 2000)
        let pages = ExportTimeline.pages(words: early + late, preset: .highlightPop, totalMs: 3000)
        XCTAssertEqual(pages.map(\.text), ["one two", "three four"])
        XCTAssertEqual(pages[0].endMs, 550 + 200) // hold, not bridged across a long pause
        for (a, b) in zip(pages, pages.dropFirst()) {
            XCTAssertLessThanOrEqual(a.endMs, b.startMs)
        }
        XCTAssertLessThanOrEqual(pages.last!.endMs, 3000)
    }

    func testShortGapsBetweenPagesAreBridged() {
        let pages = ExportTimeline.pages(words: words(["a", "b", "c", "d"]), preset: .cleanBold, totalMs: 2000)
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].endMs, pages[1].startMs)
    }

    func testCaptionOverlayBuildsLayersForEveryPreset() {
        let pages = ExportTimeline.pages(
            words: words(["word", "synced", "captions", "look", "great"]),
            preset: .highlightPop,
            totalMs: 2000
        )
        let wordCount = pages.reduce(0) { $0 + $1.words.count }
        for preset in CaptionPreset.allCases {
            let overlay = CaptionLayerBuilder.makeOverlay(pages: pages, preset: preset, renderSize: render)
            let sublayers = overlay.sublayers ?? []
            switch preset {
            case .highlightPop:
                XCTAssertEqual(sublayers.count, wordCount * 2, "base + highlighted copy per word")
                XCTAssertTrue(sublayers.contains { $0.animation(forKey: "pop") != nil })
            case .cleanBold, .minimalSub:
                XCTAssertEqual(sublayers.count, pages.count)
                XCTAssertTrue(sublayers.allSatisfy { $0.animation(forKey: "page") != nil })
            }
            for layer in sublayers {
                XCTAssertEqual(layer.opacity, 0, "captions must be hidden outside their window")
                XCTAssertTrue(overlay.bounds.contains(layer.frame), "\(preset) layer out of frame: \(layer.frame)")
            }
        }
    }

    func testAnimationsAtTimeZeroUseCoreAnimationBeginTimeAtZero() {
        XCTAssertEqual(CaptionLayerBuilder.beginTime(ms: 0), AVCoreAnimationBeginTimeAtZero)
        XCTAssertEqual(CaptionLayerBuilder.beginTime(ms: 1500), 1.5, accuracy: 1e-9)
    }

    // MARK: - End-to-end export (simulator)

    private func plan(source: URL, clauses: [EDLClause], preset: CaptionPreset, mode: VideoMode) -> FinalRenderPlan {
        FinalRenderPlan(
            mode: mode, targetSec: 15, captionPreset: preset,
            keptClauses: clauses, brollSlots: [], sourceMediaURL: source
        )
    }

    private func outputURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cutroll-export-\(name)-\(UUID().uuidString).mp4")
    }

    func testExportsAudioOnlyVoiceoverAsPortraitMP4() async throws {
        let samples = SyntheticAudioFixture.render(
            durationMs: 3000,
            bursts: [SyntheticAudioFixture.Burst(startMs: 200, endMs: 2800, amplitude: 0.4)],
            noise: []
        )
        let source = SyntheticAudioFixture.temporaryURL("voiceover")
        try SyntheticAudioFixture.writeWAV(samples, to: source)
        let output = outputURL("voiceover")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }

        let progressValues = ProgressRecorder()
        let result = try await VideoExporter(words: [
            WordToken(id: 0, text: "make", startMs: 300, endMs: 600),
            WordToken(id: 1, text: "this", startMs: 650, endMs: 900),
            WordToken(id: 2, text: "short", startMs: 1600, endMs: 2000),
        ]).export(
            plan: plan(
                source: source,
                clauses: [clause(1, 200, 1000), clause(2, 1500, 2500)],
                preset: .highlightPop,
                mode: .voiceoverBRoll
            ),
            outputURL: output,
            progress: { progressValues.append($0) }
        )

        XCTAssertEqual(result, output)
        let asset = AVURLAsset(url: result)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1.8, accuracy: 0.1)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertGreaterThanOrEqual(audio.count, 1)
        let size = try await video[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(progressValues.values.first, 0)
        XCTAssertEqual(progressValues.values.max(), 1)
    }

    func testExportsLandscapeVideoSourceCroppedToPortrait() async throws {
        let source = try await BlankVideoSource.blackClip(size: CGSize(width: 1920, height: 1080))
        let output = outputURL("landscape")
        defer { try? FileManager.default.removeItem(at: output) }

        for preset in CaptionPreset.allCases {
            let result = try await VideoExporter().export(
                plan: plan(
                    source: source.url,
                    clauses: [clause(1, 0, 300, text: "first bit"), clause(2, 500, 900, text: "second bit")],
                    preset: preset,
                    mode: .talkingHeadBRoll
                ),
                outputURL: output
            )
            let asset = AVURLAsset(url: result)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, 0.7, accuracy: 0.1, "\(preset)")
            let track = try await asset.loadTracks(withMediaType: .video).first
            let size = try await track?.load(.naturalSize)
            XCTAssertEqual(size, CGSize(width: 1080, height: 1920), "\(preset)")
        }
    }

    func testEmptyPlanThrows() async throws {
        let source = try await BlankVideoSource.blackClip(size: CGSize(width: 1920, height: 1080))
        do {
            _ = try await VideoExporter().export(
                plan: plan(source: source.url, clauses: [], preset: .cleanBold, mode: .talkingHeadBRoll),
                outputURL: outputURL("empty")
            )
            XCTFail("expected emptyPlan")
        } catch VideoExporterError.emptyPlan {
            // expected
        }
    }

    // MARK: - Frame composition (CPU path used on the simulator)

    private struct RGB { let r: UInt8; let g: UInt8; let b: UInt8 }

    private func makeBGRABuffer(width: Int, height: Int, draw: (CGContext) -> Void = { _ in }) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: ExportFrameComposer.bgraBitmapInfo
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return buffer
    }

    /// Reads a pixel with a top-left origin (row 0 = top of the video frame).
    private func pixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> RGB {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return RGB(r: 0, g: 0, b: 0) }
        let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        return RGB(
            r: base.load(fromByteOffset: offset + 2, as: UInt8.self),
            g: base.load(fromByteOffset: offset + 1, as: UInt8.self),
            b: base.load(fromByteOffset: offset, as: UInt8.self)
        )
    }

    private func countPixels(_ buffer: CVPixelBuffer, rows: Range<Int>, where match: (RGB) -> Bool) -> Int {
        var count = 0
        for y in rows {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(buffer), by: 2) where match(pixel(buffer, x: x, y: y)) {
                count += 1
            }
        }
        return count
    }

    private func isRed(_ p: RGB) -> Bool { p.r > 200 && p.g < 60 && p.b < 60 }
    private func isGreen(_ p: RGB) -> Bool { p.g > 200 && p.r < 60 && p.b < 60 }
    private func isBlue(_ p: RGB) -> Bool { p.b > 200 && p.r < 60 && p.g < 60 }
    private func isWhite(_ p: RGB) -> Bool { p.r > 200 && p.g > 200 && p.b > 200 }
    private func isYellow(_ p: RGB) -> Bool { p.r > 200 && p.g > 150 && p.b < 90 }

    /// 192×108 source whose quadrants (as seen on screen) are
    /// red | green over blue | white.
    private func quadrantSource() throws -> CVPixelBuffer {
        try makeBGRABuffer(width: 192, height: 108) { context in
            // Core Graphics is bottom-left origin: y ≥ 54 is the top half.
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 54, width: 96, height: 54))
            context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 96, y: 54, width: 96, height: 54))
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 54))
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 96, y: 0, width: 96, height: 54))
        }
    }

    func testFrameComposerCenterCropsLandscapeSourceUpright() throws {
        let source = try quadrantSource()
        let renderSize = CGSize(width: 108, height: 192)
        let output = try makeBGRABuffer(width: 108, height: 192)
        let transform = ExportTimeline.aspectFillTransform(
            naturalSize: CGSize(width: 192, height: 108), preferredTransform: .identity, renderSize: renderSize
        )
        try ExportFrameComposer.compose(
            sources: [ExportFrameComposer.Source(buffer: source, transform: transform)],
            captions: nil, timeMs: 0, into: output, backend: .coreGraphics
        )
        // Not flipped or mirrored: each output quadrant shows the same source quadrant.
        XCTAssertTrue(isRed(pixel(output, x: 20, y: 20)), "top-left")
        XCTAssertTrue(isGreen(pixel(output, x: 88, y: 20)), "top-right")
        XCTAssertTrue(isBlue(pixel(output, x: 20, y: 172)), "bottom-left")
        XCTAssertTrue(isWhite(pixel(output, x: 88, y: 172)), "bottom-right")
    }

    func testFrameComposerAppliesPortraitRecordingRotation() throws {
        // iPhone portrait recordings: landscape buffers + a 90° clockwise preferredTransform.
        let source = try quadrantSource()
        let renderSize = CGSize(width: 108, height: 192)
        let output = try makeBGRABuffer(width: 108, height: 192)
        let rotate90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 108, ty: 0)
        let transform = ExportTimeline.aspectFillTransform(
            naturalSize: CGSize(width: 192, height: 108), preferredTransform: rotate90, renderSize: renderSize
        )
        try ExportFrameComposer.compose(
            sources: [ExportFrameComposer.Source(buffer: source, transform: transform)],
            captions: nil, timeMs: 0, into: output, backend: .coreGraphics
        )
        // Rotated clockwise: source top-left lands top-right, top-right lands bottom-right.
        XCTAssertTrue(isRed(pixel(output, x: 88, y: 20)), "source top-left → top-right")
        XCTAssertTrue(isGreen(pixel(output, x: 88, y: 172)), "source top-right → bottom-right")
        XCTAssertTrue(isBlue(pixel(output, x: 20, y: 20)), "source bottom-left → top-left")
        XCTAssertTrue(isWhite(pixel(output, x: 20, y: 172)), "source bottom-right → bottom-left")
    }

    func testFrameComposerStacksLayersBottomFirstOverBlack() throws {
        let base = try makeBGRABuffer(width: 108, height: 192) { context in
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 108, height: 192))
        }
        let overlay = try makeBGRABuffer(width: 54, height: 96) { context in
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 54, height: 96))
        }
        let output = try makeBGRABuffer(width: 108, height: 192) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)) // stale contents must be cleared
            context.fill(CGRect(x: 0, y: 0, width: 108, height: 192))
        }
        try ExportFrameComposer.compose(
            sources: [
                ExportFrameComposer.Source(buffer: base, transform: .identity),
                ExportFrameComposer.Source(buffer: overlay, transform: .identity), // top-left quarter
            ],
            captions: nil, timeMs: 0, into: output, backend: .coreGraphics
        )
        XCTAssertTrue(isRed(pixel(output, x: 20, y: 20)), "upper layer wins where it is drawn")
        XCTAssertTrue(isBlue(pixel(output, x: 90, y: 150)), "base layer shows elsewhere")

        let empty = try makeBGRABuffer(width: 108, height: 192) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 108, height: 192))
        }
        try ExportFrameComposer.compose(sources: [], captions: nil, timeMs: 0, into: empty, backend: .coreGraphics)
        let corner = pixel(empty, x: 5, y: 5)
        XCTAssertEqual(corner.r, 0); XCTAssertEqual(corner.g, 0); XCTAssertEqual(corner.b, 0)
    }

    func testPlacementTransformIsIdentityForUntransformedFullFrameSources() {
        let placement = ExportFrameComposer.placementTransform(.identity, sourceHeight: 1920, renderHeight: 1920)
        XCTAssertTrue(placement.isIdentity, "\(placement)")
    }

    // MARK: - Caption rendering (Core Text, no Core Animation)

    func testCaptionRendererDrawsBlockOnlyInsideItsPageWindow() throws {
        let page = CaptionPage(
            words: [TimedCaptionWord(text: "HELLO", startMs: 0, endMs: 800)],
            startMs: 0, endMs: 1000
        )
        let renderer = CaptionRenderer(pages: [page], preset: .cleanBold, renderSize: render)
        XCTAssertFalse(renderer.isEmpty)
        // cleanBold centers captions at 62% from the top.
        let band = Int(render.height * 0.62) - 80 ..< Int(render.height * 0.62) + 80

        let visible = try makeBGRABuffer(width: Int(render.width), height: Int(render.height))
        try ExportFrameComposer.compose(sources: [], captions: renderer, timeMs: 500, into: visible, backend: .coreGraphics)
        XCTAssertGreaterThan(countPixels(visible, rows: band, where: isWhite), 50, "caption text should be drawn")
        XCTAssertEqual(countPixels(visible, rows: 0 ..< 200, where: isWhite), 0, "nothing near the top")

        let hidden = try makeBGRABuffer(width: Int(render.width), height: Int(render.height))
        try ExportFrameComposer.compose(sources: [], captions: renderer, timeMs: 1000, into: hidden, backend: .coreGraphics)
        XCTAssertEqual(countPixels(hidden, rows: band, where: isWhite), 0, "page window is [start, end)")
    }

    func testCaptionRendererHighlightsOnlyTheSpokenWord() throws {
        let page = CaptionPage(
            words: [
                TimedCaptionWord(text: "ONE", startMs: 0, endMs: 300),
                TimedCaptionWord(text: "TWO", startMs: 400, endMs: 700),
            ],
            startMs: 0, endMs: 900
        )
        let renderer = CaptionRenderer(pages: [page], preset: .highlightPop, renderSize: render)
        let band = Int(render.height * 0.64) - 90 ..< Int(render.height * 0.64) + 90

        let speaking = try makeBGRABuffer(width: Int(render.width), height: Int(render.height))
        try ExportFrameComposer.compose(sources: [], captions: renderer, timeMs: 550, into: speaking, backend: .coreGraphics)
        XCTAssertGreaterThan(countPixels(speaking, rows: band, where: isYellow), 50, "active word is highlighted")
        XCTAssertGreaterThan(countPixels(speaking, rows: band, where: isWhite), 50, "other words stay white")

        let pause = try makeBGRABuffer(width: Int(render.width), height: Int(render.height))
        try ExportFrameComposer.compose(sources: [], captions: renderer, timeMs: 350, into: pause, backend: .coreGraphics)
        XCTAssertEqual(countPixels(pause, rows: band, where: isYellow), 0, "no highlight between words")
        XCTAssertGreaterThan(countPixels(pause, rows: band, where: isWhite), 50)
    }

    func testMinimalSubDrawsItsBackgroundBox() throws {
        let page = CaptionPage(words: [TimedCaptionWord(text: "subtitle", startMs: 0, endMs: 500)], startMs: 0, endMs: 600)
        let renderer = CaptionRenderer(pages: [page], preset: .minimalSub, renderSize: render)
        let output = try makeBGRABuffer(width: Int(render.width), height: Int(render.height)) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1080, height: 1920))
        }
        let white = try makeBGRABuffer(width: Int(render.width), height: Int(render.height)) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1080, height: 1920))
        }
        try ExportFrameComposer.compose(
            sources: [ExportFrameComposer.Source(buffer: white, transform: .identity)],
            captions: renderer, timeMs: 100, into: output, backend: .coreGraphics
        )
        // Sample inside the translucent black box, in its left padding (clear of the text).
        let layout = CaptionLayerBuilder.blockLayout(
            for: page, style: CaptionLayerBuilder.style(for: .minimalSub), renderSize: render
        )
        let box = pixel(output, x: Int(layout.boxFrame.minX) + 8, y: Int(render.height - layout.boxFrame.midY))
        XCTAssertLessThan(box.r, 200, "background box darkens the frame behind the subtitle")
        XCTAssertGreaterThan(box.r, 60, "box is translucent, not opaque")
        XCTAssertTrue(isWhite(pixel(output, x: 540, y: 200)), "frame untouched away from the caption")
    }

    func testPopScaleRisesThenSettles() {
        XCTAssertEqual(CaptionRenderer.popScale(elapsedMs: 0, durationMs: 200), 1, accuracy: 1e-6)
        XCTAssertEqual(CaptionRenderer.popScale(elapsedMs: 80, durationMs: 200), 1.18, accuracy: 1e-6)
        XCTAssertGreaterThan(CaptionRenderer.popScale(elapsedMs: 150, durationMs: 200), 1)
        XCTAssertEqual(CaptionRenderer.popScale(elapsedMs: 200, durationMs: 200), 1, accuracy: 1e-6)
        XCTAssertEqual(CaptionRenderer.popScale(elapsedMs: 10, durationMs: 0), 1)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []

    func append(_ value: Double) {
        lock.lock(); storage.append(value); lock.unlock()
    }

    var values: [Double] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
