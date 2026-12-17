import Foundation
import Observation
import Photos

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
}
