import AVFoundation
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

/// Keeps the picker's temporary copies alive across voiceover retries and preview renders.
final class PinnedMovies: Sendable {
    let urls: [URL]
    init(_ urls: [URL]) { self.urls = urls }
    deinit {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

enum PhotosImport {
    case talkingHead(URL)
    case voiceover(PinnedMovies)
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
    let pinned: PinnedMovies?
    /// Clips the director could see (already ranked), reused for 1-tap swaps.
    let candidates: [CandidateClipInput]
    private(set) var plan: DirectResponse
    private(set) var revision = 0

    init(plan: DirectResponse, mode: VideoMode, words: [WordToken], recordingURL: URL,
         candidates: [CandidateClipInput], pinned: PinnedMovies? = nil) {
        self.pinned = pinned
        self.plan = plan
        self.mode = mode
        self.words = words
        self.recordingURL = recordingURL
        self.candidates = pinned == nil ? candidates : []
        if pinned != nil {
            // Preview, feedback and export must agree on the source. Keep the director's
            // timing, caption corrections and sound cues, discarding external artwork.
            setBeats(plan.beats.map { $0.baseVisual(.cameraRoll).withOverlay(nil) })
        }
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
        setBeats(plan.beats.map { $0.id == beat.id ? beat : $0 })
        revision += 1
    }

    private func setBeats(_ beats: [EDLBeat]) {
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

    /// Input URLs are owned PhotosPicker copies. The caller releases the originals
    /// after a join, or transfers them to the returned take / pinned selection.
    nonisolated static func prepareImport(_ urls: [URL]) async throws -> PhotosImport {
        guard (1...10).contains(urls.count) else { throw CutError.message("Choose 1 to 10 videos.") }
        let assets = urls.map { AVURLAsset(url: $0) }
        defer { withExtendedLifetime(assets) {} }
        var videos: [AVAssetTrack] = []
        var audio: [[AVAssetTrack]] = []
        for asset in assets {
            try Task.checkCancellation()
            guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw CutError.message("One of the selected videos couldn’t be read.")
            }
            videos.append(video)
            audio.append(try await asset.loadTracks(withMediaType: .audio))
        }
        guard audio.contains(where: { !$0.isEmpty }) else { return .voiceover(PinnedMovies(urls)) }
        if urls.count == 1 { return .talkingHead(urls[0]) }

        // Normalize each clip's orientation separately. All audio lanes share the
        // video clock, including gaps for silent clips in a mixed selection.
        let composition = AVMutableComposition()
        func lane(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw VideoExporterError.compositionFailed("Couldn’t create import track.") }
            return track
        }
        let picture = try lane(.video)
        let sound = try (0..<(audio.map(\.count).max() ?? 0)).map { _ in try lane(.audio) }
        let render = AVMutableVideoComposition()
        render.renderSize = V2TimelineMath.canvas.size
        render.frameDuration = CMTime(value: 1, timescale: 30)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor = CMTime.zero
        for index in videos.indices {
            try Task.checkCancellation()
            let video = videos[index]
            let (range, size, transform) = try await video.load(.timeRange, .naturalSize, .preferredTransform)
            try picture.insertTimeRange(range, of: video, at: cursor)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: picture)
            layer.setTransform(ExportTimeline.aspectFillTransform(naturalSize: size, preferredTransform: transform,
                                                                  renderSize: render.renderSize), at: cursor)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: range.duration)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            for (i, track) in audio[index].enumerated() {
                let available = try await track.load(.timeRange)
                let start = CMTimeMaximum(range.start, available.start)
                let end = CMTimeMinimum(range.end, available.end)
                if end > start {
                    let overlap = CMTimeRange(start: start, duration: end - start)
                    try sound[i].insertTimeRange(overlap, of: track, at: cursor + (start - range.start))
                }
            }
            cursor = cursor + range.duration
        }
        render.instructions = instructions
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw VideoExporterError.cannotCreateExportSession }
        session.videoComposition = render
        let mix = AVMutableAudioMix()
        mix.inputParameters = sound.map { AVMutableAudioMixInputParameters(track: $0) }
        session.audioMix = mix
        let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        do {
            try await session.export(to: output, as: .mov)
            try Task.checkCancellation()
            return .talkingHead(output)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// The whole Stop → Preview pipeline. Throws only when there is nothing to
    /// edit (no speech) or the director is unreachable; a missing camera roll
    /// or MobileCLIP failure just means the director fills shots itself.
    func direct(recording url: URL, mode: VideoMode, pinned: PinnedMovies? = nil) async throws -> DirectedTake {
        defer { stage = .idle; detail = nil }
        let defaults = store.defaults
        let format: OutputFormat = pinned == nil ? defaults.outputFormat : .video

        stage = .listening
        detail = nil
        let words = try await transcribe(url)
        guard !words.isEmpty else {
            throw CutError.message("Couldn’t hear any words. Try recording again a little closer to the mic.")
        }
        try Task.checkCancellation()

        if pinned == nil { stage = .auditing }
        // Talking Head recordings teach CutRoll the creator's face, in parallel.
        let faceManager = face
        let learnsFace = mode == .talkingHeadBRoll
        async let learnedFace = Self.learnFaceIfNeeded(learnsFace, face: faceManager, recording: url)
        let analyze = learnsFace && format == .video
        async let signals: RetentionSignals? = analyze ? await RetentionSignalExtractor.extract(from: url) : nil
        var candidates: [CandidateClipInput] = []
        if pinned == nil {
            let shortlisted = await shortlist(for: words)
            detail = shortlisted.isEmpty
                ? "No matching clips yet"
                : "\(shortlisted.count) clips shortlisted"
            candidates = await packer.pack(shortlisted)
        }
        _ = await learnedFace
        let retention = await signals
        try Task.checkCancellation()

        stage = .directing
        detail = format == .carousel ? "Laying out slides" : "Cutting beats to your voice"
        try await store.syncPreset(using: client)
        let request = DirectRequest(
            words: words,
            mode: mode.rawValue,
            outputFormat: format,
            templateId: defaults.outputFormat == format ? defaults.templateId : nil,
            creatorDNA: store.activeDNA,
            referenceFaceJPEGBase64: pinned == nil ? face.loadBase64() : nil,
            candidates: candidates, retentionSignals: retention,
            allowAIGeneration: pinned == nil ? nil : false
        )
        let response = try await client.direct(request)
        let counts = response.fulfillmentSummary
        print("[V2] Director response: \(response.clauses.count) clauses, \(response.beats.count) beats "
              + "(camera_roll=\(counts.cameraRollCount), ai_video=\(counts.aiVideoCount), "
              + "stock_video=\(counts.stockCount), meme_clip=\(counts.memeCount), text_card=\(counts.cardCount))")
        try Task.checkCancellation()
        return DirectedTake(plan: response, mode: mode, words: words, recordingURL: url,
                            candidates: candidates, pinned: pinned)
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
