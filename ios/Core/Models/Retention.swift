import Foundation

extension CreatorDNA {
    static let shopUGC = CreatorDNA(
        profileId: "tiktok_shop_ugc", displayName: "TikTok Shop / UGC", avgShotMs: 2200,
        cutEnergy: .fast, humorStyle: .founderDirect, memeDensity: 0.05, overlayFrequency: 0.2,
        captionStyle: .cleanBold, visualVibe: "Prioritize product close-ups and demos from Camera Roll.",
        pacingNotes: "", preferredSources: [.cameraRoll, .talkingHead], avoidTags: [],
        maxPauseMs: 140, targetCutCadenceSec: 2.2, hookCutCadenceSec: 1.8,
        zoomScale: 1.10, zoomFrequency: 0.35, brollConfidenceThreshold: 0.7
    )
    static let commentary = CreatorDNA(
        profileId: "commentary_rant", displayName: "Commentary / Rant", avgShotMs: 1900,
        cutEnergy: .hyper, humorStyle: .memeHeavy, memeDensity: 0.65, overlayFrequency: 0.2,
        captionStyle: .cleanBold, visualVibe: "Punch in on emphasis and use KLIPY reactions on punchlines.",
        pacingNotes: "", preferredSources: [.talkingHead, .memeClip, .cameraRoll], avoidTags: [],
        maxPauseMs: 120, targetCutCadenceSec: 1.9, hookCutCadenceSec: 1.5,
        zoomScale: 1.15, zoomFrequency: 0.9, brollConfidenceThreshold: 0.85
    )
    static let retentionPresets = [shopUGC, commentary]
}

/// Normalized in the oriented image, origin at top left.
public struct EyeAnchor: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
}

public struct VisualDeadZone: Codable, Sendable, Equatable {
    public let startMs: Int
    public let endMs: Int
    enum CodingKeys: String, CodingKey {
        case startMs = "start_ms"
        case endMs = "end_ms"
    }
}

public struct RetentionSignals: Codable, Sendable, Equatable {
    public let eyeAnchor: EyeAnchor?
    public let energyWindows: [Double]
    public let visualDeadZones: [VisualDeadZone]
    enum CodingKeys: String, CodingKey {
        case eyeAnchor = "eye_anchor"
        case energyWindows = "energy_windows"
        case visualDeadZones = "visual_dead_zones"
    }
}

public struct RetentionReport: Codable, Sendable, Equatable {
    public let hookLatencyMs: Int
    public let deadZonesFixed: Int
    public let avgCutCadenceSec: Double
    public let loopTightnessMs: Int
    public let predictedHoldScore: Int
    public let warnings: [String]
    enum CodingKeys: String, CodingKey {
        case hookLatencyMs = "hook_latency_ms"
        case deadZonesFixed = "dead_zones_fixed"
        case avgCutCadenceSec = "avg_cut_cadence_sec"
        case loopTightnessMs = "loop_tightness_ms"
        case predictedHoldScore = "predicted_hold_score"
        case warnings
    }
}
