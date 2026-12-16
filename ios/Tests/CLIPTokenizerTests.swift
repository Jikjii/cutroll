import XCTest
@testable import CutRoll

final class CLIPTokenizerTests: XCTestCase {
    /// The vocab ships inside the app so text search works offline on first launch.
    private func bundledVocabulary() throws -> String {
        let url = try XCTUnwrap(
            Bundle.main.url(forResource: "bpe_simple_vocab_16e6.txt", withExtension: nil),
            "bpe_simple_vocab_16e6.txt must be bundled from ios/Resources"
        )
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testBundledVocabularyLoads() throws {
        XCTAssertNoThrow(try CLIPTokenizer(vocabulary: bundledVocabulary()))
    }

    func testEncodesLikeOpenAICLIP() throws {
        let tokenizer = try CLIPTokenizer(vocabulary: bundledVocabulary())

        // Reference ids from OpenAI's `clip.tokenize`.
        let dog = tokenizer.encode("a photo of a dog")
        XCTAssertEqual(dog.count, 77)
        XCTAssertEqual(Array(dog.prefix(7)), [49_406, 320, 1125, 539, 320, 1929, 49_407])
        XCTAssertTrue(dog.dropFirst(7).allSatisfy { $0 == 0 })

        let ocean = tokenizer.encode("Sunset  over the OCEAN")
        XCTAssertEqual(Array(ocean.prefix(6)), [49_406, 3424, 962, 518, 4918, 49_407])
    }

    func testLongTextIsTruncatedWithEndToken() throws {
        let tokenizer = try CLIPTokenizer(vocabulary: bundledVocabulary())
        let tokens = tokenizer.encode(Array(repeating: "dog", count: 200).joined(separator: " "))
        XCTAssertEqual(tokens.count, 77)
        XCTAssertEqual(tokens.first, 49_406)
        XCTAssertEqual(tokens.last, 49_407)
    }

    func testRejectsMalformedVocabulary() {
        XCTAssertThrowsError(try CLIPTokenizer(vocabulary: "not a vocab"))
    }
}
