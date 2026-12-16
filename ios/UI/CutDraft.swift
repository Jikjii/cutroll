import Foundation
import Observation

@MainActor @Observable
final class CutDraft: Hashable {
    nonisolated static func == (lhs: CutDraft, rhs: CutDraft) -> Bool { lhs === rhs }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    let source: URL
    let matcher: BRollMatcher
    let clauses: [EDLClause]
    private let mode: VideoMode
    private let targetSec: Int
    private let preset: CaptionPreset
    private let transcript: [Int: [WordToken]]
    private var deleted = Set<Int>()
    private(set) var revision = 0

    init(source: URL, mode: VideoMode, targetSec: Int, preset: CaptionPreset,
         clauses: [EDLClause], words: [WordToken], matcher: BRollMatcher) {
        self.source = source
        self.mode = mode
        self.targetSec = targetSec
        self.preset = preset
        self.clauses = clauses
        self.matcher = matcher
        transcript = Dictionary(uniqueKeysWithValues: clauses.map { clause in
            let tokens = words.filter { $0.startMs >= clause.startMs && $0.startMs < clause.endMs }
            return (clause.id, tokens)
        })
    }

    func words(for clause: EDLClause) -> [WordToken] {
        (transcript[clause.id] ?? []).filter { !deleted.contains($0.id) }
    }

    var keptWords: [WordToken] { clauses.flatMap { words(for: $0) } }

    func delete(_ word: WordToken, in clause: EDLClause) {
        deleted.insert(word.id)
        if words(for: clause).isEmpty { matcher.removeSlot(clauseId: clause.id) }
        revision += 1
    }

    func swap(_ clause: EDLClause) {
        if matcher.swapSlot(clauseId: clause.id) != nil { revision += 1 }
    }

    var plan: FinalRenderPlan {
        var kept = [EDLClause]()
        var slots = [ResolvedBRollSlot]()
        let originalIDs = Set(clauses.map(\.id))
        var nextID = -1
        for clause in clauses {
            let tokens = transcript[clause.id] ?? []
            let slot = matcher.slots[clause.id]
            if !tokens.contains(where: { deleted.contains($0.id) }) {
                kept.append(clause)
                if let slot { slots.append(slot) }
                continue
            }
            // A deleted word in the middle requires two source ranges. Assign
            // independent IDs to the runs and keep the same B-roll playing across the cut.
            var offset = 0
            for run in tokens.split(whereSeparator: { deleted.contains($0.id) }) {
                guard let first = run.first, let last = run.last else { continue }
                while originalIDs.contains(nextID) { nextID -= 1 }
                let id = nextID
                nextID -= 1
                let segment = EDLClause(
                    id: id, text: run.map(\.text).joined(separator: " "),
                    startMs: first.startMs, endMs: min(last.endMs, clause.endMs),
                    priority: clause.priority, role: clause.role, isRetake: false, visualQuery: clause.visualQuery
                )
                guard segment.durationMs > 0 else { continue }
                kept.append(segment)
                if let slot {
                    slots.append(ResolvedBRollSlot(
                        clauseId: id, assetLocalIdentifier: slot.assetLocalIdentifier,
                        clipStartMs: slot.clipStartMs + offset, durationMs: segment.durationMs,
                        similarityScore: slot.similarityScore, query: slot.query
                    ))
                    offset += segment.durationMs
                }
            }
        }
        return FinalRenderPlan(mode: mode, targetSec: targetSec, captionPreset: preset,
                               keptClauses: kept, brollSlots: slots, sourceMediaURL: source)
    }
}
