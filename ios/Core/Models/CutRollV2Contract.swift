import Foundation

// Use the default JSON coding strategies. Nested WordToken and EDLClause
// retain their original camelCase keys.

// MARK: - Wire values

public enum OutputFormat: String, Codable, Sendable, Equatable, CaseIterable {
    case video
    case carousel
}

public enum CutEnergy: String, Codable, Sendable, Equatable, CaseIterable {
    case calm
    case balanced
    case fast
    case hyper
}

public enum HumorStyle: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case dryDeadpan = "dry_deadpan"
    case chaoticStorytime = "chaotic_storytime"
    case founderDirect = "founder_direct"
    case luxuryMinimal = "luxury_minimal"
    case memeHeavy = "meme_heavy"
}

public enum CaptionStyle: String, Codable, Sendable, Equatable, CaseIterable {
    case cleanBold = "clean_bold"
    case editorialSerif = "editorial_serif"
    case kineticPop = "kinetic_pop"
    case minimalSub = "minimal_sub"
    case custom
}

public enum BeatSource: String, Codable, Sendable, Equatable, CaseIterable {
    case cameraRoll = "camera_roll"
    case aiVideo = "ai_video"
    case stockVideo = "stock_video"
    case memeClip = "meme_clip"
    case textCard = "text_card"
    case talkingHead = "talking_head"
    case backdrop
}

public enum BeatLayout: String, Codable, Sendable, Equatable, CaseIterable {
    case fullscreen
    case topOverlay = "top_overlay"
    case splitScreen = "split_screen"
    case pipCorner = "pip_corner"
}

public enum CameraMotion: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case punchIn = "punch_in"
    case slowZoomIn = "slow_zoom_in"
    case slowZoomOut = "slow_zoom_out"
    case panLr = "pan_lr"
}

public enum OverlayType: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case memePopup = "meme_popup"
    case calloutCard = "callout_card"
    case headlineCard = "headline_card"
    case statBadge = "stat_badge"
    case sticker
}

public enum OverlayPosition: String, Codable, Sendable, Equatable, CaseIterable {
    case top
    case center
    case bottom
    case floating
}

public enum SfxCue: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case whoosh
    case pop
    case riser
    case vineBoom = "vine_boom"
    case cameraShutter = "camera_shutter"
    case chime
}

public enum FeedbackEventType: String, Codable, Sendable, Equatable, CaseIterable {
    case exported
    case swappedBeat = "swapped_beat"
    case deletedOverlay = "deleted_overlay"
    case rejectedMeme = "rejected_meme"
    case changedCaptionStyle = "changed_caption_style"
    case changedTemplate = "changed_template"
}

public enum ZeitgeistKind: String, Codable, Sendable, Equatable, CaseIterable {
    case memeClip = "meme_clip"
    case soundTrope = "sound_trope"
    case templateTrend = "template_trend"
    case reactionGif = "reaction_gif"
}

// MARK: - Creator profiles and feedback

public struct CreatorFormat: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let vibeTag: String
    public let thumbnailUrl: String?
    public let hookCutCadenceSec: Double?
    public let targetCutCadenceSec: Double?
    public let memeDensity: Double?

    enum CodingKeys: String, CodingKey {
        case id, title
        case vibeTag = "vibe_tag"
        case thumbnailUrl = "thumbnail_url"
        case hookCutCadenceSec = "hook_cut_cadence_sec"
        case targetCutCadenceSec = "target_cut_cadence_sec"
        case memeDensity = "meme_density"
    }
}

public struct SignatureIntro: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case rapidMontage = "rapid_montage"
        case coldOpen = "cold_open"
        case none
    }

    public var enabled: Bool
    public let type: Kind
    public let label: String
    public let titleText: String
    public let clipCount: Int
    public let clipDurationMs: Int

    enum CodingKeys: String, CodingKey {
        case enabled, type, label
        case titleText = "title_text"
        case clipCount = "clip_count"
        case clipDurationMs = "clip_duration_ms"
    }

    public init(type: Kind = .none, enabled: Bool = true, label: String = "", titleText: String = "",
                clipCount: Int = 8, clipDurationMs: Int = 550) {
        self.type = type
        self.enabled = type != .none && enabled
        self.label = label
        self.titleText = titleText
        self.clipCount = clipCount
        self.clipDurationMs = clipDurationMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(type: values.decode(Kind.self, forKey: .type),
                      enabled: values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
                      label: values.decodeIfPresent(String.self, forKey: .label) ?? "",
                      titleText: values.decodeIfPresent(String.self, forKey: .titleText) ?? "",
                      clipCount: values.decodeIfPresent(Int.self, forKey: .clipCount) ?? 8,
                      clipDurationMs: values.decodeIfPresent(Int.self, forKey: .clipDurationMs) ?? 550)
    }
}

public struct CreatorDNA: Codable, Sendable, Equatable, Identifiable {
    public let avatarUrl: String?
    public let formats: [CreatorFormat]
    public private(set) var selectedFormatId: String?
    public private(set) var signatureIntro: SignatureIntro

    public var selectedFormat: CreatorFormat? {
        formats.first { $0.id == selectedFormatId } ?? formats.first
    }

    /// Always derive a choice from the measured DNA, so switching cards never
    /// carries over pacing from the previous selection.
    func configured(formatId: String?, introEnabled: Bool) -> CreatorDNA {
        var choice = self
        let format = formats.first { $0.id == formatId } ?? selectedFormat
        choice.selectedFormatId = format?.id
        choice.hookCutCadenceSec = format?.hookCutCadenceSec ?? hookCutCadenceSec
        choice.targetCutCadenceSec = format?.targetCutCadenceSec ?? targetCutCadenceSec
        choice.memeDensity = format?.memeDensity ?? memeDensity
        choice.signatureIntro.enabled = introEnabled && signatureIntro.type != .none
        return choice
    }

    public let id: String
    public let name: String
    public let maxPauseMs: Int
    public private(set) var targetCutCadenceSec: Double
    public private(set) var hookCutCadenceSec: Double
    public let zoomScale: Double
    public let zoomFrequency: Double
    public let brollConfidenceThreshold: Double
    public let allowAIVideo: Bool
    public let allowTextCards: Bool
    public let seamlessLoop: Bool


    public internal(set) var profileId: String
    public internal(set) var displayName: String
    public let avgShotMs: Int
    public let cutEnergy: CutEnergy
    public let humorStyle: HumorStyle
    public private(set) var memeDensity: Double
    public let overlayFrequency: Double
    public let captionStyle: CaptionStyle
    public let visualVibe: String
    public let pacingNotes: String
    public let preferredSources: [BeatSource]
    public let avoidTags: [String]
    public let version: Int

    public init(
        profileId: String,
        displayName: String,
        avgShotMs: Int,
        cutEnergy: CutEnergy,
        humorStyle: HumorStyle,
        memeDensity: Double,
        overlayFrequency: Double,
        captionStyle: CaptionStyle,
        visualVibe: String,
        pacingNotes: String,
        preferredSources: [BeatSource],
        avoidTags: [String],
        version: Int = 1,
        id: String? = nil, name: String? = nil,
        maxPauseMs: Int = 150,
        targetCutCadenceSec: Double = 2.4,
        hookCutCadenceSec: Double = 2,
        zoomScale: Double = 1.12,
        zoomFrequency: Double = 0.5,
        brollConfidenceThreshold: Double = 0.75,
        allowAIVideo: Bool = false,
        allowTextCards: Bool = false,
        seamlessLoop: Bool = true,
        avatarUrl: String? = nil, formats: [CreatorFormat] = [],
        selectedFormatId: String? = nil, signatureIntro: SignatureIntro = SignatureIntro()
    ) {
        self.avatarUrl = avatarUrl
        self.formats = formats
        self.selectedFormatId = formats.first { $0.id == selectedFormatId }?.id ?? formats.first?.id
        self.signatureIntro = signatureIntro
        self.profileId = profileId
        self.displayName = displayName
        self.avgShotMs = avgShotMs
        self.cutEnergy = cutEnergy
        self.humorStyle = humorStyle
        self.memeDensity = memeDensity
        self.overlayFrequency = overlayFrequency
        self.captionStyle = captionStyle
        self.visualVibe = visualVibe
        self.pacingNotes = pacingNotes
        self.preferredSources = preferredSources
        self.avoidTags = avoidTags
        self.version = version
        self.id = id ?? profileId
        self.name = name ?? displayName
        self.maxPauseMs = maxPauseMs
        self.targetCutCadenceSec = targetCutCadenceSec
        self.hookCutCadenceSec = hookCutCadenceSec
        self.zoomScale = zoomScale
        self.zoomFrequency = zoomFrequency
        self.brollConfidenceThreshold = brollConfidenceThreshold
        self.allowAIVideo = allowAIVideo
        self.allowTextCards = allowTextCards
        self.seamlessLoop = seamlessLoop
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, formats
        case avatarUrl = "avatar_url"
        case selectedFormatId = "selected_format_id"
        case signatureIntro = "signature_intro"
        case maxPauseMs = "max_pause_ms"
        case targetCutCadenceSec = "target_cut_cadence_sec"
        case hookCutCadenceSec = "hook_cut_cadence_sec"
        case zoomScale = "zoom_scale"
        case zoomFrequency = "zoom_frequency"
        case brollConfidenceThreshold = "broll_confidence_threshold"
        case allowAIVideo = "allow_ai_video"
        case allowTextCards = "allow_text_cards"
        case seamlessLoop = "seamless_loop"
        case profileId = "profile_id"
        case displayName = "display_name"
        case avgShotMs = "avg_shot_ms"
        case cutEnergy = "cut_energy"
        case humorStyle = "humor_style"
        case memeDensity = "meme_density"
        case overlayFrequency = "overlay_frequency"
        case captionStyle = "caption_style"
        case visualVibe = "visual_vibe"
        case pacingNotes = "pacing_notes"
        case preferredSources = "preferred_sources"
        case avoidTags = "avoid_tags"
        case version
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        avatarUrl = try values.decodeIfPresent(String.self, forKey: .avatarUrl)
        let cards = try values.decodeIfPresent([CreatorFormat].self, forKey: .formats) ?? []
        formats = Array(cards.prefix(4))
        let selected = try values.decodeIfPresent(String.self, forKey: .selectedFormatId)
        selectedFormatId = formats.first { $0.id == selected }?.id ?? formats.first?.id
        signatureIntro = try values.decodeIfPresent(SignatureIntro.self, forKey: .signatureIntro) ?? SignatureIntro()
        let presetID = try values.decodeIfPresent(String.self, forKey: .id)
        let title = try values.decodeIfPresent(String.self, forKey: .name)
        let profileId = try values.decodeIfPresent(String.self, forKey: .profileId) ?? presetID ?? "default"
        let displayName = try values.decodeIfPresent(String.self, forKey: .displayName) ?? title ?? "Talking Head"
        self.profileId = profileId
        self.displayName = displayName
        id = presetID ?? profileId
        name = title ?? displayName
        avgShotMs = try values.decodeIfPresent(Int.self, forKey: .avgShotMs) ?? 2400
        cutEnergy = try values.decodeIfPresent(CutEnergy.self, forKey: .cutEnergy) ?? .fast
        humorStyle = try values.decodeIfPresent(HumorStyle.self, forKey: .humorStyle) ?? .none
        memeDensity = try values.decodeIfPresent(Double.self, forKey: .memeDensity) ?? 0.2
        overlayFrequency = try values.decodeIfPresent(Double.self, forKey: .overlayFrequency) ?? 0.2
        captionStyle = try values.decodeIfPresent(CaptionStyle.self, forKey: .captionStyle) ?? .cleanBold
        visualVibe = try values.decodeIfPresent(String.self, forKey: .visualVibe) ?? ""
        pacingNotes = try values.decodeIfPresent(String.self, forKey: .pacingNotes) ?? ""
        preferredSources = try values.decodeIfPresent([BeatSource].self, forKey: .preferredSources) ?? []
        avoidTags = try values.decodeIfPresent([String].self, forKey: .avoidTags) ?? []
        maxPauseMs = try values.decodeIfPresent(Int.self, forKey: .maxPauseMs) ?? 150
        targetCutCadenceSec = try values.decodeIfPresent(Double.self, forKey: .targetCutCadenceSec) ?? 2.4
        hookCutCadenceSec = try values.decodeIfPresent(Double.self, forKey: .hookCutCadenceSec) ?? 2
        zoomScale = try values.decodeIfPresent(Double.self, forKey: .zoomScale) ?? 1.12
        zoomFrequency = try values.decodeIfPresent(Double.self, forKey: .zoomFrequency) ?? 0.5
        brollConfidenceThreshold = try values.decodeIfPresent(Double.self, forKey: .brollConfidenceThreshold) ?? 0.75
        allowAIVideo = try values.decodeIfPresent(Bool.self, forKey: .allowAIVideo) ?? false
        allowTextCards = try values.decodeIfPresent(Bool.self, forKey: .allowTextCards) ?? false
        seamlessLoop = try values.decodeIfPresent(Bool.self, forKey: .seamlessLoop) ?? true
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
    }
}

public struct AnalyzeProfileRequest: Codable, Sendable, Equatable {
    public let profileId: String
    public let displayName: String
    public let referenceFramesJPEGBase64: [String]
    public let referenceTranscripts: [String]
    public let styleNotes: String?

    public init(
        profileId: String,
        displayName: String,
        referenceFramesJPEGBase64: [String],
        referenceTranscripts: [String],
        styleNotes: String? = nil
    ) {
        self.profileId = profileId
        self.displayName = displayName
        self.referenceFramesJPEGBase64 = referenceFramesJPEGBase64
        self.referenceTranscripts = referenceTranscripts
        self.styleNotes = styleNotes
    }

    private enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case displayName = "display_name"
        case referenceFramesJPEGBase64 = "reference_frames_jpeg_base64"
        case referenceTranscripts = "reference_transcripts"
        case styleNotes = "style_notes"
    }
}

public struct AnalyzeProfileResponse: Codable, Sendable, Equatable {
    public let dna: CreatorDNA

    public init(dna: CreatorDNA) {
        self.dna = dna
    }
}

public struct ProfileFeedbackRequest: Codable, Sendable, Equatable {
    public let profileId: String
    public let eventType: FeedbackEventType
    public let currentDNA: CreatorDNA?
    public let beatId: Int?
    public let source: BeatSource?
    public let overlayType: OverlayType?
    public let memeId: String?
    public let templateId: String?
    public let captionStyle: CaptionStyle?
    public let notes: String?

    public init(
        profileId: String,
        eventType: FeedbackEventType,
        beatId: Int? = nil,
        source: BeatSource? = nil,
        overlayType: OverlayType? = nil,
        memeId: String? = nil,
        templateId: String? = nil,
        captionStyle: CaptionStyle? = nil,
        notes: String? = nil,
        currentDNA: CreatorDNA? = nil
    ) {
        self.profileId = profileId
        self.currentDNA = currentDNA
        self.eventType = eventType
        self.beatId = beatId
        self.source = source
        self.overlayType = overlayType
        self.memeId = memeId
        self.templateId = templateId
        self.captionStyle = captionStyle
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case eventType = "event_type"
        case currentDNA = "current_dna"
        case beatId = "beat_id"
        case source
        case overlayType = "overlay_type"
        case memeId = "meme_id"
        case templateId = "template_id"
        case captionStyle = "caption_style"
        case notes
    }
}

public struct ProfileFeedbackResponse: Codable, Sendable, Equatable {
    public let dna: CreatorDNA
    public let appliedDeltaSummary: String

    public init(dna: CreatorDNA, appliedDeltaSummary: String) {
        self.dna = dna
        self.appliedDeltaSummary = appliedDeltaSummary
    }

    private enum CodingKeys: String, CodingKey {
        case dna
        case appliedDeltaSummary = "applied_delta_summary"
    }
}

// MARK: - Templates and zeitgeist

public struct TemplateSlotSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { slotIndex }

    public let slotIndex: Int
    public let role: String
    public let layout: BeatLayout
    public let minMs: Int
    public let maxMs: Int
    public let suggestedOverlay: OverlayType
    public let suggestedMotion: CameraMotion

    public init(
        slotIndex: Int,
        role: String,
        layout: BeatLayout,
        minMs: Int,
        maxMs: Int,
        suggestedOverlay: OverlayType,
        suggestedMotion: CameraMotion
    ) {
        self.slotIndex = slotIndex
        self.role = role
        self.layout = layout
        self.minMs = minMs
        self.maxMs = maxMs
        self.suggestedOverlay = suggestedOverlay
        self.suggestedMotion = suggestedMotion
    }

    private enum CodingKeys: String, CodingKey {
        case slotIndex = "slot_index"
        case role
        case layout
        case minMs = "min_ms"
        case maxMs = "max_ms"
        case suggestedOverlay = "suggested_overlay"
        case suggestedMotion = "suggested_motion"
    }
}

public enum TargetAspect: String, Codable, Sendable, Equatable, CaseIterable {
    case portrait = "9:16"
    case feed = "4:5"
}

public struct TemplateBlueprint: Codable, Sendable, Equatable, Identifiable {
    public var id: String { templateId }

    public let templateId: String
    public let name: String
    public let format: OutputFormat
    public let category: String
    public let description: String
    public let targetAspect: TargetAspect
    public let hookWindowMs: Int
    public let defaultBeatMs: Int
    public let recommendedDNATags: [String]
    public let slots: [TemplateSlotSpec]

    public init(
        templateId: String,
        name: String,
        format: OutputFormat,
        category: String,
        description: String,
        targetAspect: TargetAspect,
        hookWindowMs: Int,
        defaultBeatMs: Int,
        recommendedDNATags: [String],
        slots: [TemplateSlotSpec]
    ) {
        self.templateId = templateId
        self.name = name
        self.format = format
        self.category = category
        self.description = description
        self.targetAspect = targetAspect
        self.hookWindowMs = hookWindowMs
        self.defaultBeatMs = defaultBeatMs
        self.recommendedDNATags = recommendedDNATags
        self.slots = slots
    }

    private enum CodingKeys: String, CodingKey {
        case templateId = "template_id"
        case name
        case format
        case category
        case description
        case targetAspect = "target_aspect"
        case hookWindowMs = "hook_window_ms"
        case defaultBeatMs = "default_beat_ms"
        case recommendedDNATags = "recommended_dna_tags"
        case slots
    }
}

public struct TemplatesListResponse: Codable, Sendable, Equatable {
    public let templates: [TemplateBlueprint]

    public init(templates: [TemplateBlueprint]) {
        self.templates = templates
    }
}

public struct ZeitgeistItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { itemId }

    public let itemId: String
    public let kind: ZeitgeistKind
    public let title: String
    public let tags: [String]
    public let humorStyles: [HumorStyle]
    public let assetURL: String
    public let previewURL: String?
    public let durationMs: Int
    public let freshnessScore: Double

    public init(
        itemId: String,
        kind: ZeitgeistKind,
        title: String,
        tags: [String],
        humorStyles: [HumorStyle],
        assetURL: String,
        previewURL: String? = nil,
        durationMs: Int,
        freshnessScore: Double
    ) {
        self.itemId = itemId
        self.kind = kind
        self.title = title
        self.tags = tags
        self.humorStyles = humorStyles
        self.assetURL = assetURL
        self.previewURL = previewURL
        self.durationMs = durationMs
        self.freshnessScore = freshnessScore
    }

    private enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case kind
        case title
        case tags
        case humorStyles = "humor_styles"
        case assetURL = "asset_url"
        case previewURL = "preview_url"
        case durationMs = "duration_ms"
        case freshnessScore = "freshness_score"
    }
}

// MARK: - Director and fulfillment

public struct CandidateClipInput: Codable, Sendable, Equatable, Identifiable {
    public var id: String { localIdentifier }

    public let localIdentifier: String
    public let durationMs: Int
    public let aspectRatio: Double
    public let clipScore: Double
    public let stripJPEGBase64: String
    public let keyframeTimesMs: [Int]
    public let hasLocation: Bool
    public let createdAt: Double

    public init(
        localIdentifier: String,
        durationMs: Int,
        aspectRatio: Double,
        clipScore: Double,
        stripJPEGBase64: String,
        keyframeTimesMs: [Int],
        hasLocation: Bool,
        createdAt: Double
    ) {
        self.localIdentifier = localIdentifier
        self.durationMs = durationMs
        self.aspectRatio = aspectRatio
        self.clipScore = clipScore
        self.stripJPEGBase64 = stripJPEGBase64
        self.keyframeTimesMs = keyframeTimesMs
        self.hasLocation = hasLocation
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case localIdentifier = "local_identifier"
        case durationMs = "duration_ms"
        case aspectRatio = "aspect_ratio"
        case clipScore = "clip_score"
        case stripJPEGBase64 = "strip_jpeg_base64"
        case keyframeTimesMs = "keyframe_times_ms"
        case hasLocation = "has_location"
        case createdAt = "created_at"
    }
}

public struct DirectRequest: Codable, Sendable, Equatable {
    public let words: [WordToken]
    public let mode: String
    public let outputFormat: OutputFormat
    public let targetDurationS: Int?
    public let templateId: String?
    public let creatorDNA: CreatorDNA?
    public let referenceFaceJPEGBase64: String?
    public let candidates: [CandidateClipInput]
    public let retentionSignals: RetentionSignals?
    public let allowAIGeneration: Bool
    public let maxAIClips: Int

    public init(
        words: [WordToken],
        mode: String,
        outputFormat: OutputFormat = .video,
        targetDurationS: Int? = nil,
        templateId: String? = nil,
        creatorDNA: CreatorDNA? = nil,
        referenceFaceJPEGBase64: String? = nil,
        candidates: [CandidateClipInput] = [],
        retentionSignals: RetentionSignals? = nil,
        allowAIGeneration: Bool? = nil,
        maxAIClips: Int = 3
    ) {
        self.words = words
        self.mode = mode
        self.outputFormat = outputFormat
        self.targetDurationS = targetDurationS
        self.templateId = templateId
        self.creatorDNA = creatorDNA
        self.referenceFaceJPEGBase64 = referenceFaceJPEGBase64
        self.candidates = candidates
        self.retentionSignals = retentionSignals
        self.allowAIGeneration = allowAIGeneration ?? creatorDNA?.allowAIVideo ?? false
        self.maxAIClips = maxAIClips
    }

    private enum CodingKeys: String, CodingKey {
        case words
        case mode
        case outputFormat = "output_format"
        case targetDurationS = "target_duration_s"
        case templateId = "template_id"
        case creatorDNA = "creator_dna"
        case referenceFaceJPEGBase64 = "reference_face_jpeg_base64"
        case candidates
        case retentionSignals = "retention_signals"
        case allowAIGeneration = "allow_ai_generation"
        case maxAIClips = "max_ai_clips"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        words = try values.decode([WordToken].self, forKey: .words)
        mode = try values.decode(String.self, forKey: .mode)
        outputFormat = try values.decodeIfPresent(OutputFormat.self, forKey: .outputFormat) ?? .video
        targetDurationS = try values.decodeIfPresent(Int.self, forKey: .targetDurationS)
        templateId = try values.decodeIfPresent(String.self, forKey: .templateId)
        creatorDNA = try values.decodeIfPresent(CreatorDNA.self, forKey: .creatorDNA)
        referenceFaceJPEGBase64 = try values.decodeIfPresent(String.self, forKey: .referenceFaceJPEGBase64)
        candidates = try values.decodeIfPresent([CandidateClipInput].self, forKey: .candidates) ?? []
        retentionSignals = try values.decodeIfPresent(RetentionSignals.self, forKey: .retentionSignals)
        let enabled = creatorDNA?.allowAIVideo ?? false
        allowAIGeneration = try values.decodeIfPresent(Bool.self, forKey: .allowAIGeneration) ?? enabled
        maxAIClips = try values.decodeIfPresent(Int.self, forKey: .maxAIClips) ?? 3
    }
}

public struct BeatOverlay: Codable, Sendable, Equatable {
    public let type: OverlayType
    public let text: String?
    public let subtext: String?
    public let assetURL: String?
    public let memeId: String?
    public let position: OverlayPosition
    public let startOffsetMs: Int
    public let durationMs: Int

    public init(
        type: OverlayType,
        text: String? = nil,
        subtext: String? = nil,
        assetURL: String? = nil,
        memeId: String? = nil,
        position: OverlayPosition = .top,
        startOffsetMs: Int = 0,
        durationMs: Int = 1200
    ) {
        self.type = type
        self.text = text
        self.subtext = subtext
        self.assetURL = assetURL
        self.memeId = memeId
        self.position = position
        self.startOffsetMs = startOffsetMs
        self.durationMs = durationMs
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case subtext
        case assetURL = "asset_url"
        case memeId = "meme_id"
        case position
        case startOffsetMs = "start_offset_ms"
        case durationMs = "duration_ms"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(OverlayType.self, forKey: .type)
        text = try values.decodeIfPresent(String.self, forKey: .text)
        subtext = try values.decodeIfPresent(String.self, forKey: .subtext)
        assetURL = try values.decodeIfPresent(String.self, forKey: .assetURL)
        memeId = try values.decodeIfPresent(String.self, forKey: .memeId)
        position = try values.decodeIfPresent(OverlayPosition.self, forKey: .position) ?? .top
        startOffsetMs = try values.decodeIfPresent(Int.self, forKey: .startOffsetMs) ?? 0
        durationMs = try values.decodeIfPresent(Int.self, forKey: .durationMs) ?? 1200
    }
}

public struct EDLBeat: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let clauseId: Int
    public let startMs: Int
    public let endMs: Int
    public let source: BeatSource
    public let layout: BeatLayout
    public let motion: CameraMotion
    public let sfx: SfxCue
    public let assetLocalIdentifier: String?
    public let remoteAssetURL: String?
    public let clipStartMs: Int
    public let visualPrompt: String
    public let fallbackQuery: String?
    public let overlay: BeatOverlay?
    public let confidence: Double
    public let rationale: String?
    public let cleanedText: String?

    public init(
        id: Int,
        clauseId: Int,
        startMs: Int,
        endMs: Int,
        source: BeatSource,
        layout: BeatLayout,
        motion: CameraMotion,
        sfx: SfxCue,
        assetLocalIdentifier: String? = nil,
        remoteAssetURL: String? = nil,
        clipStartMs: Int = 0,
        visualPrompt: String,
        fallbackQuery: String? = nil,
        overlay: BeatOverlay? = nil,
        confidence: Double,
        rationale: String? = nil,
        cleanedText: String? = nil
    ) {
        self.id = id
        self.clauseId = clauseId
        self.startMs = startMs
        self.endMs = endMs
        self.source = source
        self.layout = layout
        self.motion = motion
        self.sfx = sfx
        self.assetLocalIdentifier = assetLocalIdentifier
        self.remoteAssetURL = remoteAssetURL
        self.clipStartMs = clipStartMs
        self.visualPrompt = visualPrompt
        self.fallbackQuery = fallbackQuery
        self.overlay = overlay
        self.confidence = confidence
        self.rationale = rationale
        self.cleanedText = cleanedText
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case clauseId = "clause_id"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case source
        case layout
        case motion
        case sfx
        case assetLocalIdentifier = "asset_local_identifier"
        case remoteAssetURL = "remote_asset_url"
        case clipStartMs = "clip_start_ms"
        case visualPrompt = "visual_prompt"
        case fallbackQuery = "fallback_query"
        case overlay
        case confidence
        case rationale
        case cleanedText = "cleaned_text"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        clauseId = try values.decode(Int.self, forKey: .clauseId)
        startMs = try values.decode(Int.self, forKey: .startMs)
        endMs = try values.decode(Int.self, forKey: .endMs)
        source = try values.decode(BeatSource.self, forKey: .source)
        layout = try values.decode(BeatLayout.self, forKey: .layout)
        motion = try values.decode(CameraMotion.self, forKey: .motion)
        sfx = try values.decode(SfxCue.self, forKey: .sfx)
        assetLocalIdentifier = try values.decodeIfPresent(String.self, forKey: .assetLocalIdentifier)
        remoteAssetURL = try values.decodeIfPresent(String.self, forKey: .remoteAssetURL)
        clipStartMs = try values.decodeIfPresent(Int.self, forKey: .clipStartMs) ?? 0
        visualPrompt = try values.decode(String.self, forKey: .visualPrompt)
        fallbackQuery = try values.decodeIfPresent(String.self, forKey: .fallbackQuery)
        overlay = try values.decodeIfPresent(BeatOverlay.self, forKey: .overlay)
        confidence = try values.decode(Double.self, forKey: .confidence)
        cleanedText = try values.decodeIfPresent(String.self, forKey: .cleanedText)
        rationale = try values.decodeIfPresent(String.self, forKey: .rationale)
    }
}

public struct CarouselSlide: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { index }

    public let index: Int
    public let headline: String
    public let body: String
    public let source: BeatSource
    public let assetLocalIdentifier: String?
    public let remoteAssetURL: String?
    public let visualPrompt: String
    public let overlayStyle: String
    public let accentColorHex: String?

    public init(
        index: Int,
        headline: String,
        body: String,
        source: BeatSource,
        assetLocalIdentifier: String? = nil,
        remoteAssetURL: String? = nil,
        visualPrompt: String,
        overlayStyle: String,
        accentColorHex: String? = nil
    ) {
        self.index = index
        self.headline = headline
        self.body = body
        self.source = source
        self.assetLocalIdentifier = assetLocalIdentifier
        self.remoteAssetURL = remoteAssetURL
        self.visualPrompt = visualPrompt
        self.overlayStyle = overlayStyle
        self.accentColorHex = accentColorHex
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case headline
        case body
        case source
        case assetLocalIdentifier = "asset_local_identifier"
        case remoteAssetURL = "remote_asset_url"
        case visualPrompt = "visual_prompt"
        case overlayStyle = "overlay_style"
        case accentColorHex = "accent_color_hex"
    }
}

public struct FulfillmentSummary: Codable, Sendable, Equatable {
    public let cameraRollCount: Int
    public let aiVideoCount: Int
    public let stockCount: Int
    public let memeCount: Int
    public let cardCount: Int
    public let estimatedCostUSD: Double

    public init(
        cameraRollCount: Int,
        aiVideoCount: Int,
        stockCount: Int,
        memeCount: Int,
        cardCount: Int,
        estimatedCostUSD: Double
    ) {
        self.cameraRollCount = cameraRollCount
        self.aiVideoCount = aiVideoCount
        self.stockCount = stockCount
        self.memeCount = memeCount
        self.cardCount = cardCount
        self.estimatedCostUSD = estimatedCostUSD
    }

    private enum CodingKeys: String, CodingKey {
        case cameraRollCount = "camera_roll_count"
        case aiVideoCount = "ai_video_count"
        case stockCount = "stock_count"
        case memeCount = "meme_count"
        case cardCount = "card_count"
        case estimatedCostUSD = "estimated_cost_usd"
    }
}

public struct DirectResponse: Codable, Sendable, Equatable {
    public let version: String
    public let outputFormat: OutputFormat
    public let templateId: String?
    public let clauses: [EDLClause]
    public let beats: [EDLBeat]
    public let carouselSlides: [CarouselSlide]
    public let appliedDNAVersion: Int?
    public let retentionReport: RetentionReport?
    public let eyeAnchor: EyeAnchor?
    public let loopCrossfadeMs: Int
    public let fulfillmentSummary: FulfillmentSummary

    public init(
        version: String = "2.0",
        outputFormat: OutputFormat,
        templateId: String? = nil,
        clauses: [EDLClause],
        beats: [EDLBeat],
        carouselSlides: [CarouselSlide] = [],
        appliedDNAVersion: Int? = nil,
        retentionReport: RetentionReport? = nil, eyeAnchor: EyeAnchor? = nil, loopCrossfadeMs: Int = 0,
        fulfillmentSummary: FulfillmentSummary
    ) {
        self.version = version
        self.outputFormat = outputFormat
        self.templateId = templateId
        self.clauses = clauses
        self.beats = beats
        self.carouselSlides = carouselSlides
        self.appliedDNAVersion = appliedDNAVersion
        self.retentionReport = retentionReport
        self.eyeAnchor = eyeAnchor
        self.loopCrossfadeMs = loopCrossfadeMs
        self.fulfillmentSummary = fulfillmentSummary
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case outputFormat = "output_format"
        case templateId = "template_id"
        case clauses
        case beats
        case carouselSlides = "carousel_slides"
        case appliedDNAVersion = "applied_dna_version"
        case retentionReport = "retention_report"
        case eyeAnchor = "eye_anchor"
        case loopCrossfadeMs = "loop_crossfade_ms"
        case fulfillmentSummary = "fulfillment_summary"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(String.self, forKey: .version) ?? "2.0"
        outputFormat = try values.decode(OutputFormat.self, forKey: .outputFormat)
        templateId = try values.decodeIfPresent(String.self, forKey: .templateId)
        clauses = try values.decode([EDLClause].self, forKey: .clauses)
        beats = try values.decode([EDLBeat].self, forKey: .beats)
        carouselSlides = try values.decodeIfPresent([CarouselSlide].self, forKey: .carouselSlides) ?? []
        appliedDNAVersion = try values.decodeIfPresent(Int.self, forKey: .appliedDNAVersion)
        retentionReport = try values.decodeIfPresent(RetentionReport.self, forKey: .retentionReport)
        eyeAnchor = try values.decodeIfPresent(EyeAnchor.self, forKey: .eyeAnchor)
        loopCrossfadeMs = try values.decodeIfPresent(Int.self, forKey: .loopCrossfadeMs) ?? 0
        fulfillmentSummary = try values.decode(FulfillmentSummary.self, forKey: .fulfillmentSummary)
    }
}

// MARK: - Gemini structured output

public struct GeminiBeatDecision: Codable, Sendable, Equatable {
    public let clauseId: Int
    public let startMs: Int
    public let endMs: Int
    public let source: BeatSource
    public let candidateIndex: Int?
    public let clipStartMs: Int
    public let layout: BeatLayout
    public let motion: CameraMotion
    public let sfx: SfxCue
    public let visualPrompt: String
    public let fallbackQuery: String?
    public let overlayType: OverlayType
    public let overlayText: String?
    public let overlaySubtext: String?
    public let overlayPosition: OverlayPosition
    public let overlayStartMs: Int
    public let overlayDurationMs: Int
    public let memeId: String?
    public let confidence: Double
    public let rationale: String?

    public init(
        clauseId: Int,
        startMs: Int,
        endMs: Int,
        source: BeatSource,
        candidateIndex: Int? = nil,
        clipStartMs: Int,
        layout: BeatLayout,
        motion: CameraMotion,
        sfx: SfxCue,
        visualPrompt: String,
        fallbackQuery: String? = nil,
        overlayType: OverlayType,
        overlayText: String? = nil,
        overlaySubtext: String? = nil,
        overlayPosition: OverlayPosition = .top,
        overlayStartMs: Int = 0,
        overlayDurationMs: Int = 1200,
        memeId: String? = nil,
        confidence: Double,
        rationale: String? = nil
    ) {
        self.clauseId = clauseId
        self.startMs = startMs
        self.endMs = endMs
        self.source = source
        self.candidateIndex = candidateIndex
        self.clipStartMs = clipStartMs
        self.layout = layout
        self.motion = motion
        self.sfx = sfx
        self.visualPrompt = visualPrompt
        self.fallbackQuery = fallbackQuery
        self.overlayType = overlayType
        self.overlayText = overlayText
        self.overlaySubtext = overlaySubtext
        self.overlayPosition = overlayPosition
        self.overlayStartMs = overlayStartMs
        self.overlayDurationMs = overlayDurationMs
        self.memeId = memeId
        self.confidence = confidence
        self.rationale = rationale
    }

    private enum CodingKeys: String, CodingKey {
        case clauseId = "clause_id"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case source
        case candidateIndex = "candidate_index"
        case clipStartMs = "clip_start_ms"
        case layout
        case motion
        case sfx
        case visualPrompt = "visual_prompt"
        case fallbackQuery = "fallback_query"
        case overlayType = "overlay_type"
        case overlayText = "overlay_text"
        case overlaySubtext = "overlay_subtext"
        case overlayPosition = "overlay_position"
        case overlayStartMs = "overlay_start_ms"
        case overlayDurationMs = "overlay_duration_ms"
        case memeId = "meme_id"
        case confidence
        case rationale
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clauseId = try values.decode(Int.self, forKey: .clauseId)
        startMs = try values.decode(Int.self, forKey: .startMs)
        endMs = try values.decode(Int.self, forKey: .endMs)
        source = try values.decode(BeatSource.self, forKey: .source)
        candidateIndex = try values.decodeIfPresent(Int.self, forKey: .candidateIndex)
        clipStartMs = try values.decode(Int.self, forKey: .clipStartMs)
        layout = try values.decode(BeatLayout.self, forKey: .layout)
        motion = try values.decode(CameraMotion.self, forKey: .motion)
        sfx = try values.decode(SfxCue.self, forKey: .sfx)
        visualPrompt = try values.decode(String.self, forKey: .visualPrompt)
        fallbackQuery = try values.decodeIfPresent(String.self, forKey: .fallbackQuery)
        overlayType = try values.decode(OverlayType.self, forKey: .overlayType)
        overlayText = try values.decodeIfPresent(String.self, forKey: .overlayText)
        overlaySubtext = try values.decodeIfPresent(String.self, forKey: .overlaySubtext)
        overlayPosition = try values.decodeIfPresent(OverlayPosition.self, forKey: .overlayPosition) ?? .top
        overlayStartMs = try values.decodeIfPresent(Int.self, forKey: .overlayStartMs) ?? 0
        overlayDurationMs = try values.decodeIfPresent(Int.self, forKey: .overlayDurationMs) ?? 1200
        memeId = try values.decodeIfPresent(String.self, forKey: .memeId)
        confidence = try values.decode(Double.self, forKey: .confidence)
        rationale = try values.decodeIfPresent(String.self, forKey: .rationale)
    }
}

public struct GeminiSlideDecision: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { index }

    public let index: Int
    public let headline: String
    public let body: String
    public let source: BeatSource
    public let candidateIndex: Int?
    public let visualPrompt: String
    public let overlayStyle: String
    public let accentColorHex: String?

    public init(
        index: Int,
        headline: String,
        body: String,
        source: BeatSource,
        candidateIndex: Int? = nil,
        visualPrompt: String,
        overlayStyle: String,
        accentColorHex: String? = nil
    ) {
        self.index = index
        self.headline = headline
        self.body = body
        self.source = source
        self.candidateIndex = candidateIndex
        self.visualPrompt = visualPrompt
        self.overlayStyle = overlayStyle
        self.accentColorHex = accentColorHex
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case headline
        case body
        case source
        case candidateIndex = "candidate_index"
        case visualPrompt = "visual_prompt"
        case overlayStyle = "overlay_style"
        case accentColorHex = "accent_color_hex"
    }
}

public struct GeminiDirectorPlan: Codable, Sendable, Equatable {
    public let beats: [GeminiBeatDecision]
    public let carouselSlides: [GeminiSlideDecision]

    public init(beats: [GeminiBeatDecision], carouselSlides: [GeminiSlideDecision]) {
        self.beats = beats
        self.carouselSlides = carouselSlides
    }

    private enum CodingKeys: String, CodingKey {
        case beats
        case carouselSlides = "carousel_slides"
    }
}

public struct GeminiDNADraft: Codable, Sendable, Equatable {
    public let avgShotMs: Int
    public let cutEnergy: CutEnergy
    public let humorStyle: HumorStyle
    public let memeDensity: Double
    public let overlayFrequency: Double
    public let captionStyle: CaptionStyle
    public let visualVibe: String
    public let pacingNotes: String
    public let preferredSources: [BeatSource]
    public let avoidTags: [String]

    public init(
        avgShotMs: Int,
        cutEnergy: CutEnergy,
        humorStyle: HumorStyle,
        memeDensity: Double,
        overlayFrequency: Double,
        captionStyle: CaptionStyle,
        visualVibe: String,
        pacingNotes: String,
        preferredSources: [BeatSource],
        avoidTags: [String]
    ) {
        self.avgShotMs = avgShotMs
        self.cutEnergy = cutEnergy
        self.humorStyle = humorStyle
        self.memeDensity = memeDensity
        self.overlayFrequency = overlayFrequency
        self.captionStyle = captionStyle
        self.visualVibe = visualVibe
        self.pacingNotes = pacingNotes
        self.preferredSources = preferredSources
        self.avoidTags = avoidTags
    }

    private enum CodingKeys: String, CodingKey {
        case avgShotMs = "avg_shot_ms"
        case cutEnergy = "cut_energy"
        case humorStyle = "humor_style"
        case memeDensity = "meme_density"
        case overlayFrequency = "overlay_frequency"
        case captionStyle = "caption_style"
        case visualVibe = "visual_vibe"
        case pacingNotes = "pacing_notes"
        case preferredSources = "preferred_sources"
        case avoidTags = "avoid_tags"
    }
}
