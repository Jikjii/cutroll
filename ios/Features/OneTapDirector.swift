import Foundation
import Observation

/// Where the zero-friction pipeline is, shown live on the Record HUD.
enum OneTapStage: Equatable {
    case idle
    case listening
    case auditing
    case directing

    var title: String {
        switch self {
        case .idle: ""
        case .listening: "Listening…"
        case .auditing: "Auditing camera roll…"
        case .directing: "Directing & filling shots…"
        }
    }

    var step: Int {
        switch self {
        case .idle: 0
        case .listening: 1
        case .auditing: 2
        case .directing: 3
        }
    }
}

/// One directed edit, editable from the Preview screen. Every edit fires a
/// silent feedback event so the creator's DNA keeps learning.
@MainActor @Observable
final class DirectedTake: Hashable {
    nonisolated static func == (lhs: DirectedTake, rhs: DirectedTake) -> Bool { lhs === rhs }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    let mode: VideoMode
    let words: [WordToken]
    let recordingURL: URL
    /// Clips the director could see (already ranked), reused for 1-tap swaps.
    let candidates: [CandidateClipInput]
    private(set) var plan: DirectResponse
    private(set) var revision = 0

    init(plan: DirectResponse, mode: VideoMode, words: [WordToken], recordingURL: URL,
         candidates: [CandidateClipInput]) {
        self.plan = plan
        self.mode = mode
        self.words = words
        self.recordingURL = recordingURL
        self.candidates = candidates
    }

    var voiceoverURL: URL? { mode == .voiceoverBRoll ? recordingURL : nil }
    var talkingHeadURL: URL? { mode == .talkingHeadBRoll ? recordingURL : nil }

    func clause(for beat: EDLBeat) -> EDLClause? {
        plan.clauses.first { $0.id == beat.clauseId }
    }

    func transcript(for beat: EDLBeat) -> String {
        if let copy = beat.cleanedText, !copy.isEmpty { return copy }
        let spoken = words.filter {
            let midpoint = ($0.startMs + $0.endMs) / 2
            return midpoint >= beat.startMs && midpoint < beat.endMs
        }.map(\.text).joined(separator: " ")
        return spoken.isEmpty ? (clause(for: beat)?.text ?? beat.visualPrompt) : spoken
    }

    func candidate(for beat: EDLBeat) -> CandidateClipInput? {
        beat.assetLocalIdentifier.flatMap { id in candidates.first { $0.localIdentifier == id } }
    }

    /// Next shortlisted camera-roll clip not used by any beat.
    func nextCandidate(for beat: EDLBeat) -> CandidateClipInput? {
        let used = Set(plan.beats.compactMap(\.assetLocalIdentifier))
        let start = candidates.firstIndex { $0.localIdentifier == beat.assetLocalIdentifier }.map { $0 + 1 } ?? 0
        let ordered = candidates[start...] + candidates[..<start]
        return ordered.first { !used.contains($0.localIdentifier) }
    }

    func canSwap(_ beat: EDLBeat) -> Bool { nextCandidate(for: beat) != nil }

    /// Swaps the beat's footage for the next unused shortlisted clip.
    /// Returns the beat as it was, for feedback.
    @discardableResult
    func swap(beatId: Int) -> EDLBeat? {
        guard let beat = findBeat(beatId), let next = nextCandidate(for: beat) else { return nil }
        replace(beat.withCameraRoll(next))
        return beat
    }

    @discardableResult
    func removeOverlay(beatId: Int) -> EDLBeat? {
        guard let beat = findBeat(beatId), beat.overlay != nil else { return nil }
        replace(beat.withOverlay(nil))
        return beat
    }

    func hasMeme(_ beat: EDLBeat) -> Bool {
        beat.source == .memeClip || beat.overlay?.type == .memePopup
    }

    /// Drops a meme popup, or restores the base visual.
    @discardableResult
    func rejectMeme(beatId: Int) -> EDLBeat? {
        guard let beat = findBeat(beatId), hasMeme(beat) else { return nil }
        var updated = beat.overlay?.type == .memePopup ? beat.withOverlay(nil) : beat
        if updated.source == .memeClip {
            if mode == .talkingHeadBRoll {
                updated = updated.baseVisual(.talkingHead)
            } else {
                updated = nextCandidate(for: updated).map { updated.withCameraRoll($0) } ?? updated.baseVisual(.backdrop)
            }
        }
        replace(updated)
        return beat
    }

    private func findBeat(_ id: Int) -> EDLBeat? { plan.beats.first { $0.id == id } }

    private func replace(_ beat: EDLBeat) {
        let beats = plan.beats.map { $0.id == beat.id ? beat : $0 }
        plan = DirectResponse(
            version: plan.version, outputFormat: plan.outputFormat, templateId: plan.templateId,
            clauses: plan.clauses, beats: beats, carouselSlides: plan.carouselSlides,
            appliedDNAVersion: plan.appliedDNAVersion,
            retentionReport: plan.retentionReport, eyeAnchor: plan.eyeAnchor, loopCrossfadeMs: plan.loopCrossfadeMs,
            fulfillmentSummary: FulfillmentSummary(
                cameraRollCount: beats.filter { $0.source == .cameraRoll }.count,
                aiVideoCount: beats.filter { $0.source == .aiVideo }.count,
                stockCount: beats.filter { $0.source == .stockVideo }.count,
                memeCount: beats.filter { $0.source == .memeClip || $0.overlay?.type == .memePopup }.count,
                cardCount: beats.filter { $0.source == .textCard }.count,
                estimatedCostUSD: plan.fulfillmentSummary.estimatedCostUSD
            )
        )
        revision += 1
    }
}

extension EDLBeat {
    func withOverlay(_ overlay: BeatOverlay?) -> EDLBeat {
        EDLBeat(id: id, clauseId: clauseId, startMs: startMs, endMs: endMs, source: source, layout: layout,
                motion: motion, sfx: sfx, assetLocalIdentifier: assetLocalIdentifier,
                remoteAssetURL: remoteAssetURL, clipStartMs: clipStartMs, visualPrompt: visualPrompt,
                fallbackQuery: fallbackQuery, overlay: overlay, confidence: confidence, rationale: rationale, cleanedText: cleanedText)
    }

    /// The same beat filled with a camera-roll clip, centered on its middle keyframe.
    func withCameraRoll(_ clip: CandidateClipInput) -> EDLBeat {
        let length = max(0, endMs - startMs)
        let middle = clip.keyframeTimesMs.isEmpty ? clip.durationMs / 2 : clip.keyframeTimesMs[clip.keyframeTimesMs.count / 2]
        let start = max(0, min(clip.durationMs - length, middle - length / 2))
        return EDLBeat(id: id, clauseId: clauseId, startMs: startMs, endMs: endMs, source: .cameraRoll,
                       layout: layout, motion: motion, sfx: sfx, assetLocalIdentifier: clip.localIdentifier,
                       remoteAssetURL: nil, clipStartMs: start, visualPrompt: visualPrompt,
                       fallbackQuery: fallbackQuery, overlay: overlay, confidence: confidence,
                       rationale: "Swapped by creator", cleanedText: cleanedText)
    }

    func baseVisual(_ source: BeatSource) -> EDLBeat {
        EDLBeat(id: id, clauseId: clauseId, startMs: startMs, endMs: endMs, source: source, layout: .fullscreen,
                motion: motion, sfx: sfx, assetLocalIdentifier: nil, remoteAssetURL: nil, clipStartMs: 0,
                visualPrompt: visualPrompt, fallbackQuery: fallbackQuery, overlay: overlay,
                confidence: confidence, rationale: rationale, cleanedText: cleanedText)
    }
}

/// Runs Stop → transcript → MobileCLIP shortlist → contact strips → `/v2/direct`,
/// and owns the creator's profile, catalog and silent feedback loop.
@MainActor @Observable
final class OneTapDirector {
    private(set) var stage: OneTapStage = .idle
    private(set) var detail: String?
    var isWorking: Bool { stage != .idle }

    let store: CreatorDNAStore
    let client: CutRollV2Client
    let face: ReferenceFaceManager
    private let index: VectorIndex
    private let encoder: MobileCLIPEncoder
    private let packer: ContactStripPacker
    private let transcribe: @Sendable (URL) async throws -> [WordToken]
    @ObservationIgnored private var catalogTask: Task<Void, Never>?

    init(
        index: VectorIndex,
        encoder: MobileCLIPEncoder,
        store: CreatorDNAStore,
        client: CutRollV2Client = CutRollV2Client(),
        face: ReferenceFaceManager = ReferenceFaceManager(),
        packer: ContactStripPacker = ContactStripPacker(),
        transcribe: @escaping @Sendable (URL) async throws -> [WordToken] = { try await LocalTranscriber().transcribe(url: $0) }
    ) {
        self.index = index
        self.encoder = encoder
        self.store = store
        self.client = client
        self.face = face
        self.packer = packer
        self.transcribe = transcribe
    }

    /// The whole Stop → Preview pipeline. Throws only when there is nothing to
    /// edit (no speech) or the director is unreachable; a missing camera roll
    /// or MobileCLIP failure just means the director fills shots itself.
    func direct(recording url: URL, mode: VideoMode) async throws -> DirectedTake {
        defer { stage = .idle; detail = nil }
        let defaults = store.defaults

        stage = .listening
        detail = nil
        let words = try await transcribe(url)
        guard !words.isEmpty else {
            throw CutError.message("Couldn’t hear any words. Try recording again a little closer to the mic.")
        }
        try Task.checkCancellation()

        stage = .auditing
        // Talking Head recordings teach CutRoll the creator's face, in parallel.
        let faceManager = face
        let learnsFace = mode == .talkingHeadBRoll
        async let learnedFace = Self.learnFaceIfNeeded(learnsFace, face: faceManager, recording: url)
        let analyze = learnsFace && defaults.outputFormat == .video
        async let signals: RetentionSignals? = analyze ? await RetentionSignalExtractor.extract(from: url) : nil
        let shortlisted = await shortlist(for: words)
        detail = shortlisted.isEmpty
            ? "No matching clips yet"
            : "\(shortlisted.count) clips shortlisted"
        let candidates = await packer.pack(shortlisted)
        _ = await learnedFace
        let retention = await signals
        try Task.checkCancellation()

        stage = .directing
        detail = defaults.outputFormat == .carousel ? "Laying out slides" : "Cutting beats to your voice"
        try await store.syncPreset(using: client)
        let request = DirectRequest(
            words: words,
            mode: mode.rawValue,
            outputFormat: defaults.outputFormat,
            templateId: defaults.templateId,
            creatorDNA: store.activeDNA,
            referenceFaceJPEGBase64: face.loadBase64(),
            candidates: candidates, retentionSignals: retention
        )
        let response = try await client.direct(request)
        let counts = response.fulfillmentSummary
        print("[V2] Director response: \(response.clauses.count) clauses, \(response.beats.count) beats "
              + "(camera_roll=\(counts.cameraRollCount), ai_video=\(counts.aiVideoCount), "
              + "stock_video=\(counts.stockCount), meme_clip=\(counts.memeCount), text_card=\(counts.cardCount))")
        try Task.checkCancellation()
        return DirectedTake(plan: response, mode: mode, words: words, recordingURL: url, candidates: candidates)
    }

    private nonisolated static func learnFaceIfNeeded(
        _ enabled: Bool, face: ReferenceFaceManager, recording url: URL
    ) async -> Bool {
        guard enabled else { return false }
        return await face.learn(fromRecording: url)
    }

    private func shortlist(for words: [WordToken]) async -> [ShortlistCandidate] {
        guard await index.count > 0 else { return [] }
        let transcript = words.map(\.text).joined(separator: " ")
        let matcher = BRollMatcher(encoder: encoder, index: index)
        do {
            return try await matcher.shortlistCandidates(for: transcript, queries: [], maxCandidates: 20)
        } catch {
            print("[ONE-TAP] Shortlist unavailable: \(error)")
            return []
        }
    }

    // MARK: - Catalog & DNA

    /// Refreshes templates and starter vibes in the background when stale.
    func refreshCatalog(force: Bool = false) {
        guard catalogTask == nil, force || store.templatesAreStale() || store.presets.isEmpty else { return }
        let client = client
        catalogTask = Task {
            defer { catalogTask = nil }
            async let templates = try? client.fetchTemplates(format: nil)
            async let presets = try? client.fetchPresets()
            if let templates = await templates, !templates.isEmpty { store.cacheTemplates(templates) }
            if let presets = await presets, !presets.isEmpty { store.cachePresets(presets) }
        }
    }

    func analyzeStyle(frames: [String], transcripts: [String], notes: String?) async throws {
        let request = AnalyzeProfileRequest(
            profileId: store.profileId,
            displayName: store.activeDNA?.displayName ?? "My style",
            referenceFramesJPEGBase64: frames,
            referenceTranscripts: transcripts,
            styleNotes: notes
        )
        let response = try await client.analyzeProfile(request)
        store.setActiveDNA(response.dna)
    }

    /// Fire-and-forget taste signal. Failures are silent by design.
    func sendFeedback(
        _ type: FeedbackEventType,
        beat: EDLBeat? = nil,
        source: BeatSource? = nil,
        overlayType: OverlayType? = nil,
        memeId: String? = nil,
        templateId: String? = nil,
        notes: String? = nil
    ) {
        let client = client
        let store = store
        Task {
            do {
                try await store.sendFeedback(type, beat: beat, source: source, overlayType: overlayType,
                                             memeId: memeId, templateId: templateId, notes: notes, using: client)
            } catch {
                print("[ONE-TAP] feedback \(type.rawValue) not delivered: \(error.localizedDescription)")
            }
        }
    }
}
