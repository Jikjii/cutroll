import XCTest
@testable import CutRoll

/// The recognizers themselves need microphone/speech permission and models, so
/// CI covers the deterministic fragment → `WordToken` conversion they share.
final class LocalTranscriberTests: XCTestCase {
    private typealias Fragment = LocalTranscriber.TimedFragment

    func testSingleWordFragmentsBecomeMillisecondTokens() {
        let tokens = LocalTranscriber.makeTokens(from: [
            Fragment(text: "Hello", startSec: 0.12, durationSec: 0.3004),
            Fragment(text: "there", startSec: 0.5, durationSec: 0.25),
        ])
        XCTAssertEqual(tokens.map(\.id), [0, 1])
        XCTAssertEqual(tokens.map(\.text), ["Hello", "there"])
        XCTAssertEqual(tokens.map(\.startMs), [120, 500])
        XCTAssertEqual(tokens.map(\.endMs), [420, 750])
    }

    func testMultiWordFragmentIsSplitByCharacterWeight() {
        let tokens = LocalTranscriber.makeTokens(from: [
            Fragment(text: "go big now", startSec: 1.0, durationSec: 0.8),
        ])
        XCTAssertEqual(tokens.map(\.text), ["go", "big", "now"])
        // 2 + 3 + 3 = 8 characters over 800 ms → 200 / 300 / 300 ms.
        XCTAssertEqual(tokens.map(\.startMs), [1000, 1200, 1500])
        XCTAssertEqual(tokens.map(\.endMs), [1200, 1500, 1800])
    }

    func testPunctuationOnlyFragmentsAttachToPreviousWord() {
        let tokens = LocalTranscriber.makeTokens(from: [
            Fragment(text: "Wait", startSec: 0, durationSec: 0.3),
            Fragment(text: ",", startSec: 0.3, durationSec: 0.05),
            Fragment(text: "what", startSec: 0.4, durationSec: 0.3),
            Fragment(text: "?", startSec: 0.7, durationSec: 0),
        ])
        XCTAssertEqual(tokens.map(\.text), ["Wait,", "what?"])
        XCTAssertEqual(tokens.map(\.endMs), [350, 700])
    }

    func testTokensAreSortedMonotonicAndNonOverlapping() {
        let tokens = LocalTranscriber.makeTokens(from: [
            Fragment(text: "second", startSec: 1.0, durationSec: 0.5),
            Fragment(text: "first", startSec: 0.2, durationSec: 0.9), // overlaps "second"
            Fragment(text: "   ", startSec: 2.0, durationSec: 0.1),  // whitespace only → dropped
        ])
        XCTAssertEqual(tokens.map(\.text), ["first", "second"])
        XCTAssertEqual(tokens.map(\.id), [0, 1])
        for (a, b) in zip(tokens, tokens.dropFirst()) {
            XCTAssertLessThanOrEqual(a.endMs, b.startMs)
        }
        for token in tokens { XCTAssertLessThanOrEqual(token.startMs, token.endMs) }
    }

    func testEmptyInputGivesNoTokens() {
        XCTAssertTrue(LocalTranscriber.makeTokens(from: []).isEmpty)
    }

    func testPunctuationDetection() {
        XCTAssertTrue(LocalTranscriber.isPunctuationOnly("."))
        XCTAssertTrue(LocalTranscriber.isPunctuationOnly("?!"))
        XCTAssertFalse(LocalTranscriber.isPunctuationOnly("ok."))
        XCTAssertFalse(LocalTranscriber.isPunctuationOnly(""))
    }

    func testMissingFileThrowsBeforeTouchingSpeechAPIs() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).m4a")
        do {
            _ = try await LocalTranscriber().transcribe(url: url)
            XCTFail("expected an error")
        } catch let error as AudioEngineError {
            XCTAssertEqual(error, .fileNotFound(url))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
