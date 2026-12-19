import Foundation
import CoreGraphics

public actor V2ExportPipeline: V2ExportBridge {
    private let words: [WordToken]
    private let cache: V2MediaCache

    /// Pass DirectRequest.words when available. The response itself only contains clauses.
    public init(words: [WordToken] = []) {
        self.words = words
        self.cache = .shared
    }

    public func exportVideo(
        plan: DirectResponse, voiceoverURL: URL?, talkingHeadURL: URL? = nil,
        pinnedURLs: [URL] = [], words: [WordToken] = [],
        creatorDNA: CreatorDNA? = nil, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        // A talking-head take carries its own narration track.
        guard let audioURL = voiceoverURL ?? talkingHeadURL else { throw VideoExporterError.noMediaTracks }
        progress?(0)
        let files = pinnedURLs.isEmpty ? await cache.prefetch(plan: plan) : [:]
        try Task.checkCancellation()
        progress?(0.1)
        return try await V2MultiTrackCompositor.export(
            plan: plan, voiceoverURL: audioURL, talkingHeadURL: talkingHeadURL,
            pinnedURLs: pinnedURLs, dna: creatorDNA, words: words.isEmpty ? self.words : words,
            files: files, progress: progress
        )
    }

    public func exportCarousel(
        plan: DirectResponse, creatorDNA: CreatorDNA? = nil, targetAspect: String,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [URL] {
        guard let aspect = TargetAspect(rawValue: targetAspect) else {
            throw VideoExporterError.compositionFailed("Expected 4:5 or 9:16")
        }
        return try await exportCarousel(plan: plan, creatorDNA: creatorDNA, targetAspect: aspect, progress: progress)
    }

    public func exportCarousel(
        plan: DirectResponse, creatorDNA: CreatorDNA? = nil, targetAspect: TargetAspect,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [URL] {
        guard !plan.carouselSlides.isEmpty else { throw VideoExporterError.emptyPlan }
        progress?(0)
        let files = await cache.prefetch(plan: plan)
        try Task.checkCancellation()
        return try await V2CarouselExporter.render(
            plan.carouselSlides, dna: creatorDNA, aspect: targetAspect, files: files, progress: progress
        )
    }

    public func saveSlidesToPhotos(_ urls: [URL]) async throws {
        try await V2CarouselExporter.saveSlidesToPhotos(urls)
    }
}

enum V2TimelineMath {
    static let canvas = CGRect(x: 0, y: 0, width: 1080, height: 1920)

    struct Window: Sendable {
        let start: Int
        let end: Int
        let sourceStart: Int
        let beat: EDLBeat?
        let text: String
        var duration: Int { end - start }
    }

    struct IntroShot {
        let window: Window
        let rollIndex: Int? // nil samples the kept talking-head footage
        let availableMs: Int
    }

    static func montage(_ intro: SignatureIntro, head: [Range<Int>], roll: [Range<Int>]) -> [IntroShot] {
        guard intro.enabled, intro.type == .rapidMontage, !head.isEmpty || !roll.isEmpty else { return [] }
        let count = min(10, max(6, intro.clipCount))
        let duration = min(650, max(450, intro.clipDurationMs))
        let rollCount = head.isEmpty ? count : min(count / 2, roll.count)
        let headCount = count - rollCount
        var usedRoll = 0
        return (0..<count).map { index in
            // Spread the matched inserts evenly, even with only one or two matches.
            let useRoll = (index + 1) * rollCount / count > usedRoll
            let ordinal = useRoll ? usedRoll : index - usedRoll
            let slots = useRoll ? rollCount : headCount
            let ranges = useRoll ? roll : head
            let position = (2 * ordinal + 1) * ranges.count
            let divisor = 2 * slots
            let sourceIndex = position / divisor
            let range = ranges[sourceIndex]
            let offset = range.lowerBound + max(0, range.count - duration) * (position % divisor) / divisor
            if useRoll { usedRoll += 1 }
            let window = Window(start: index * duration, end: (index + 1) * duration,
                                sourceStart: offset, beat: nil, text: "")
            return IntroShot(window: window, rollIndex: useRoll ? sourceIndex : nil,
                             availableMs: range.upperBound - offset)
        }
    }

    static func delayed(_ segments: [TimelineSegment], by introMs: Int) -> [TimelineSegment] {
        segments.map {
            TimelineSegment(clauseId: $0.clauseId, text: $0.text, sourceStartMs: $0.sourceStartMs,
                            sourceEndMs: $0.sourceEndMs, compStartMs: $0.compStartMs + introMs)
        }
    }

    static func segments(_ clauses: [EDLClause], durationMs: Int) -> [TimelineSegment] {
        ExportTimeline.makeSegments(clauses: clauses.filter { !$0.isRetake }, sourceDurationMs: durationMs)
    }

    /// The director's beat timestamps use the source clock. Build a gap-free
    /// partition of the edited clock, keeping uncovered speech on the base.
    static func windows(_ beats: [EDLBeat], segments: [TimelineSegment]) -> [Window] {
        let byClause = Dictionary(grouping: beats, by: \.clauseId)
        var result: [Window] = []
        for segment in segments {
            let delta = segment.compStartMs - segment.sourceStartMs
            var cursor = segment.sourceStartMs
            func append(until end: Int, beat: EDLBeat?) {
                guard end > cursor else { return }
                result.append(Window(start: cursor + delta, end: end + delta,
                                     sourceStart: cursor, beat: beat, text: segment.text))
                cursor = end
            }
            let candidates = byClause[segment.clauseId] ?? []
            for beat in candidates.sorted(by: { $0.startMs < $1.startMs }) {
                let end = min(beat.endMs, segment.sourceEndMs)
                guard end > max(cursor, beat.startMs) else { continue }
                append(until: beat.startMs, beat: nil)
                append(until: end, beat: beat)
            }
            append(until: segment.sourceEndMs, beat: nil)
        }
        return result
    }

    static func rects(_ layout: BeatLayout) -> (primary: CGRect, visual: CGRect) {
        switch layout {
        case .fullscreen: return (canvas, canvas)
        case .topOverlay: return (canvas, CGRect(x: 0, y: 0, width: 1080, height: 884))
        case .splitScreen:
            return (CGRect(x: 0, y: 960, width: 1080, height: 960),
                    CGRect(x: 0, y: 0, width: 1080, height: 960))
        case .pipCorner: return (canvas, CGRect(x: 654, y: 156, width: 372, height: 496))
        }
    }

    struct Ramp: Sendable {
        let from: CGAffineTransform
        let to: CGAffineTransform
        let rect: CGRect
    }

    static func ramp(size: CGSize, preferred: CGAffineTransform, rect: CGRect, motion: CameraMotion) -> Ramp {
        let fill = ExportTimeline.aspectFillTransform(naturalSize: size, preferredTransform: preferred,
                                                     renderSize: rect.size)
        func transform(_ zoom: CGFloat, _ pan: CGFloat = 0) -> CGAffineTransform {
            let x = rect.minX + rect.width * ((1 - zoom) / 2 + pan)
            let y = rect.minY + rect.height * (1 - zoom) / 2
            return fill.concatenating(CGAffineTransform(scaleX: zoom, y: zoom))
                .concatenating(CGAffineTransform(translationX: x, y: y))
        }
        let start: CGAffineTransform
        let end: CGAffineTransform
        switch motion {
        case .none: start = transform(1); end = start
        case .punchIn: start = transform(1); end = transform(1.12)
        case .slowZoomIn: start = transform(1); end = transform(1.08)
        case .slowZoomOut: start = transform(1.08); end = transform(1)
        case .panLr: start = transform(1.12, -0.055); end = transform(1.12, 0.055)
        }
        return Ramp(from: start, to: end, rect: rect)
    }
}
