import Foundation

public struct WordToken: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let startMs: Int
    public let endMs: Int

    public init(id: Int, text: String, startMs: Int, endMs: Int) {
        self.id = id
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
    }
}

public enum VideoMode: String, Codable, Sendable, CaseIterable {
    case talkingHeadBRoll = "talking_broll"
    case voiceoverBRoll = "voiceover_broll"
}

public enum TargetDuration: Int, Codable, Sendable, CaseIterable {
    case s15 = 15
    case s30 = 30
    case s60 = 60
}

public enum CaptionPreset: String, Codable, Sendable, CaseIterable {
    case cleanBold = "clean_bold"
    case highlightPop = "highlight_pop"
    case minimalSub = "minimal_sub"
}

public enum ClauseRole: String, Codable, Sendable {
    case hook
    case body
    case cta
}

public struct EDLRequest: Codable, Sendable {
    public let words: [WordToken]
    public let targetSec: Int
    public let mode: VideoMode

    public init(words: [WordToken], targetSec: Int, mode: VideoMode) {
        self.words = words
        self.targetSec = targetSec
        self.mode = mode
    }
}

public struct EDLClause: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let startMs: Int
    public let endMs: Int
    public let priority: Int
    public let role: ClauseRole
    public let isRetake: Bool
    public let visualQuery: String?

    public var durationMs: Int { max(0, endMs - startMs) }
}

public struct EDLResponse: Codable, Sendable {
    public let clauses: [EDLClause]
}

public struct ResolvedBRollSlot: Codable, Sendable, Identifiable {
    public let id: UUID
    public let clauseId: Int
    public let assetLocalIdentifier: String
    public let clipStartMs: Int
    public let durationMs: Int
    public let similarityScore: Float
    public let query: String

    public init(
        id: UUID = UUID(),
        clauseId: Int,
        assetLocalIdentifier: String,
        clipStartMs: Int,
        durationMs: Int,
        similarityScore: Float,
        query: String
    ) {
        self.id = id
        self.clauseId = clauseId
        self.assetLocalIdentifier = assetLocalIdentifier
        self.clipStartMs = clipStartMs
        self.durationMs = durationMs
        self.similarityScore = similarityScore
        self.query = query
    }
}

public struct FinalRenderPlan: Codable, Sendable {
    public let mode: VideoMode
    public let targetSec: Int
    public let captionPreset: CaptionPreset
    public let keptClauses: [EDLClause]
    public let brollSlots: [ResolvedBRollSlot]
    public let sourceMediaURL: URL
}
