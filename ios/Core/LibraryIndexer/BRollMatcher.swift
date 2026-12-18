import Foundation
import Observation
import Photos

/// A camera-roll clip MobileCLIP considers relevant to the recording. Up to
/// ~20 of these are packed into contact strips for the v2 director.
public struct ShortlistCandidate: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { localIdentifier }

    public let localIdentifier: String
    public let durationMs: Int
    public let aspectRatio: Double
    public let keyframeTimesMs: [Int]
    public let hasLocation: Bool
    public let createdAt: Double
    /// Best raw MobileCLIP cosine similarity over all queries.
    public let similarity: Float
    /// `similarity` plus the small location boost; the ranking key.
    public let score: Double

    public init(
        localIdentifier: String,
        durationMs: Int,
        aspectRatio: Double,
        keyframeTimesMs: [Int],
        hasLocation: Bool,
        createdAt: Double,
        similarity: Float,
        score: Double
    ) {
        self.localIdentifier = localIdentifier
        self.durationMs = durationMs
        self.aspectRatio = aspectRatio
        self.keyframeTimesMs = keyframeTimesMs
        self.hasLocation = hasLocation
        self.createdAt = createdAt
        self.similarity = similarity
        self.score = score
    }
}

@MainActor @Observable
final class BRollMatcher {
    static let minSimilarityScore: Float = 0.22

    private struct Selection {
        let clause: EDLClause
        let query: String
        let hits: [ClipSearchHit]
        var position = 0

        var slot: ResolvedBRollSlot {
            let hit = hits[position]
            let length = clause.durationMs
            let start = min(hit.meta.durationMs - length, hit.meta.keyframeTimeMs - length / 2)
            return ResolvedBRollSlot(
                clauseId: clause.id, assetLocalIdentifier: hit.meta.localIdentifier,
                clipStartMs: max(0, start), durationMs: length,
                similarityScore: hit.score, query: query
            )
        }
    }

    private let encoder: MobileCLIPEncoder
    private let index: VectorIndex
    private var selections: [Int: Selection] = [:]
    private(set) var slots: [Int: ResolvedBRollSlot] = [:]

    init(encoder: MobileCLIPEncoder, index: VectorIndex) {
        self.encoder = encoder
        self.index = index
    }

    func match(keptClauses: [EDLClause]) async throws {
        var matches = [Int: Selection]()
        var usedIds = Set<String>()
        for clause in keptClauses where !clause.isRetake {
            let header = "[CLIP MATCH AUDIT] clause=\(clause.id) durationMs=\(clause.durationMs)"
            guard let query = clause.visualQuery else {
                print("\(header) NO visualQuery")
                continue
            }
            try Task.checkCancellation()
            let vector = try await encoder.encode(text: query)
            let minDurationMs = max(1200, clause.durationMs)
            let hits = await index.search(
                query: vector, topK: 5, minDurationMs: minDurationMs, excluding: usedIds
            )
            let audit = "\(header) visualQuery=\(query.debugDescription)"
            guard let first = hits.first else {
                print("\(audit)\n  NO HITS minDurationMs=\(minDurationMs)")
                continue
            }
            let details = await Self.auditHits(hits, threshold: Self.minSimilarityScore)
            print("\(audit)\n\(details)")
            usedIds.insert(first.meta.localIdentifier)
            matches[clause.id] = Selection(clause: clause, query: query, hits: hits)
        }
        selections = matches
        slots = matches.mapValues(\.slot)
    }

    private nonisolated static func auditHits(_ hits: [ClipSearchHit], threshold: Float) async -> String {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: hits.map(\.meta.localIdentifier), options: nil)
        var filenames = [String: String]()
        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            filenames[asset.localIdentifier] = PHAssetResource.assetResources(for: asset).first?.originalFilename
        }
        return hits.enumerated().map { offset, hit in
            let flag = hit.score >= threshold ? "[OK ]" : "[LOW]"
            let score = String(format: "%.4f", hit.score)
            let filename = filenames[hit.meta.localIdentifier] ?? "<filename unavailable>"
            return "  #\(offset + 1) \(flag) cosine=\(score) durationMs=\(hit.meta.durationMs) \(filename)"
        }.joined(separator: "\n")
    }

    private func nextPosition(_ id: Int) -> Int? {
        guard let selection = selections[id] else { return nil }
        let used = Set(slots.values.map(\.assetLocalIdentifier))
        for offset in 1..<selection.hits.count {
            let position = (selection.position + offset) % selection.hits.count
            if !used.contains(selection.hits[position].meta.localIdentifier) { return position }
        }
        return nil
    }

    func canSwap(clauseId: Int) -> Bool { nextPosition(clauseId) != nil }

    @discardableResult
    func swapSlot(clauseId: Int) -> ResolvedBRollSlot? {
        guard let position = nextPosition(clauseId),
              var selection = selections[clauseId] else { return nil }
        selection.position = position
        selections[clauseId] = selection
        let slot = selection.slot
        slots[clauseId] = slot
        return slot
    }

    func removeSlot(clauseId: Int) {
        slots.removeValue(forKey: clauseId)
        selections.removeValue(forKey: clauseId)
    }

    // MARK: - v2 shortlist

    /// Soft boost for clips with a GPS location, so real filmed footage wins ties
    /// against screenshots-as-video, downloads and edits.
    nonisolated static let locationBoost: Double = 0.015
    nonisolated static let shortlistMinDurationMs = 1000

    /// Local MobileCLIP shortlist for the v2 director: encodes each query,
    /// searches the index, and returns up to `maxCandidates` unique clips ranked
    /// by similarity. Without `queries`, they are derived from `transcript`.
    func shortlistCandidates(
        for transcript: String,
        queries: [String],
        maxCandidates: Int = 20
    ) async throws -> [ShortlistCandidate] {
        var texts = queries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if texts.isEmpty { texts = Self.shortlistQueries(from: transcript) }
        guard maxCandidates > 0, !texts.isEmpty, await index.count > 0 else { return [] }
        var hitsPerQuery = [[ClipSearchHit]]()
        for text in texts {
            try Task.checkCancellation()
            let vector = try await encoder.encode(text: text)
            hitsPerQuery.append(await index.search(
                query: vector, topK: maxCandidates, minDurationMs: Self.shortlistMinDurationMs
            ))
        }
        let ranked = Self.rankShortlist(hitsPerQuery, maxCandidates: maxCandidates)
        print("[SHORTLIST] \(texts.count) queries -> \(ranked.count) unique candidates")
        return ranked
    }

    /// Merges per-query hits into one deduplicated shortlist. Every query's best
    /// clip is guaranteed a place (so each part of the story has coverage); the
    /// remaining slots go to the highest scores overall. Results are ordered by
    /// score, then newest first.
    nonisolated static func rankShortlist(
        _ hitsPerQuery: [[ClipSearchHit]],
        maxCandidates: Int = 20,
        locationBoost: Double = BRollMatcher.locationBoost
    ) -> [ShortlistCandidate] {
        guard maxCandidates > 0 else { return [] }
        var best = [String: ShortlistCandidate]()
        for hits in hitsPerQuery {
            for hit in hits {
                let meta = hit.meta
                let hasLocation = meta.hasLocation ?? false
                let candidate = ShortlistCandidate(
                    localIdentifier: meta.localIdentifier,
                    durationMs: meta.durationMs,
                    aspectRatio: Double(meta.aspectRatio),
                    keyframeTimesMs: meta.keyframeTimesMs ?? KeyframeSampling.times(durationMs: meta.durationMs),
                    hasLocation: hasLocation,
                    createdAt: meta.createdAt,
                    similarity: hit.score,
                    score: Double(hit.score) + (hasLocation ? locationBoost : 0)
                )
                if let existing = best[meta.localIdentifier], existing.score >= candidate.score { continue }
                best[meta.localIdentifier] = candidate
            }
        }
        let ordered: (ShortlistCandidate, ShortlistCandidate) -> Bool = { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.localIdentifier < rhs.localIdentifier
        }
        var chosen = [String]()
        var seen = Set<String>()
        for hits in hitsPerQuery {
            guard chosen.count < maxCandidates else { break }
            let top = hits.compactMap { best[$0.meta.localIdentifier] }.sorted(by: ordered).first
            if let top, seen.insert(top.localIdentifier).inserted { chosen.append(top.localIdentifier) }
        }
        for candidate in best.values.sorted(by: ordered) where chosen.count < maxCandidates {
            if seen.insert(candidate.localIdentifier).inserted { chosen.append(candidate.localIdentifier) }
        }
        return chosen.compactMap { best[$0] }.sorted(by: ordered)
    }

    /// Splits a transcript into short visual queries (sentences, or ~12-word
    /// chunks for run-on speech). MobileCLIP's text encoder only sees 77 tokens.
    nonisolated static func shortlistQueries(from transcript: String, maxQueries: Int = 8) -> [String] {
        var sentences = [String]()
        var current = [String]()
        for word in transcript.split(whereSeparator: \.isWhitespace).map(String.init) {
            current.append(word)
            let endsSentence = word.last.map { ".!?;".contains($0) } ?? false
            if endsSentence || current.count >= 12 {
                sentences.append(current.joined(separator: " "))
                current = []
            }
        }
        if !current.isEmpty { sentences.append(current.joined(separator: " ")) }
        let queries = sentences
            .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) }
            .filter { $0.split(separator: " ").count >= 2 }
        guard queries.count > maxQueries, maxQueries > 0 else { return queries }
        // Sample evenly so the end of a long story is represented too.
        let step = Double(queries.count) / Double(maxQueries)
        return (0..<maxQueries).map { queries[Int(Double($0) * step)] }
    }
}
