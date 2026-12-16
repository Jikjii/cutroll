import CoreGraphics
import Foundation

/// One kept clause placed on the output (composition) timeline.
struct TimelineSegment: Equatable, Sendable {
    let clauseId: Int
    let text: String
    let sourceStartMs: Int
    let sourceEndMs: Int
    let compStartMs: Int

    var durationMs: Int { sourceEndMs - sourceStartMs }
    var compEndMs: Int { compStartMs + durationMs }
}

/// A sub-window of a segment that a B-roll slot should cover.
struct BRollWindow: Equatable, Sendable {
    let slotIndex: Int
    let compStartMs: Int
    let compEndMs: Int

    var durationMs: Int { compEndMs - compStartMs }
}

/// A caption word on the output timeline.
struct TimedCaptionWord: Equatable, Sendable {
    let text: String
    let startMs: Int
    let endMs: Int
}

/// A group of words shown together on screen.
struct CaptionPage: Equatable, Sendable {
    let words: [TimedCaptionWord]
    let startMs: Int
    let endMs: Int

    var text: String { words.map(\.text).joined(separator: " ") }
}

/// Pure timeline math shared by the exporter and its tests.
enum ExportTimeline {
    // MARK: Segments

    /// Lays clauses end to end in plan order, clamped to the source media.
    static func makeSegments(clauses: [EDLClause], sourceDurationMs: Int) -> [TimelineSegment] {
        var segments: [TimelineSegment] = []
        var cursor = 0
        for clause in clauses {
            let start = min(max(0, clause.startMs), sourceDurationMs)
            let end = min(max(start, clause.endMs), sourceDurationMs)
            guard end > start else { continue }
            segments.append(TimelineSegment(
                clauseId: clause.id,
                text: clause.text,
                sourceStartMs: start,
                sourceEndMs: end,
                compStartMs: cursor
            ))
            cursor += end - start
        }
        return segments
    }

    // MARK: B-roll windows

    /// Maps each slot to the exact output window of its clause. When several
    /// slots target the same clause, the clause window is split evenly between
    /// them in plan order. Slots whose clause was not kept are ignored.
    static func brollWindows(slots: [ResolvedBRollSlot], segments: [TimelineSegment]) -> [BRollWindow] {
        var slotIndicesByClause: [Int: [Int]] = [:]
        for (index, slot) in slots.enumerated() {
            slotIndicesByClause[slot.clauseId, default: []].append(index)
        }

        var windows: [BRollWindow] = []
        var usedClauses = Set<Int>()
        for segment in segments {
            guard let indices = slotIndicesByClause[segment.clauseId], usedClauses.insert(segment.clauseId).inserted else {
                continue
            }
            let count = indices.count
            for (k, slotIndex) in indices.enumerated() {
                let start = segment.compStartMs + segment.durationMs * k / count
                let end = segment.compStartMs + segment.durationMs * (k + 1) / count
                guard end > start else { continue }
                windows.append(BRollWindow(slotIndex: slotIndex, compStartMs: start, compEndMs: end))
            }
        }
        return windows
    }

    /// Source range (ms) to read from a B-roll asset so it fills `windowMs`.
    /// Prefers the slot's requested start; slides earlier if the clip would run
    /// out; if the whole asset is too short it returns the full asset and the
    /// caller time-stretches it (`needsStretch == true`).
    static func brollSourceRange(
        requestedStartMs: Int,
        windowMs: Int,
        assetDurationMs: Int
    ) -> (startMs: Int, durationMs: Int, needsStretch: Bool) {
        guard assetDurationMs > 0, windowMs > 0 else { return (0, 0, false) }
        if assetDurationMs < windowMs {
            return (0, assetDurationMs, true)
        }
        let start = min(max(0, requestedStartMs), assetDurationMs - windowMs)
        return (start, windowMs, false)
    }

    // MARK: Geometry

    /// Transform that orients a track (via `preferredTransform`) and then
    /// aspect-fills it into `renderSize`, centered (center crop).
    static func aspectFillTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return .identity }
        let oriented = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = abs(oriented.width)
        let height = abs(oriented.height)
        guard width > 0, height > 0 else { return .identity }

        // Normalize so the oriented frame starts at the origin.
        let normalize = preferredTransform.concatenating(
            CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY)
        )
        let scale = max(renderSize.width / width, renderSize.height / height)
        let scaledWidth = width * scale
        let scaledHeight = height * scale
        let tx = (renderSize.width - scaledWidth) / 2
        let ty = (renderSize.height - scaledHeight) / 2
        return normalize
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
    }

    // MARK: Caption words

    /// Places transcript words on the output timeline. A word belongs to the
    /// segment that contains its midpoint. Segments with no transcript words
    /// fall back to evenly-estimated timings from the clause text.
    static func captionWords(segments: [TimelineSegment], transcript: [WordToken]) -> [TimedCaptionWord] {
        let sortedWords = transcript.sorted { ($0.startMs, $0.id) < ($1.startMs, $1.id) }
        var result: [TimedCaptionWord] = []

        for segment in segments {
            let inSegment = sortedWords.filter {
                let mid = ($0.startMs + max($0.startMs, $0.endMs)) / 2
                return mid >= segment.sourceStartMs && mid < segment.sourceEndMs
            }
            if inSegment.isEmpty {
                result.append(contentsOf: estimatedWords(for: segment))
                continue
            }
            for word in inSegment {
                let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let s = min(max(word.startMs, segment.sourceStartMs), segment.sourceEndMs)
                let e = min(max(word.endMs, s), segment.sourceEndMs)
                let compStart = segment.compStartMs + (s - segment.sourceStartMs)
                let compEnd = max(compStart + 1, segment.compStartMs + (e - segment.sourceStartMs))
                result.append(TimedCaptionWord(text: text, startMs: compStart, endMs: min(compEnd, segment.compEndMs)))
            }
        }
        return result
    }

    /// Spreads the clause text across the segment, weighted by word length.
    static func estimatedWords(for segment: TimelineSegment) -> [TimedCaptionWord] {
        let words = segment.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, segment.durationMs > 0 else { return [] }
        let weights = words.map { max(1, $0.count) }
        let totalWeight = weights.reduce(0, +)
        var result: [TimedCaptionWord] = []
        var consumed = 0
        for (word, weight) in zip(words, weights) {
            let start = segment.compStartMs + segment.durationMs * consumed / totalWeight
            consumed += weight
            let end = segment.compStartMs + segment.durationMs * consumed / totalWeight
            result.append(TimedCaptionWord(text: word, startMs: start, endMs: max(end, start + 1)))
        }
        return result
    }

    // MARK: Caption pages

    struct PagingRules: Equatable {
        let maxWords: Int
        let maxCharacters: Int
        /// A silence longer than this between words starts a new page.
        let breakGapMs: Int
        /// Pages linger this long after their last word when nothing follows.
        let holdMs: Int
        /// Gaps up to this size are closed so captions do not flicker.
        let bridgeGapMs: Int
    }

    static func pagingRules(for preset: CaptionPreset) -> PagingRules {
        switch preset {
        case .cleanBold:
            return PagingRules(maxWords: 3, maxCharacters: 18, breakGapMs: 600, holdMs: 200, bridgeGapMs: 400)
        case .highlightPop:
            return PagingRules(maxWords: 3, maxCharacters: 20, breakGapMs: 600, holdMs: 200, bridgeGapMs: 400)
        case .minimalSub:
            return PagingRules(maxWords: 7, maxCharacters: 32, breakGapMs: 800, holdMs: 300, bridgeGapMs: 500)
        }
    }

    static func pages(words: [TimedCaptionWord], preset: CaptionPreset, totalMs: Int) -> [CaptionPage] {
        let rules = pagingRules(for: preset)
        var groups: [[TimedCaptionWord]] = []
        var current: [TimedCaptionWord] = []
        var currentChars = 0

        for word in words {
            if let last = current.last {
                let gap = word.startMs - last.endMs
                let projected = currentChars + 1 + word.text.count
                let sentenceEnded = last.text.last.map { ".!?".contains($0) } ?? false
                if current.count >= rules.maxWords || projected > rules.maxCharacters
                    || gap > rules.breakGapMs || sentenceEnded {
                    groups.append(current)
                    current = []
                    currentChars = 0
                }
            }
            currentChars += (current.isEmpty ? 0 : 1) + word.text.count
            current.append(word)
        }
        if !current.isEmpty { groups.append(current) }

        var pages: [CaptionPage] = []
        for (index, group) in groups.enumerated() {
            guard let first = group.first, let last = group.last else { continue }
            let start = max(first.startMs, pages.last?.endMs ?? 0)
            var end = last.endMs
            if index + 1 < groups.count, let nextStart = groups[index + 1].first?.startMs {
                end = nextStart - end <= rules.bridgeGapMs ? nextStart : min(nextStart, end + rules.holdMs)
            } else {
                end = min(max(end, totalMs), end + rules.holdMs)
            }
            end = min(max(end, start + 1), max(totalMs, start + 1))
            pages.append(CaptionPage(words: group, startMs: start, endMs: end))
        }
        return pages
    }
}
