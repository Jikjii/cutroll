import XCTest
@testable import CutRoll

final class DurationSolverTests: XCTestCase {
    // MARK: - Fixtures

    private func clause(
        _ id: Int,
        _ startMs: Int,
        _ endMs: Int,
        priority: Int = 5,
        role: ClauseRole = .body,
        retake: Bool = false
    ) -> EDLClause {
        EDLClause(
            id: id,
            text: "clause \(id)",
            startMs: startMs,
            endMs: endMs,
            priority: priority,
            role: role,
            isRetake: retake,
            visualQuery: nil
        )
    }

    private func ids(_ clauses: [EDLClause]) -> [Int] { clauses.map(\.id) }

    private func total(_ clauses: [EDLClause]) -> Int { DurationSolver.totalDurationMs(clauses) }

    /// 90 s talk: 3 s hook, 28 × 3 s body clauses with scattered priorities,
    /// 3 s CTA, plus a retake before every 5th body clause.
    private func ninetySecondScript() -> [EDLClause] {
        var clauses: [EDLClause] = []
        var cursor = 0
        var nextId = 0
        func add(_ durationMs: Int, priority: Int, role: ClauseRole, retake: Bool = false) {
            clauses.append(clause(nextId, cursor, cursor + durationMs, priority: priority, role: role, retake: retake))
            nextId += 1
            cursor += durationMs
        }
        add(3000, priority: 10, role: .hook)
        for i in 1...28 {
            if i % 5 == 0 { add(2500, priority: 9, role: .body, retake: true) }
            add(3000, priority: (i * 7) % 10 + 1, role: .body)
        }
        add(3000, priority: 10, role: .cta)
        return clauses
    }

    /// Same shape with uneven clause lengths (1.8–5 s).
    private func unevenScript() -> [EDLClause] {
        var clauses: [EDLClause] = []
        var cursor = 0
        clauses.append(clause(0, cursor, cursor + 2800, priority: 10, role: .hook))
        cursor += 2800
        for i in 1...30 {
            let duration = 1800 + (i * 937) % 3200
            clauses.append(clause(i, cursor, cursor + duration, priority: (i * 3) % 10 + 1, role: .body))
            cursor += duration + 120 // small source gaps between clauses
        }
        clauses.append(clause(31, cursor, cursor + 3200, priority: 10, role: .cta))
        return clauses
    }

    private func assertDropOrderInvariant(
        input: [EDLClause],
        output: [EDLClause],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let timeline = input.filter { !$0.isRetake }.sorted { $0.startMs < $1.startMs }
        let locked = DurationSolver.lockedIndices(timeline, totalMs: total(timeline))
        let keptIds = Set(ids(output))
        let droppable = timeline.indices.filter { !locked.contains($0) && timeline[$0].role == .body }.map { timeline[$0] }
        let dropped = droppable.filter { !keptIds.contains($0.id) }
        let keptDroppable = droppable.filter { keptIds.contains($0.id) }
        if let maxDropped = dropped.map(\.priority).max(), let minKept = keptDroppable.map(\.priority).min() {
            XCTAssertLessThanOrEqual(maxDropped, minKept, "a higher-priority clause was dropped before a lower one", file: file, line: line)
        }
        for index in locked {
            XCTAssertTrue(keptIds.contains(timeline[index].id), "locked clause \(timeline[index].id) was dropped", file: file, line: line)
        }
    }

    private func assertChronological(_ clauses: [EDLClause], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(clauses.map(\.startMs), clauses.map(\.startMs).sorted(), "not chronological", file: file, line: line)
    }

    // MARK: - Retakes

    func testRemovesRetakesEvenWhenAlreadyUnderTarget() {
        let input = [
            clause(0, 0, 2000, priority: 10, role: .hook),
            clause(1, 2000, 4000, priority: 9, retake: true),
            clause(2, 4000, 6000),
            clause(3, 6000, 8000, priority: 10, role: .cta),
        ]
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 60)), [0, 2, 3])
    }

    func testRetakesAreRemovedEvenIfTheyAreHookOrCTA() {
        let input = [
            clause(0, 0, 2000, priority: 10, role: .hook, retake: true),
            clause(1, 2000, 4000, priority: 10, role: .hook),
            clause(2, 4000, 6000),
            clause(3, 6000, 8000, priority: 10, role: .cta, retake: true),
            clause(4, 8000, 10_000, priority: 10, role: .cta),
        ]
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 30)), [1, 2, 4])
    }

    func testAllRetakesYieldsEmptyEdit() {
        let input = [clause(0, 0, 2000, retake: true), clause(1, 2000, 4000, retake: true)]
        XCTAssertTrue(DurationSolver.solve(clauses: input, targetSec: 15).isEmpty)
    }

    func testRetakeTimeDoesNotCountTowardTotal() {
        // 14 s of source, but only 10 s survive retake removal: no trimming needed for 10 s ± 1.5 s.
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 7000, priority: 9, retake: true),
            clause(2, 7000, 9000, priority: 1),
            clause(3, 9000, 11_000, priority: 1),
            clause(4, 11_000, 14_000, priority: 10, role: .cta),
        ]
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 10)), [0, 2, 3, 4])
    }

    func testLockWindowsAreMeasuredAfterRetakeRemoval() {
        // The opening retake disappears, so clause 1 becomes the first 3 s of the edit
        // and is hook-locked despite being priority-1 body.
        let input = [
            clause(0, 0, 5000, priority: 9, retake: true),
            clause(1, 5000, 8000, priority: 1),
            clause(2, 8000, 14_000, priority: 4),
            clause(3, 14_000, 20_000, priority: 6),
            clause(4, 20_000, 23_000, priority: 10, role: .cta),
        ]
        // 18 s after retakes; ceiling 13.5 s → clause 1 is locked, so clause 2 (p4) goes → 12 s.
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 12)), [1, 3, 4])
    }

    // MARK: - Priority ordering

    func testDropsLowestPriorityFirst() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 8000, priority: 5),
            clause(2, 8000, 13_000, priority: 2),
            clause(3, 13_000, 18_000, priority: 8),
            clause(4, 18_000, 21_000, priority: 10, role: .cta),
        ]
        // 21 s; ceiling 16.5 s → dropping clause 2 (p2) lands at 16 s.
        let result = DurationSolver.solve(clauses: input, targetSec: 15)
        XCTAssertEqual(ids(result), [0, 1, 3, 4])
        XCTAssertEqual(total(result), 16_000)
    }

    func testTieOnPriorityDropsLongestFirst() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 6000, priority: 1),    // 3 s
            clause(2, 6000, 12_000, priority: 1),  // 6 s ← longest p1
            clause(3, 12_000, 20_000, priority: 7),
            clause(4, 20_000, 23_000, priority: 10, role: .cta),
        ]
        // 23 s; ceiling 19.5 s → drop the 6 s p1 clause → 17 s.
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 18)), [0, 1, 3, 4])
    }

    func testFullTieDropsLaterClauseFirst() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 7000, priority: 3),
            clause(2, 7000, 11_000, priority: 3),
            clause(3, 11_000, 14_000, priority: 10, role: .cta),
        ]
        // 14 s; ceiling 11.5 s → one 4 s clause must go: the later one.
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 10)), [0, 1, 3])
    }

    func testStopsAsSoonAsWithinCeiling() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 6000, priority: 1),
            clause(2, 6000, 9000, priority: 2),
            clause(3, 9000, 12_000, priority: 3),
            clause(4, 12_000, 15_000, priority: 10, role: .cta),
        ]
        // 15 s; target 12 s ± 1.5 s → ceiling 13.5 s: one drop (p1) is enough.
        let result = DurationSolver.solve(clauses: input, targetSec: 12)
        XCTAssertEqual(ids(result), [0, 2, 3, 4])
        XCTAssertEqual(total(result), 12_000)
    }

    func testTotalExactlyAtCeilingIsNotTrimmed() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 13_500, priority: 1),
            clause(2, 13_500, 16_500, priority: 10, role: .cta),
        ]
        // 16.5 s == 15 s + 1.5 s.
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 15)), [0, 1, 2])
    }

    // MARK: - Hook / CTA locking

    func testBodyClausesInsideFirstThreeSecondsAreLocked() {
        let input = [
            clause(0, 0, 2000, priority: 1),          // edit 0–2 s → hook window
            clause(1, 2000, 3500, priority: 1),       // starts at 2 s → hook window
            clause(2, 3500, 9500, priority: 6),
            clause(3, 9500, 15_500, priority: 7),
            clause(4, 15_500, 18_000, priority: 9),
            clause(5, 18_000, 21_000, priority: 10, role: .cta),
        ]
        // 21 s; ceiling 13.5 s → p1 clauses are locked, so p6 then p7 go → 9 s.
        let result = DurationSolver.solve(clauses: input, targetSec: 12)
        XCTAssertEqual(ids(result), [0, 1, 4, 5])
    }

    func testBodyClausesInsideFinalThreeSecondsAreLocked() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 9000, priority: 5),
            clause(2, 9000, 15_000, priority: 6),
            clause(3, 15_000, 16_500, priority: 1),  // ends inside the last 3 s
            clause(4, 16_500, 18_000, priority: 1),  // ends inside the last 3 s
        ]
        let result = DurationSolver.solve(clauses: input, targetSec: 10)
        XCTAssertEqual(ids(result), [0, 3, 4])
    }

    func testHookAndCTARolesAreLockedOutsideTheirWindows() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 9000, priority: 5),
            clause(2, 9000, 12_000, priority: 1, role: .hook),  // mid-video hook role
            clause(3, 12_000, 18_000, priority: 6),
            clause(4, 18_000, 21_000, priority: 1, role: .cta), // mid-video cta role
            clause(5, 21_000, 27_000, priority: 7),
            clause(6, 27_000, 30_000, priority: 10, role: .cta),
        ]
        // Every body clause goes; the low-priority hook/cta-role clauses never do.
        let result = DurationSolver.solve(clauses: input, targetSec: 10)
        XCTAssertEqual(ids(result), [0, 2, 4, 6])
        XCTAssertEqual(total(result), 12_000) // best effort: still above the 11.5 s ceiling
    }

    func testUnreachableTargetKeepsAllLockedClauses() {
        let input = [
            clause(0, 0, 10_000, priority: 10, role: .hook),
            clause(1, 10_000, 20_000, priority: 5),
            clause(2, 20_000, 30_000, priority: 10, role: .cta),
        ]
        let result = DurationSolver.solve(clauses: input, targetSec: 15)
        XCTAssertEqual(ids(result), [0, 2])
    }

    func testShortEditEntirelyInsideLockWindowsIsUntouched() {
        let input = [
            clause(0, 0, 1500, priority: 1),
            clause(1, 1500, 3000, priority: 1),
            clause(2, 3000, 4500, priority: 1),
        ]
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 0, toleranceMs: 0)), [0, 1, 2])
    }

    // MARK: - Ordering & edge cases

    func testOutputIsChronologicalForUnsortedInput() {
        let input = [
            clause(3, 13_000, 18_000, priority: 8),
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(4, 18_000, 21_000, priority: 10, role: .cta),
            clause(2, 8000, 13_000, priority: 2),
            clause(1, 3000, 8000, priority: 5),
        ]
        let result = DurationSolver.solve(clauses: input, targetSec: 15)
        XCTAssertEqual(ids(result), [0, 1, 3, 4])
        assertChronological(result)
    }

    func testEmptyInputReturnsEmpty() {
        XCTAssertTrue(DurationSolver.solve(clauses: [], targetSec: 30).isEmpty)
    }

    func testZeroTargetDropsEveryUnlockedBodyClause() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 6000, priority: 9),
            clause(2, 6000, 9000, priority: 10),
            clause(3, 9000, 12_000, priority: 8),
            clause(4, 12_000, 15_000, priority: 10, role: .cta),
        ]
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 0, toleranceMs: 0)), [0, 4])
    }

    func testNegativeToleranceIsTreatedAsZero() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 6000, priority: 1),
            clause(2, 6000, 9000, priority: 2),
            clause(3, 9000, 12_000, priority: 3),
            clause(4, 12_000, 15_000, priority: 10, role: .cta),
        ]
        let negative = DurationSolver.solve(clauses: input, targetSec: 12, toleranceMs: -500)
        let zero = DurationSolver.solve(clauses: input, targetSec: 12, toleranceMs: 0)
        XCTAssertEqual(ids(negative), ids(zero))
        XCTAssertEqual(ids(negative), [0, 2, 3, 4])
    }

    func testDefaultToleranceIsFifteenHundredMs() {
        let input = [
            clause(0, 0, 3000, priority: 10, role: .hook),
            clause(1, 3000, 8000, priority: 1),
            clause(2, 8000, 13_400, priority: 9),
            clause(3, 13_400, 16_400, priority: 10, role: .cta),
        ]
        // 16.4 s fits 15 s + 1.5 s with the default tolerance but not with 1 s.
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 15)), [0, 1, 2, 3])
        XCTAssertEqual(ids(DurationSolver.solve(clauses: input, targetSec: 15, toleranceMs: 1000)), [0, 2, 3])
    }

    // MARK: - 15 s / 30 s / 60 s compression

    func testCompressesNinetySecondScriptToEachTargetDuration() {
        let script = ninetySecondScript()
        let hookId = script.first(where: { $0.role == .hook })!.id
        let ctaId = script.first(where: { $0.role == .cta })!.id
        XCTAssertEqual(total(script.filter { !$0.isRetake }), 90_000)

        for target in TargetDuration.allCases {
            let result = DurationSolver.solve(clauses: script, targetSec: target.rawValue)
            let targetMs = target.rawValue * 1000

            XCTAssertLessThanOrEqual(abs(total(result) - targetMs), 1500, "\(target): \(total(result)) ms")
            XCTAssertEqual(total(result), targetMs, "\(target): uniform 3 s clauses should land exactly on target")
            XCTAssertEqual(result.first?.id, hookId, "\(target): hook must open the edit")
            XCTAssertEqual(result.last?.id, ctaId, "\(target): CTA must close the edit")
            XCTAssertFalse(result.contains { $0.isRetake }, "\(target): retake survived")
            assertChronological(result)
            assertDropOrderInvariant(input: script, output: result)
        }
    }

    func testCompressesUnevenScriptUnderEachCeiling() {
        let script = unevenScript()
        for target in TargetDuration.allCases {
            let result = DurationSolver.solve(clauses: script, targetSec: target.rawValue)
            XCTAssertLessThanOrEqual(total(result), target.rawValue * 1000 + 1500, "\(target)")
            XCTAssertGreaterThan(total(result), 0)
            XCTAssertEqual(result.first?.role, .hook)
            XCTAssertEqual(result.last?.role, .cta)
            assertChronological(result)
            assertDropOrderInvariant(input: script, output: result)
        }
    }

    func testLongerTargetsKeepSupersetsOfShorterTargets() {
        let script = ninetySecondScript()
        let s15 = Set(ids(DurationSolver.solve(clauses: script, targetSec: 15)))
        let s30 = Set(ids(DurationSolver.solve(clauses: script, targetSec: 30)))
        let s60 = Set(ids(DurationSolver.solve(clauses: script, targetSec: 60)))
        XCTAssertTrue(s15.isSubset(of: s30))
        XCTAssertTrue(s30.isSubset(of: s60))
    }

    func testSolverIsDeterministic() {
        let script = unevenScript()
        let first = ids(DurationSolver.solve(clauses: script, targetSec: 30))
        for _ in 0..<5 {
            XCTAssertEqual(ids(DurationSolver.solve(clauses: script.shuffled(), targetSec: 30)), first)
        }
    }
}
