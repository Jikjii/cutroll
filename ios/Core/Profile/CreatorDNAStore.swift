import Foundation
import Observation

/// The capture choices the Record HUD remembers between sessions.
public struct OneTapDefaults: Codable, Sendable, Equatable {
    public var outputFormat: OutputFormat
    /// `nil` means "Auto": the director picks the template.
    public var templateId: String?
    public var mode: VideoMode

    public init(outputFormat: OutputFormat = .video, templateId: String? = nil, mode: VideoMode = .voiceoverBRoll) {
        self.outputFormat = outputFormat
        self.templateId = templateId
        self.mode = mode
    }
}

/// Local persistence for the creator's active `CreatorDNA`, cached template
/// blueprints and starter presets, and the HUD defaults. Stored as one JSON
/// file in Application Support, written atomically on every change.
@MainActor @Observable
public final class CreatorDNAStore {
    struct Snapshot: Codable, Equatable {
        var profileId: String
        var activeDNA: CreatorDNA?
        var templates: [TemplateBlueprint]
        var presets: [CreatorDNA]
        var defaults: OneTapDefaults
        var templatesFetchedAt: Date?
    }

    /// Stable anonymous id for this install, sent as the profile id.
    public private(set) var profileId: String
    public private(set) var activeDNA: CreatorDNA?
    public private(set) var templates: [TemplateBlueprint]
    public private(set) var presets: [CreatorDNA]
    public private(set) var templatesFetchedAt: Date?
    public private(set) var defaults: OneTapDefaults
    /// Last persistence error, if any (the store keeps working in memory).
    public private(set) var lastError: String?

    @ObservationIgnored private let fileURL: URL

    public static let fileName = "creator_profile.json"

    public init(directory: URL = .applicationSupportDirectory) {
        fileURL = directory.appendingPathComponent(Self.fileName)
        let snapshot = Self.read(fileURL)
        profileId = snapshot?.profileId ?? "creator-\(UUID().uuidString.lowercased())"
        activeDNA = snapshot?.activeDNA
        templates = snapshot?.templates ?? []
        presets = snapshot?.presets ?? []
        defaults = snapshot?.defaults ?? OneTapDefaults()
        templatesFetchedAt = snapshot?.templatesFetchedAt
        if snapshot == nil { persist() }
    }

    /// Changes the remembered HUD choices and saves them.
    public func updateDefaults(_ change: (inout OneTapDefaults) -> Void) {
        var updated = defaults
        change(&updated)
        guard updated != defaults else { return }
        defaults = updated
        persist()
    }

    /// Templates for one output format, in server order.
    public func templates(for format: OutputFormat) -> [TemplateBlueprint] {
        templates.filter { $0.format == format }
    }

    public var selectedTemplate: TemplateBlueprint? {
        defaults.templateId.flatMap { id in templates.first { $0.templateId == id } }
    }

    /// Adopts a DNA (a starter preset, an analyzed profile or a feedback
    /// update). Presets are re-keyed to this install's profile id so feedback
    /// learns into the creator's own profile, not the shared preset.
    public func setActiveDNA(_ dna: CreatorDNA?) {
        activeDNA = dna.map { $0.profileId == profileId ? $0 : $0.reassigned(to: profileId) }
        persist()
    }

    /// Applies a learned DNA returned by `/v2/profile/feedback`. Ignored when
    /// there is no active DNA, when it is for another profile or older, or when
    /// the server learned from a different base style (it seeds unknown
    /// profiles from its first preset, which must not replace a vibe the
    /// creator picked locally).
    @discardableResult
    public func applyServerUpdate(_ dna: CreatorDNA) -> Bool {
        guard let current = activeDNA,
              current.profileId == dna.profileId,
              dna.version >= current.version,
              current.visualVibe == dna.visualVibe,
              current.humorStyle == dna.humorStyle else { return false }
        setActiveDNA(dna)
        return true
    }

    public func cacheTemplates(_ blueprints: [TemplateBlueprint], fetchedAt: Date = Date()) {
        // Merge by id so fetching one format does not drop the other's cache.
        let incomingFormats = Set(blueprints.map(\.format))
        let incomingIDs = Set(blueprints.map(\.templateId))
        templates = templates.filter { !incomingFormats.contains($0.format) && !incomingIDs.contains($0.templateId) }
            + blueprints
        templatesFetchedAt = fetchedAt
        if let id = defaults.templateId, !templates.contains(where: { $0.templateId == id }) {
            defaults.templateId = nil
        }
        persist()
    }

    public func cachePresets(_ dnas: [CreatorDNA]) {
        presets = dnas
        persist()
    }

    /// True when the template cache is older than `maxAge` (or empty).
    public func templatesAreStale(maxAge: TimeInterval = 6 * 60 * 60, now: Date = Date()) -> Bool {
        guard let templatesFetchedAt, !templates.isEmpty else { return true }
        return now.timeIntervalSince(templatesFetchedAt) > maxAge
    }

    /// Clears everything except the profile id.
    public func reset() {
        activeDNA = nil
        templates = []
        presets = []
        templatesFetchedAt = nil
        defaults = OneTapDefaults()
        persist()
    }

    private func persist() {
        let snapshot = Snapshot(
            profileId: profileId, activeDNA: activeDNA, templates: templates,
            presets: presets, defaults: defaults, templatesFetchedAt: templatesFetchedAt
        )
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            print("[DNA STORE] save failed: \(error)")
        }
    }

    private static func read(_ url: URL) -> Snapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            print("[DNA STORE] ignoring unreadable profile: \(error)")
            return nil
        }
    }
}

extension CreatorDNA {
    /// The same DNA under another profile id (version and traits unchanged).
    func reassigned(to profileId: String, displayName: String? = nil) -> CreatorDNA {
        CreatorDNA(
            profileId: profileId, displayName: displayName ?? self.displayName, avgShotMs: avgShotMs,
            cutEnergy: cutEnergy, humorStyle: humorStyle, memeDensity: memeDensity,
            overlayFrequency: overlayFrequency, captionStyle: captionStyle, visualVibe: visualVibe,
            pacingNotes: pacingNotes, preferredSources: preferredSources, avoidTags: avoidTags,
            version: version
        )
    }
}
