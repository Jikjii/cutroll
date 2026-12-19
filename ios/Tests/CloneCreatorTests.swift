import XCTest
@testable import CutRoll

final class CloneCreatorTests: XCTestCase {
    private func response(cacheHit: Bool? = nil) throws -> CloneCreatorResponse {
        let cacheField = cacheHit.map { "\"cache_hit\": \($0)," } ?? ""
        let json = """
        {
          \(cacheField)
          "dna": {
            "id": "clone-123", "name": "@creator", "max_pause_ms": 175,
            "hook_cut_cadence_sec": 1.25, "target_cut_cadence_sec": 2.5,
            "zoom_frequency": 0.6, "zoom_scale": 1.13, "meme_density": 0.4,
            "broll_confidence_threshold": 0.8, "allow_ai_video": false,
            "allow_text_cards": false, "seamless_loop": true
          },
          "breakdown": {
            "videos_analyzed": 2, "total_cuts": 10, "cuts_per_minute": 30,
            "hook_cut_cadence_sec": 1.25, "avg_cut_cadence_sec": 1.67,
            "max_pause_ms": 175, "style_summary": "Quick hooks with punch-ins."
          }
        }
        """
        return try JSONDecoder().decode(CloneCreatorResponse.self, from: Data(json.utf8))
    }

    func testCacheHitIsOptional() throws {
        XCTAssertNil(try response().cacheHit)
        XCTAssertEqual(try response(cacheHit: true).cacheHit, true)
        XCTAssertEqual(try response(cacheHit: false).cacheHit, false)
    }

    func testCloneCreatorSheetResponse() throws {
        let result = try response()
        XCTAssertEqual(result.breakdown.videosAnalyzed, 2)
        XCTAssertEqual(result.breakdown.totalCuts, 10)
        XCTAssertEqual(result.breakdown.styleSummary, "Quick hooks with punch-ins.")
        XCTAssertEqual(result.breakdown.avgCutCadenceSec, 1.67)
        XCTAssertEqual(result.breakdown.hookCutCadenceSec, result.dna.hookCutCadenceSec)
        XCTAssertEqual(result.breakdown.maxPauseMs, result.dna.maxPauseMs)
        XCTAssertEqual(result.dna.targetCutCadenceSec, 2.5)
        XCTAssertEqual(result.dna.zoomFrequency, 0.6)
        XCTAssertEqual(result.dna.zoomScale, 1.13)
        XCTAssertEqual(result.dna.memeDensity, 0.4)
        XCTAssertTrue(result.dna.seamlessLoop)
        XCTAssertFalse(result.dna.allowAIVideo)
        XCTAssertFalse(result.dna.allowTextCards)
    }

    @MainActor
    func testSaveSelectReloadAndDeleteClone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CreatorDNAStore(directory: directory)
        let clone = try response().dna
        XCTAssertEqual(store.capturePresets, CreatorDNA.retentionPresets)
        store.saveClone(clone)
        store.saveClone(clone)
        store.cachePresets([.founderVlog])
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.activeDNA, clone.reassigned(to: store.profileId))

        let restored = CreatorDNAStore(directory: directory)
        XCTAssertEqual(restored.capturePresets, CreatorDNA.retentionPresets + [clone])
        XCTAssertEqual(restored.activeDNA, store.activeDNA)
        restored.deleteClone(.commentary)
        XCTAssertEqual(restored.clones, [clone])
        restored.deleteClone(clone)
        let deleted = CreatorDNAStore(directory: directory)
        XCTAssertEqual(deleted.capturePresets, CreatorDNA.retentionPresets)
        XCTAssertEqual(deleted.activeDNA, CreatorDNA.shopUGC.reassigned(to: store.profileId))

        deleted.saveClone(clone)
        deleted.selectPreset(.commentary)
        deleted.deleteClone(clone)
        XCTAssertEqual(deleted.activeDNA?.id, CreatorDNA.commentary.id)
    }
}
