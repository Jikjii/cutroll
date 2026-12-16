import Foundation

struct CLIPTokenizer: Sendable {
    private struct Pair: Hashable, Sendable {
        let left: String
        let right: String
        init(_ left: String, _ right: String) {
            self.left = left
            self.right = right
        }
    }

    private static let mergeCount = 49_406 - 512
    /// Bundled from ios/Resources: the header plus the first `mergeCount`
    /// merges of OpenAI's file, which are the only lines CLIP uses, so text
    /// search works offline. Resolution: app bundle → Application Support
    /// cache → download below.
    private static let filename = "bpe_simple_vocab_16e6.txt"
    // Fallback only: Apple's uncompressed copy of OpenAI's BPE merges.
    private static let downloadURL = URL(string:
        "https://raw.githubusercontent.com/apple/ml-mobileclip/main/ios_app/MobileCLIPExplore/Resources/clip-merges.txt"
    )
    private let byteSymbols: [String]
    private let ids: [String: Int32]
    private let ranks: [Pair: Int]
    private let pattern: NSRegularExpression

    static func load(directory: URL = .applicationSupportDirectory) async throws -> Self {
        let cache = directory.appendingPathComponent(filename)
        for url in [Bundle.main.url(forResource: filename, withExtension: nil), cache].compactMap({ $0 }) {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let tokenizer = try? Self(vocabulary: text) {
                return tokenizer
            }
        }
        guard let downloadURL else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: downloadURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }
        let tokenizer = try Self(vocabulary: text)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: cache, options: .atomic)
        return tokenizer
    }

    init(vocabulary: String) throws {
        // The encoder ID follows insertion order, not the original byte value.
        let printable = Array(33...126) + Array(161...172) + Array(174...255)
        let remaining = (0...255).filter { !printable.contains($0) }
        var symbols = Array(repeating: "", count: 256)
        var ids = [String: Int32]()
        for (i, byte) in (printable + remaining).enumerated() {
            let value = i < printable.count ? byte : 256 + i - printable.count
            let symbol = String(UnicodeScalar(UInt16(value))!)
            symbols[byte] = symbol
            ids[symbol] = Int32(i)
            ids[symbol + "</w>"] = Int32(256 + i)
        }

        let lines = vocabulary.split(maxSplits: Self.mergeCount + 1, whereSeparator: \.isNewline)
        guard lines.first?.contains("#version") == true, lines.count > Self.mergeCount else {
            throw URLError(.cannotDecodeContentData)
        }
        var ranks = [Pair: Int]()
        for (rank, line) in lines.dropFirst().prefix(Self.mergeCount).enumerated() {
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { throw URLError(.cannotDecodeContentData) }
            let pair = Pair(String(parts[0]), String(parts[1]))
            ranks[pair] = rank
            ids[pair.left + pair.right] = Int32(512 + rank)
        }
        guard ranks.count == Self.mergeCount else { throw URLError(.cannotDecodeContentData) }
        byteSymbols = symbols
        self.ids = ids
        self.ranks = ranks
        pattern = try NSRegularExpression(
            pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#
        )
    }

    func encode(_ text: String) -> [Int32] {
        var tokens = [Int32](repeating: 0, count: 77)
        tokens[0] = 49_406
        var position = 1
        let clean = text.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let utf16 = clean as NSString
        for match in pattern.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            let word = utf16.substring(with: match.range)
            let pieces: [Int32]
            switch word {
            case "<|startoftext|>": pieces = [49_406]
            case "<|endoftext|>": pieces = [49_407]
            default: pieces = bpe(word)
            }
            for id in pieces.prefix(76 - position) {
                tokens[position] = id
                position += 1
            }
            if position == 76 { break }
        }
        tokens[position] = 49_407
        return tokens
    }

    private func bpe(_ word: String) -> [Int32] {
        var pieces = word.utf8.map { byteSymbols[Int($0)] }
        guard !pieces.isEmpty else { return [] }
        pieces[pieces.count - 1] += "</w>"
        while pieces.count > 1 {
            var best: Pair?
            var lowest = Int.max
            for i in 1..<pieces.count {
                let pair = Pair(pieces[i - 1], pieces[i])
                if let rank = ranks[pair], rank < lowest {
                    best = pair
                    lowest = rank
                }
            }
            guard let best else { break }
            var merged = [String]()
            var i = 0
            while i < pieces.count {
                if i + 1 < pieces.count, pieces[i] == best.left, pieces[i + 1] == best.right {
                    merged.append(best.left + best.right)
                    i += 2
                } else {
                    merged.append(pieces[i])
                    i += 1
                }
            }
            pieces = merged
        }
        return pieces.compactMap { ids[$0] }
    }
}
