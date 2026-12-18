import XCTest
import CoreGraphics
@testable import CutRoll

final class RetentionTests: XCTestCase {
    func testBlueprintAndLegacyDecoding() throws {
        let json = #"{"id":"shop","name":"Shop","zoom_scale":1.1,"max_pause_ms":140}"#
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: Data(json.utf8))
        XCTAssertEqual(dna.profileId, "shop")
        XCTAssertEqual(dna.maxPauseMs, 140)
        XCTAssertTrue(dna.seamlessLoop)
        XCTAssertFalse(dna.allowAIVideo)
        XCTAssertFalse(dna.allowTextCards)
        let legacy = #"{"profile_id":"install","display_name":"Creator"}"#
        let saved = try JSONDecoder().decode(CreatorDNA.self, from: Data(legacy.utf8))
        XCTAssertEqual(saved.maxPauseMs, 150)
        XCTAssertEqual(saved.name, "Creator")
        let selected = CreatorDNA.commentary.reassigned(to: "install")
        XCTAssertEqual(selected.id, "commentary_rant")
        XCTAssertEqual(selected.hookCutCadenceSec, 1.5)
        XCTAssertGreaterThan(selected.zoomFrequency, CreatorDNA.shopUGC.zoomFrequency)
        XCTAssertEqual(try JSONDecoder().decode(CreatorDNA.self, from: JSONEncoder().encode(selected)), selected)
    }

    func testEyeLockAfterRotationAndEdgeClamp() {
        let canvas = V2TimelineMath.canvas
        let size = CGSize(width: 1920, height: 1080)
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        func punch(_ anchor: EyeAnchor) -> CGAffineTransform {
            V2MultiTrackCompositor.visualRamp(size: size, preferred: rotation, rect: canvas,
                motion: .punchIn, source: .talkingHead, eyeAnchor: anchor, zoomScale: 1.12).to
        }
        let transform = punch(EyeAnchor(x: 0.53, y: 0.35))
        let eye = CGPoint(x: 1080 * 0.53, y: 1920 * 0.35).applying(rotation.inverted()).applying(transform)
        XCTAssertEqual(eye.x, canvas.midX, accuracy: 0.01)
        XCTAssertEqual(eye.y, canvas.height / 3, accuracy: 0.01)
        let frame = CGRect(origin: .zero, size: size).applying(punch(EyeAnchor(x: 0, y: 1)))
        XCTAssertTrue(frame.contains(canvas.insetBy(dx: 0.01, dy: 0.01)))
        XCTAssertEqual(frame.width / canvas.width, 1.12, accuracy: 0.001)
    }

    func testSignalWindows() {
        let samples = [Float](repeating: -0.5, count: 4000) + [0]
        XCTAssertEqual(RetentionSignalExtractor.rms(samples), [0.5, 0])
        let deltas: [Double?] = [0, 0, 0, 0, nil, 0, 0, 0, 0, 0, 0.2]
        XCTAssertEqual(RetentionSignalExtractor.staticIntervals(deltas), [VisualDeadZone(startMs: 2500, endMs: 5000)])
    }

    @MainActor
    func testScoreCardState() throws {
        let data = #"{"hook_latency_ms":720,"dead_zones_fixed":2,"avg_cut_cadence_sec":1.8,"loop_tightness_ms":0,"predicted_hold_score":78,"warnings":["Weak opening"]}"#
        let report = try JSONDecoder().decode(RetentionReport.self, from: Data(data.utf8))
        let card = RetentionScoreCard(report: report)
        XCTAssertTrue(card.hasWarnings)
        XCTAssertEqual(card.scoreText, "78/100")
        XCTAssertEqual(card.report.deadZonesFixed, 2)
        XCTAssertEqual(card.report.avgCutCadenceSec, 1.8)
    }
}
