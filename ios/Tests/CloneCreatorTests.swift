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

    @MainActor
    func testFormatChoiceAndIntroSurviveProfileReassignment() throws {
        let json = """
        {
          "id":"clone-1", "name":"@creator", "avatar_url":"https://example.org/pfp",
          "formats":[
            {"id":"study","title":"Study Vlog","vibe_tag":"Soft focus","thumbnail_url":"https://example.org/1",
             "hook_cut_cadence_sec":0.8},
            {"id":"haul","title":"Haul","vibe_tag":"High energy","meme_density":0,"target_cut_cadence_sec":1.2}
          ],
          "signature_intro":{"type":"rapid_montage","label":"Typed title","title_text":"","clip_count":9,
                             "clip_duration_ms":500}
        }
        """
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: Data(json.utf8))
        XCTAssertEqual(dna.avatarUrl, "https://example.org/pfp")
        XCTAssertEqual(dna.selectedFormatId, "study")
        XCTAssertEqual(dna.selectedFormat?.thumbnailUrl, "https://example.org/1")
        XCTAssertEqual(dna.selectedFormat?.vibeTag, "Soft focus")
        XCTAssertEqual(dna.signatureIntro.type, .rapidMontage)
        XCTAssertTrue(dna.signatureIntro.enabled)
        XCTAssertEqual(dna.signatureIntro.clipCount, 9)
        XCTAssertEqual(dna.signatureIntro.clipDurationMs, 500)
        XCTAssertEqual(dna.configured(formatId: nil, introEnabled: true).hookCutCadenceSec, 0.8)
        let choice = dna.configured(formatId: "haul", introEnabled: false)
        XCTAssertEqual(choice.hookCutCadenceSec, dna.hookCutCadenceSec)
        XCTAssertEqual(choice.targetCutCadenceSec, 1.2)
        XCTAssertEqual(choice.memeDensity, 0)
        XCTAssertFalse(choice.signatureIntro.enabled)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CreatorDNAStore(directory: directory)
        store.saveClone(choice)
        let restored = CreatorDNAStore(directory: directory)
        XCTAssertEqual(restored.clones.first, choice)
        XCTAssertEqual(restored.activeDNA?.selectedFormat?.title, "Haul")
        XCTAssertEqual(restored.activeDNA?.signatureIntro, choice.signatureIntro)
        XCTAssertEqual(restored.activeDNA?.avatarUrl, dna.avatarUrl)
        XCTAssertFalse(try response().dna.signatureIntro.enabled)
    }

    func testMontageTimingAndSourceSelection() throws {
        let intro = SignatureIntro(type: .rapidMontage, clipCount: 8, clipDurationMs: 500)
        let shots = V2TimelineMath.montage(intro, head: [100..<4100, 6000..<9000], roll: [20..<800, 0..<300])
        XCTAssertEqual(shots.map { $0.window.start }, (0..<8).map { $0 * 500 })
        XCTAssertEqual(shots.compactMap { $0.rollIndex }, [0, 1])
        XCTAssertEqual(shots.last?.availableMs, 300)
        for shot in shots where shot.rollIndex == nil {
            XCTAssertTrue((100...3600).contains(shot.window.sourceStart) || (6000...8500).contains(shot.window.sourceStart))
        }
        let end = try XCTUnwrap(shots.last?.window.end)
        XCTAssertEqual(end, 4000)
        let segment = TimelineSegment(clauseId: 1, text: "Hello", sourceStartMs: 100, sourceEndMs: 4100, compStartMs: 0)
        let delayed = V2TimelineMath.delayed([segment], by: end)
        XCTAssertEqual(V2TimelineMath.windows([], segments: delayed).first?.start, 4000)
        XCTAssertEqual(delayed.first?.sourceStartMs, 100)
        XCTAssertEqual(delayed.first?.compEndMs, 8000)
        let words = [WordToken(id: 1, text: "Hello", startMs: 110, endMs: 500)]
        XCTAssertEqual(ExportTimeline.captionWords(segments: delayed, transcript: words).first?.startMs, 4010)
        let title = V2OverlayLayerBuilder.typedTitle("Hi!", durationMs: end)
        XCTAssertEqual(title.count, 3)
        XCTAssertEqual(title.first?.start, 0)
        XCTAssertEqual(title.last?.end, end)
    }

    func testMontageBoundsAndBypass() {
        for intro in [SignatureIntro(), SignatureIntro(type: .rapidMontage, enabled: false),
                      SignatureIntro(type: .coldOpen)] {
            XCTAssertTrue(V2TimelineMath.montage(intro, head: [0..<2000], roll: []).isEmpty)
        }
        let short = SignatureIntro(type: .rapidMontage, clipCount: 1, clipDurationMs: 10)
        XCTAssertTrue(V2TimelineMath.montage(short, head: [], roll: []).isEmpty)
        XCTAssertEqual(V2TimelineMath.montage(short, head: [0..<200], roll: []).last?.window.end, 2700)
        let long = SignatureIntro(type: .rapidMontage, clipCount: 20, clipDurationMs: 900)
        XCTAssertEqual(V2TimelineMath.montage(long, head: [], roll: [0..<3000]).last?.window.end, 6500)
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
