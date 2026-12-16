import Foundation
import Observation

@MainActor @Observable
final class BRollMatcher {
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
            guard let query = clause.visualQuery else { continue }
            try Task.checkCancellation()
            let vector = try await encoder.encode(text: query)
            let hits = await index.search(
                query: vector, topK: 5, minDurationMs: max(1200, clause.durationMs), excluding: usedIds
            )
            guard let first = hits.first else { continue }
            usedIds.insert(first.meta.localIdentifier)
            matches[clause.id] = Selection(clause: clause, query: query, hits: hits)
        }
        selections = matches
        slots = matches.mapValues(\.slot)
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
