import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Lightweight Creator DNA sheet: pick a starter vibe, or import 2–3
/// reference clips / a selfie and let `/v2/profile/analyze` learn the style.
struct CreatorDNASheet: View {
    let director: OneTapDirector

    @Environment(\.dismiss) private var dismiss
    @State private var picked: [PhotosPickerItem] = []
    @State private var notes = ""
    @State private var analyzing: String?
    @State private var message: String?

    private var store: CreatorDNAStore { director.store }

    nonisolated static func title(for dna: CreatorDNA) -> String {
        dna.displayName == dna.profileId || dna.displayName.isEmpty ? "My style" : dna.displayName
    }

    var body: some View {
        NavigationStack {
            List {
                if let dna = store.activeDNA {
                    Section("Active style") {
                        DNASummary(dna: dna)
                        Button("Clear style", role: .destructive) { store.setActiveDNA(nil) }
                    }
                }
                Section {
                    PhotosPicker(selection: $picked, maxSelectionCount: 3,
                                 matching: .any(of: [.videos, .images])) {
                        Label(picked.isEmpty ? "Choose 2–3 of your videos or a selfie"
                                             : "\(picked.count) selected",
                              systemImage: "person.crop.square.badge.camera")
                    }
                    TextField("Anything else? e.g. “dry humor, no memes”", text: $notes, axis: .vertical)
                        .lineLimit(1...3)
                    Button {
                        Task { await analyze() }
                    } label: {
                        HStack {
                            if let analyzing {
                                ProgressView()
                                Text(analyzing)
                            } else {
                                Label("Learn my style", systemImage: "wand.and.stars")
                            }
                        }
                    }
                    .disabled(picked.isEmpty || analyzing != nil)
                } header: {
                    Text("Match my style")
                } footer: {
                    Text("A few frames and the transcript of each clip are sent for analysis. A selfie also becomes your reference face for AI shots.")
                }
                Section("Or start from a vibe") {
                    if store.presets.isEmpty {
                        HStack {
                            ProgressView()
                            Text("Loading vibes…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(store.presets) { preset in
                        Button {
                            store.selectPreset(preset)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.displayName).font(.headline)
                                    Text(preset.visualVibe).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if store.activeDNA?.visualVibe == preset.visualVibe {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle("Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .disabled(analyzing != nil)
            .task { director.refreshCatalog() }
            .cutAlert($message)
        }
        .presentationDetents([.medium, .large])
    }

    private func analyze() async {
        defer { analyzing = nil }
        var frames = [String]()
        var transcripts = [String]()
        do {
            for (offset, item) in picked.enumerated() {
                analyzing = "Reading \(offset + 1) of \(picked.count)…"
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }),
                   let movie = try await item.loadTransferable(type: V2PickedMovie.self) {
                    defer { try? FileManager.default.removeItem(at: movie.url) }
                    frames += await Self.referenceFrames(from: movie.url)
                    if let words = try? await LocalTranscriber().transcribe(url: movie.url), !words.isEmpty {
                        transcripts.append(words.map(\.text).joined(separator: " "))
                    }
                } else if let data = try await item.loadTransferable(type: Data.self),
                          let image = FrameImaging.thumbnail(data, maxPixelSize: 720) {
                    if let jpeg = Self.referenceJPEG(image) { frames.append(jpeg) }
                    if let face = ReferenceFaceManager.mostProminentFace(in: image) {
                        let crop = ReferenceFaceManager.squareCrop(
                            around: face.rect, in: CGSize(width: image.width, height: image.height)
                        )
                        _ = try? director.face.save(image: image, faceRect: crop)
                    }
                }
            }
            guard !frames.isEmpty else {
                throw CutError.message("Couldn’t read those items. Try clips saved on this iPhone.")
            }
            analyzing = "Learning your style…"
            try await director.analyzeStyle(
                frames: Array(frames.prefix(9)), transcripts: transcripts,
                notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : notes
            )
            picked = []
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    /// Three keyframes (20/50/80%) per reference clip.
    private static func referenceFrames(from url: URL) async -> [String] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return [] }
        let frames = await KeyframeSampling.frames(
            of: asset, atMs: KeyframeSampling.times(durationMs: Int(duration.seconds * 1000)),
            maximumSize: CGSize(width: 720, height: 720)
        )
        return frames.compactMap { referenceJPEG($0.image) }
    }

    private static func referenceJPEG(_ image: CGImage) -> String? {
        let longSide = CGFloat(max(image.width, image.height))
        let scale = min(1, 512 / max(1, longSide))
        let size = CGSize(width: (CGFloat(image.width) * scale).rounded(),
                          height: (CGFloat(image.height) * scale).rounded())
        guard let scaled = FrameImaging.aspectFill(image, to: size),
              let data = FrameImaging.jpegData(scaled, quality: 0.6) else { return nil }
        return data.base64EncodedString()
    }
}

private struct DNASummary: View {
    let dna: CreatorDNA

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(CreatorDNASheet.title(for: dna)).font(.headline)
            Text(dna.visualVibe).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Tag(text: dna.cutEnergy.rawValue.capitalized)
                Tag(text: "~\(String(format: "%.1f", Double(dna.avgShotMs) / 1000))s shots")
                Tag(text: dna.humorStyle.rawValue.replacingOccurrences(of: "_", with: " "))
            }
            Text("Profile v\(dna.version) · keeps learning from your edits")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    private struct Tag: View {
        let text: String
        var body: some View {
            Text(text).font(.caption2.weight(.semibold))
                .padding(.vertical, 3).padding(.horizontal, 7)
                .background(Color.secondary.opacity(0.18), in: Capsule())
        }
    }
}
