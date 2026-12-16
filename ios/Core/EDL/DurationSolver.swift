import Foundation

/// Deterministically trims an EDL to a target runtime.
///
/// Rules, in order:
/// 1. Every clause with `isRetake == true` is removed.
/// 2. The remaining clauses are put in chronological order and laid end to end
///    (that is how the exporter concatenates them). A clause is **locked** when
///    - its role is `.hook`, or it starts inside the first `hookWindowMs` of that edit, or
///    - its role is `.cta`, or it ends inside the final `ctaWindowMs` of that edit.
/// 3. While the total exceeds `targetSec * 1000 + toleranceMs`, the unlocked `.body`
///    clause with the lowest `priority` (1 = fluff, 10 = essential) is dropped.
///    Ties go to the longest clause, then to the later clause.
/// 4. The survivors are returned in chronological order.
///
/// If only locked clauses remain and the edit is still too long, the solver
/// stops there: hooks and CTAs are never sacrificed.
public enum DurationSolver {
    public static let hookWindowMs = 3_000
    public static let ctaWindowMs = 3_000

    public static func solve(clauses: [EDLClause], targetSec: Int, toleranceMs: Int = 1500) -> [EDLClause] {
        let ceilingMs = max(0, targetSec) * 1000 + max(0, toleranceMs)

        // 1. Retakes out, then chronological order (stable on equal timestamps).
        let timeline = clauses
            .enumerated()
            .filter { !$0.element.isRetake }
            .sorted { lhs, rhs in
                (lhs.element.startMs, lhs.element.endMs, lhs.offset) < (rhs.element.startMs, rhs.element.endMs, rhs.offset)
            }
            .map(\.element)
        guard !timeline.isEmpty else { return [] }

        // 2. Lock hook / CTA clauses on the concatenated (edited) timeline.
        var total = totalDurationMs(timeline)
        let locked = lockedIndices(timeline, totalMs: total)

        // 3. Drop lowest-priority unlocked body clauses until within the ceiling.
        var dropped = Set<Int>()
        while total > ceilingMs {
            let victim = timeline.indices
                .filter { !locked.contains($0) && !dropped.contains($0) && timeline[$0].role == .body }
                .min { a, b in isDroppedBefore(timeline[a], a, timeline[b], b) }
            guard let victim else { break }
            dropped.insert(victim)
            total -= timeline[victim].durationMs
        }

        // 4. Chronological survivors.
        return timeline.indices.filter { !dropped.contains($0) }.map { timeline[$0] }
    }

    /// Sum of clause durations (the runtime of the clauses played back to back).
    public static func totalDurationMs(_ clauses: [EDLClause]) -> Int {
        clauses.reduce(0) { $0 + $1.durationMs }
    }

    /// Indices (into a chronological, retake-free list) that the solver will never drop.
    static func lockedIndices(_ timeline: [EDLClause], totalMs: Int) -> Set<Int> {
        var locked = Set<Int>()
        var cursor = 0
        for (index, clause) in timeline.enumerated() {
            let editStart = cursor
            let editEnd = cursor + clause.durationMs
            cursor = editEnd

            let isHook = clause.role == .hook || editStart < hookWindowMs
            let isCTA = clause.role == .cta || editEnd > totalMs - ctaWindowMs
            if isHook || isCTA { locked.insert(index) }
        }
        return locked
    }

    /// Drop ordering: lowest priority first, then longest, then latest.
    private static func isDroppedBefore(_ a: EDLClause, _ ai: Int, _ b: EDLClause, _ bi: Int) -> Bool {
        if a.priority != b.priority { return a.priority < b.priority }
        if a.durationMs != b.durationMs { return a.durationMs > b.durationMs }
        return ai > bi
    }
}
