import Foundation
import XCTest
@testable import CutRoll

final class CutRollV2ContractTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: CutRollV2ContractTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "v2_\(name).fixture", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    // Pydantic writes null for absent optionals. Swift omits those keys.
    private func omittingNullFields(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.compactMapValues { $0 is NSNull ? nil : omittingNullFields($0) }
        }
        if let array = value as? [Any] {
            return array.map(omittingNullFields)
        }
        return value
    }

    private func roundTrip<T: Codable & Equatable & Sendable>(_ type: T.Type, _ name: String) throws -> T {
        let data = try fixture(name)
        let decoded = try JSONDecoder().decode(type, from: data)
        let encoded = try JSONEncoder().encode(decoded)
        let expected = omittingNullFields(try JSONSerialization.jsonObject(with: data))
        let actual = try JSONSerialization.jsonObject(with: encoded)
        XCTAssertEqual(try XCTUnwrap(actual as? NSDictionary), try XCTUnwrap(expected as? NSDictionary))
        XCTAssertEqual(try JSONDecoder().decode(type, from: encoded), decoded)
        return decoded
    }

    func testCreatorDNA() throws {
        let dna = try roundTrip(CreatorDNA.self, "creator_dna")
        XCTAssertEqual(dna.id, "creator-17")
        XCTAssertEqual(dna.version, 4)
        XCTAssertEqual(dna.humorStyle, .dryDeadpan)
        XCTAssertEqual(dna.preferredSources, [.cameraRoll, .stockVideo, .textCard])
    }

    func testDirectRequest() throws {
        let request = try roundTrip(DirectRequest.self, "direct_request")
        let dna = try JSONDecoder().decode(CreatorDNA.self, from: fixture("creator_dna"))
        XCTAssertEqual(request.creatorDNA, dna)
        XCTAssertEqual(request.words.last, WordToken(id: 2, text: "Always.", startMs: 1500, endMs: 2900))
        XCTAssertEqual(request.candidates.first?.keyframeTimesMs, [0, 1600, 3200])
        XCTAssertEqual(request.candidates.first?.createdAt, 1735732800.125)
        XCTAssertFalse(request.allowAIGeneration)
        XCTAssertEqual(request.maxAIClips, 0)
    }

    func testDirectResponse() throws {
        let response = try roundTrip(DirectResponse.self, "direct_response")
        let beat = try XCTUnwrap(response.beats.first)
        XCTAssertEqual(beat.clauseId, response.clauses.first?.id)
        XCTAssertEqual(response.clauses.first?.visualQuery, "coffee pouring into cup")
        XCTAssertEqual(beat.source, .cameraRoll)
        XCTAssertEqual(beat.cleanedText, "Coffee first.")
        XCTAssertEqual(beat.overlay?.type, .memePopup)
        XCTAssertEqual(beat.overlay?.startOffsetMs, 150)
        XCTAssertNil(response.beats.last?.overlay)
        XCTAssertEqual(response.carouselSlides.map(\.index), [0, 1])
        XCTAssertEqual(response.carouselSlides.first?.accentColorHex, "#BC6534")
        XCTAssertEqual(response.fulfillmentSummary.estimatedCostUSD, 0.03)
    }

    func testMissingAndNullDefaultsAndUnknownKeys() throws {
        let decoder = JSONDecoder()
        let request = Data(#"{"words":[],"mode":"voiceover_broll","candidates":null,"future":true}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(DirectRequest.self, from: request),
            DirectRequest(words: [], mode: "voiceover_broll")
        )
        let overlay = Data(#"{"type":"sticker","duration_ms":null}"#.utf8)
        XCTAssertEqual(try decoder.decode(BeatOverlay.self, from: overlay), BeatOverlay(type: .sticker))

        var dna = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("creator_dna")) as? [String: Any])
        dna.removeValue(forKey: "version")
        let profile = try decoder.decode(CreatorDNA.self, from: JSONSerialization.data(withJSONObject: dna))
        XCTAssertEqual(profile.version, 1)

        let data = try fixture("direct_response")
        var response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        response.removeValue(forKey: "version")
        response.removeValue(forKey: "carousel_slides")
        var beats = try XCTUnwrap(response["beats"] as? [[String: Any]])
        beats[0].removeValue(forKey: "clip_start_ms")
        beats[0].removeValue(forKey: "cleaned_text")
        response["beats"] = beats
        let updated = try JSONSerialization.data(withJSONObject: response)
        let decoded = try decoder.decode(DirectResponse.self, from: updated)
        XCTAssertEqual(decoded.version, "2.0")
        XCTAssertEqual(decoded.carouselSlides, [])
        XCTAssertEqual(decoded.beats.first?.clipStartMs, 0)
        XCTAssertNil(decoded.beats.first?.cleanedText)
    }
}
