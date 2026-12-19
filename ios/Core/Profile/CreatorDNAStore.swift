import Foundation
import Observation

/// The capture choices the Record HUD remembers between sessions.
public struct OneTapDefaults: Codable, Sendable, Equatable {
    public var outputFormat: OutputFormat
    /// `nil` means "Auto": the director picks the template.
    public var templateId: String?
    public var mode: VideoMode

    public init(outputFormat: OutputFormat = .video, templateId: String? = nil, mode: VideoMode = .talkingHeadBRoll) {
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
        var pendingPreset: Bool?
        var clones: [CreatorDNA]?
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
    public private(set) var clones: [CreatorDNA]
    var capturePresets: [CreatorDNA] { CreatorDNA.retentionPresets + clones }
    public private(set) var templatesFetchedAt: Date?
    public private(set) var defaults: OneTapDefaults
    /// Last persistence error, if any (the store keeps working in memory).
    public private(set) var lastError: String?

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var pendingPreset: Bool
    @ObservationIgnored private var presetUpload: Task<CreatorDNA, Error>?

    public static let fileName = "creator_profile.json"

    public init(directory: URL = .applicationSupportDirectory) {
        fileURL = directory.appendingPathComponent(Self.fileName)
        let snapshot = Self.read(fileURL)
        let installID = snapshot?.profileId ?? "creator-\(UUID().uuidString.lowercased())"
        profileId = installID
        activeDNA = snapshot?.activeDNA ?? CreatorDNA.shopUGC.reassigned(to: installID)
        pendingPreset = snapshot?.pendingPreset ?? false
        clones = snapshot?.clones ?? []
        templates = snapshot?.templates ?? []
        presets = snapshot?.presets ?? []
        defaults = snapshot?.defaults ?? OneTapDefaults()
        templatesFetchedAt = snapshot?.templatesFetchedAt
        if snapshot?.activeDNA == nil { persist() }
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
        pendingPreset = false
        presetUpload = nil
        activeDNA = (dna ?? .shopUGC).reassigned(to: profileId)
        persist()
    }

    /// Keep preset selection local and instant. Sync once before the next
    /// server operation so older, higher-version DNA cannot override a switch.
    func selectPreset(_ preset: CreatorDNA) {
        activeDNA = preset.reassigned(to: profileId)
        pendingPreset = true
        presetUpload = nil
        persist()
    }

    func saveClone(_ dna: CreatorDNA) {
        clones.removeAll { $0.id == dna.id }
        clones.insert(dna, at: 0)
        selectPreset(dna)
    }

    func deleteClone(_ dna: CreatorDNA) {
        guard let index = clones.firstIndex(where: { $0.id == dna.id }) else { return }
        clones.remove(at: index)
        if activeDNA?.id == dna.id {
            selectPreset(.shopUGC)
        } else {
            persist()
        }
    }

    func syncPreset(using client: CutRollV2Client) async throws {
        guard pendingPreset, let selected = activeDNA else { return }
        let upload = presetUpload ?? Task { try await client.saveProfile(selected) }
        presetUpload = upload
        do {
            let saved = try await upload.value
            if pendingPreset, activeDNA == selected { setActiveDNA(saved) }
        } catch {
            if activeDNA == selected { presetUpload = nil }
            throw error
        }
    }

    func sendFeedback(
        _ type: FeedbackEventType, beat: EDLBeat? = nil, source: BeatSource? = nil,
        overlayType: OverlayType? = nil, memeId: String? = nil, templateId: String? = nil,
        notes: String? = nil, using client: CutRollV2Client
    ) async throws {
        try await syncPreset(using: client)
        guard let dna = activeDNA else { return }
        let request = ProfileFeedbackRequest(
            profileId: dna.profileId, eventType: type, beatId: beat?.id, source: source ?? beat?.source,
            overlayType: overlayType ?? beat?.overlay?.type, memeId: memeId ?? beat?.overlay?.memeId,
            templateId: templateId, captionStyle: nil, notes: notes, currentDNA: dna
        )
        let response = try await client.sendFeedback(request)
        if !pendingPreset { applyServerUpdate(response.dna) }
    }

    /// Only apply feedback for the active profile in version order.
    @discardableResult
    public func applyServerUpdate(_ dna: CreatorDNA) -> Bool {
        guard let current = activeDNA,
              current.profileId == dna.profileId,
              dna.version >= current.version else { return false }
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

    /// Restores the starter style while keeping the install identity.
    public func reset() {
        activeDNA = CreatorDNA.shopUGC.reassigned(to: profileId)
        pendingPreset = false
        presetUpload = nil
        templates = []
        presets = []
        clones = []
        templatesFetchedAt = nil
        defaults = OneTapDefaults()
        persist()
    }

    private func persist() {
        let snapshot = Snapshot(
            profileId: profileId, activeDNA: activeDNA, pendingPreset: pendingPreset, clones: clones,
            templates: templates,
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
    // Mirror the server preset so the first recording needs no catalog fetch.
    static let founderVlog = CreatorDNA(
        profileId: "founder_vlog", displayName: "Founder Vlog", avgShotMs: 1650,
        cutEnergy: .fast, humorStyle: .founderDirect, memeDensity: 0.08,
        overlayFrequency: 0.55, captionStyle: .cleanBold,
        visualVibe: "Daylight desk shots, handheld demos and crisp metrics.",
        pacingNotes: "Lead with the result. Cut to proof on each number.",
        preferredSources: [.talkingHead, .cameraRoll, .textCard], avoidTags: ["slapstick", "glitch"]
    )

    /// The same DNA under another profile id (version and traits unchanged).
    func reassigned(to profileId: String, displayName: String? = nil) -> CreatorDNA {
        CreatorDNA(
            profileId: profileId, displayName: displayName ?? self.displayName, avgShotMs: avgShotMs,
            cutEnergy: cutEnergy, humorStyle: humorStyle, memeDensity: memeDensity,
            overlayFrequency: overlayFrequency, captionStyle: captionStyle, visualVibe: visualVibe,
            pacingNotes: pacingNotes, preferredSources: preferredSources, avoidTags: avoidTags,
            version: version, id: id, name: name, maxPauseMs: maxPauseMs,
            targetCutCadenceSec: targetCutCadenceSec, hookCutCadenceSec: hookCutCadenceSec,
            zoomScale: zoomScale, zoomFrequency: zoomFrequency, brollConfidenceThreshold: brollConfidenceThreshold,
            allowAIVideo: allowAIVideo, allowTextCards: allowTextCards, seamlessLoop: seamlessLoop
        )
    }
}
