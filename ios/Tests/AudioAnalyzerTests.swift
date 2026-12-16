import XCTest
@testable import CutRoll

final class AudioAnalyzerTests: XCTestCase {
    private typealias Burst = SyntheticAudioFixture.Burst
    private typealias NoiseBed = SyntheticAudioFixture.NoiseBed

    private var tempFiles: [URL] = []

    override func tearDown() {
        for url in tempFiles { try? FileManager.default.removeItem(at: url) }
        tempFiles = []
        super.tearDown()
    }

    // Three bursts; the 150 ms pause between the last two is shorter than the
    // default 250 ms minSilence so they must come back as one range.
    private func standardBursts(amplitude: Float) -> [Burst] {
        [
            Burst(startMs: 500, endMs: 1500, amplitude: amplitude),
            Burst(startMs: 2200, endMs: 3000, amplitude: amplitude),
            Burst(startMs: 3150, endMs: 3600, amplitude: amplitude),
        ]
    }

    private func writeFixture(
        _ name: String,
        durationMs: Int,
        sampleRate: Int = 16_000,
        bursts: [Burst],
        noise: [NoiseBed]
    ) throws -> URL {
        let samples = SyntheticAudioFixture.render(durationMs: durationMs, sampleRate: sampleRate, bursts: bursts, noise: noise)
        let url = SyntheticAudioFixture.temporaryURL(name)
        try SyntheticAudioFixture.writeWAV(samples, sampleRate: sampleRate, to: url)
        tempFiles.append(url)
        return url
    }

    private func assertRanges(
        _ actual: [SpeechRange],
        _ expected: [(Int, Int)],
        accuracy: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.count, expected.count, "ranges: \(actual)", file: file, line: line)
        for (range, (start, end)) in zip(actual, expected) {
            XCTAssertLessThanOrEqual(abs(range.startMs - start), accuracy, "start of \(range) vs \(start)", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(range.endMs - end), accuracy, "end of \(range) vs \(end)", file: file, line: line)
        }
    }

    // MARK: - File-based (AVAssetReader → vDSP) end to end

    func testQuietRoomDetectsSpeechWithDefaultPadding() async throws {
        let url = try writeFixture(
            "quiet",
            durationMs: 4500,
            bursts: standardBursts(amplitude: 0.35),
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        // 500–1500 padded by 45/55; 2200–3600 bridged (150 ms pause) and padded.
        assertRanges(ranges, [(455, 1555), (2155, 3655)], accuracy: 10)
    }

    func testNoisyStreetDetectsSameSpeechDespiteHighNoiseFloor() async throws {
        let url = try writeFixture(
            "street",
            durationMs: 4500,
            bursts: standardBursts(amplitude: 0.6),
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.08)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        assertRanges(ranges, [(455, 1555), (2155, 3655)], accuracy: 10)
    }

    func testResampledInputAt44100HzMatches() async throws {
        let url = try writeFixture(
            "quiet-44k",
            durationMs: 4500,
            sampleRate: 44_100,
            bursts: standardBursts(amplitude: 0.35),
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        assertRanges(ranges, [(455, 1555), (2155, 3655)], accuracy: 25)
    }

    func testCustomPreAndPostRollArePadded() async throws {
        let url = try writeFixture(
            "padding",
            durationMs: 4500,
            bursts: standardBursts(amplitude: 0.35),
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url, preRollMs: 100, postRollMs: 200)
        assertRanges(ranges, [(400, 1700), (2100, 3800)], accuracy: 10)
    }

    func testZeroPaddingReturnsRawSpeechEdges() async throws {
        let url = try writeFixture(
            "no-padding",
            durationMs: 4500,
            bursts: standardBursts(amplitude: 0.35),
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url, preRollMs: 0, postRollMs: 0)
        assertRanges(ranges, [(500, 1500), (2200, 3600)], accuracy: 10)
    }

    func testPaddingNeverClipsSyllableEdges() async throws {
        let bursts = standardBursts(amplitude: 0.35)
        let url = try writeFixture(
            "no-clip",
            durationMs: 4500,
            bursts: bursts,
            noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        for burst in bursts {
            let covered = ranges.contains { $0.startMs <= burst.startMs - 40 && $0.endMs >= burst.endMs + 50 }
            XCTAssertTrue(covered, "burst \(burst.startMs)-\(burst.endMs) not fully covered with padding by \(ranges)")
        }
    }

    func testPaddingIsClampedToMediaBounds() async throws {
        let url = try writeFixture(
            "edges",
            durationMs: 4000,
            bursts: [
                Burst(startMs: 0, endMs: 800, amplitude: 0.35),
                Burst(startMs: 3500, endMs: 4000, amplitude: 0.35),
            ],
            noise: [NoiseBed(startMs: 0, endMs: 4000, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        XCTAssertEqual(ranges.first?.startMs, 0)
        XCTAssertEqual(ranges.last?.endMs, 4000)
        assertRanges(ranges, [(0, 855), (3455, 4000)], accuracy: 10)
    }

    func testMinSilenceControlsWhichPausesAreStripped() async throws {
        let url = try writeFixture(
            "min-silence",
            durationMs: 2500,
            bursts: [
                Burst(startMs: 500, endMs: 1000, amplitude: 0.35),
                Burst(startMs: 1400, endMs: 1900, amplitude: 0.35),
            ],
            noise: [NoiseBed(startMs: 0, endMs: 2500, amplitude: 0.0003)]
        )
        let analyzer = AudioAnalyzer()

        let strict = try await analyzer.detectSpeechRanges(url: url, minSilenceMs: 250)
        assertRanges(strict, [(455, 1055), (1355, 1955)], accuracy: 10)

        let lenient = try await analyzer.detectSpeechRanges(url: url, minSilenceMs: 500)
        assertRanges(lenient, [(455, 1955)], accuracy: 10)
    }

    func testIsolatedClickIsNotSpeech() async throws {
        let url = try writeFixture(
            "click",
            durationMs: 4000,
            bursts: [
                Burst(startMs: 500, endMs: 1500, amplitude: 0.35),
                Burst(startMs: 2500, endMs: 2520, amplitude: 0.9),
            ],
            noise: [NoiseBed(startMs: 0, endMs: 4000, amplitude: 0.0003)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        assertRanges(ranges, [(455, 1555)], accuracy: 10)
    }

    func testStationaryNoiseOnlyYieldsNoSpeech() async throws {
        let url = try writeFixture(
            "noise-only",
            durationMs: 3000,
            bursts: [],
            noise: [NoiseBed(startMs: 0, endMs: 3000, amplitude: 0.08)]
        )
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        XCTAssertEqual(ranges, [])
    }

    func testDigitalSilenceYieldsNoSpeech() async throws {
        let url = try writeFixture("silence", durationMs: 2000, bursts: [], noise: [])
        let ranges = try await AudioAnalyzer().detectSpeechRanges(url: url)
        XCTAssertEqual(ranges, [])
    }

    func testMissingFileThrows() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).wav")
        do {
            _ = try await AudioAnalyzer().detectSpeechRanges(url: url)
            XCTFail("expected an error")
        } catch let error as AudioEngineError {
            XCTAssertEqual(error, .fileNotFound(url))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - Noise-floor adaptation (pure analysis)

    func testNoiseFloorAndThresholdAdaptToRecordingConditions() {
        let analyzer = AudioAnalyzer()
        let quiet = analyzer.analyze(
            samples: SyntheticAudioFixture.render(
                durationMs: 4500,
                bursts: standardBursts(amplitude: 0.35),
                noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.0003)]
            ),
            sampleRate: 16_000, minSilenceMs: 250, preRollMs: 45, postRollMs: 55
        )
        let street = analyzer.analyze(
            samples: SyntheticAudioFixture.render(
                durationMs: 4500,
                bursts: standardBursts(amplitude: 0.6),
                noise: [NoiseBed(startMs: 0, endMs: 4500, amplitude: 0.08)]
            ),
            sampleRate: 16_000, minSilenceMs: 250, preRollMs: 45, postRollMs: 55
        )

        // Uniform noise of amplitude a has RMS a/√3: 0.0003 → ≈ −75 dBFS, 0.08 → ≈ −27 dBFS.
        XCTAssertEqual(quiet.noiseFloorDb, -75.5, accuracy: 2)
        XCTAssertEqual(street.noiseFloorDb, -27, accuracy: 2)
        XCTAssertGreaterThan(street.noiseFloorDb - quiet.noiseFloorDb, 40)

        // Thresholds sit between the floor and the speech level in both rooms.
        for analysis in [quiet, street] {
            XCTAssertGreaterThan(analysis.releaseThresholdDb, analysis.noiseFloorDb)
            XCTAssertGreaterThan(analysis.onsetThresholdDb, analysis.releaseThresholdDb)
            XCTAssertLessThan(analysis.onsetThresholdDb, analysis.speechLevelDb)
        }

        // The quiet-room threshold would mark every street frame as speech.
        XCTAssertLessThan(quiet.onsetThresholdDb, street.noiseFloorDb)
        XCTAssertGreaterThan(street.onsetThresholdDb, quiet.onsetThresholdDb + 30)
    }

    func testLocalFloorFollowsAmbienceStepFromQuietRoomToStreet() {
        // Quiet room for 5 s, then loud street noise; speech in both halves.
        let samples = SyntheticAudioFixture.render(
            durationMs: 11_000,
            bursts: [
                Burst(startMs: 1000, endMs: 2000, amplitude: 0.6),
                Burst(startMs: 7000, endMs: 8000, amplitude: 0.6),
                Burst(startMs: 9000, endMs: 9600, amplitude: 0.6),
            ],
            noise: [
                NoiseBed(startMs: 0, endMs: 5000, amplitude: 0.0003),
                NoiseBed(startMs: 5000, endMs: 11_000, amplitude: 0.08),
            ]
        )

        let adaptive = AudioAnalyzer().analyze(
            samples: samples, sampleRate: 16_000, minSilenceMs: 250, preRollMs: 45, postRollMs: 55
        )
        assertRanges(adaptive.ranges, [(955, 2055), (6955, 8055), (8955, 9655)], accuracy: 10)

        // Control: with local adaptation disabled, the global (quiet-room) threshold
        // mistakes the whole street half for speech.
        var globalOnly = AudioAnalyzer.Tuning()
        globalOnly.localCeilingBelowSpeechDb = 200
        globalOnly.localReleaseMarginDb = -200
        let fixed = AudioAnalyzer(tuning: globalOnly).analyze(
            samples: samples, sampleRate: 16_000, minSilenceMs: 250, preRollMs: 45, postRollMs: 55
        )
        XCTAssertTrue(
            fixed.ranges.contains { $0.startMs <= 5000 && $0.endMs >= 10_900 },
            "expected the non-adaptive gate to swallow the noisy half, got \(fixed.ranges)"
        )
    }

    // MARK: - Helpers

    func testPostProcessBridgesPadsClampsAndMerges() {
        let raw = [
            SpeechRange(startMs: 20, endMs: 300),
            SpeechRange(startMs: 450, endMs: 900),   // 150 ms gap → bridged
            SpeechRange(startMs: 1500, endMs: 1530), // 30 ms click → dropped
            SpeechRange(startMs: 2000, endMs: 2400),
            SpeechRange(startMs: 2700, endMs: 2990), // 300 ms gap → kept apart, then merged by padding
        ]
        let result = AudioAnalyzer.postProcess(
            raw, durationMs: 3000, minSilenceMs: 250, minSpeechMs: 50, preRollMs: 45, postRollMs: 300
        )
        XCTAssertEqual(result, [
            SpeechRange(startMs: 0, endMs: 1200),
            SpeechRange(startMs: 1955, endMs: 3000),
        ])
    }

    func testSlidingMinimumMatchesBruteForce() {
        var rng = SplitMix64(seed: 7)
        let values = (0..<500).map { _ in rng.nextUniform() * 50 }
        for (before, after) in [(0, 0), (3, 0), (0, 7), (5, 5), (40, 12)] {
            let fast = AudioAnalyzer.slidingMinimum(values, before: before, after: after)
            for i in values.indices {
                let lo = max(0, i - before)
                let hi = min(values.count - 1, i + after)
                XCTAssertEqual(fast[i], values[lo...hi].min()!, "i=\(i) before=\(before) after=\(after)")
            }
        }
    }

    func testFrameEnergiesOfFullScaleSineIsMinus3dB() {
        let samples = (0..<1600).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 16_000)) }
        let db = AudioAnalyzer.frameEnergiesDb(samples: samples, frameLength: 160)
        XCTAssertEqual(db.count, 10)
        for value in db { XCTAssertEqual(value, -3.01, accuracy: 0.05) }
    }
}
