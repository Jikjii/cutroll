import PhotosUI
import SwiftUI

struct CloneCreatorSheet: View {
    let store: CreatorDNAStore
    let client: CutRollV2Client

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var picked: [PhotosPickerItem] = []
    @State private var analyzing = false
    @State private var result: CloneCreatorResponse?
    @State private var message: String?
    @FocusState private var editing: Bool

    private var trimmed: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let result {
                        breakdown(result)
                    } else {
                        Text("Paste a TikToker, edit like them")
                            .font(.largeTitle.bold())
                        inputs.disabled(analyzing)
                        if analyzing {
                            ProgressView("Extracting cuts & pacing…")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    if let message {
                        Text(message).font(.callout).foregroundStyle(.red)
                    }
                }
                .padding(22)
            }
            .navigationTitle("Clone a Creator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: analyzing) {
                if analyzing { await analyze() }
            }
        }
    }

    private var inputs: some View {
        VStack(spacing: 16) {
            TextField("TikTok @handle or video link", text: $input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .focused($editing)
                .submitLabel(.go)
                .onSubmit { if !trimmed.isEmpty { analyzing = true } }
            Button { analyzing = true } label: {
                Label("Analyze Style", systemImage: "waveform")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(trimmed.isEmpty)
            Divider()
            PhotosPicker(selection: $picked, maxSelectionCount: 3, matching: .videos,
                         preferredItemEncoding: .current) {
                Label("Or Import Saved TikTok from Photos", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .onChange(of: picked) { _, items in
                if !items.isEmpty { analyzing = true }
            }
            Text("Choose 1–3 MP4 or MOV videos up to 100 MB each. CutRoll uploads the clips and analyzes the first 60 seconds of each. Sampled frames and pacing go to Gemini.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func breakdown(_ response: CloneCreatorResponse) -> some View {
        let stats = response.breakdown
        let dna = response.dna
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("DNA Breakdown").font(.title2.bold())
                if response.cacheHit == true {
                    Label("Instant match", systemImage: "bolt.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.thinMaterial, in: Capsule())
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(dna.name).font(.headline)
                Text("^[\(stats.videosAnalyzed) video](inflect: true) · ^[\(stats.totalCuts) cut](inflect: true)")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(stats.styleSummary)
                Divider()
                LabeledContent("Hook shot length", value: String(format: "%.2f s", stats.hookCutCadenceSec))
                LabeledContent("Average shot", value: String(format: "%.2f s", stats.avgCutCadenceSec))
                LabeledContent("Max pause", value: "\(stats.maxPauseMs) ms")
                LabeledContent("Punch-ins", value: String(format: "%.0f%% at %.2f×", dna.zoomFrequency * 100, dna.zoomScale))
                LabeledContent("Meme density", value: dna.memeDensity.formatted(.percent.precision(.fractionLength(0))))
            }
            .monospacedDigit()
            .padding()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
            Button {
                store.saveClone(dna)
                if let error = store.lastError {
                    message = "Selected for this session, but couldn’t save. \(error)"
                } else {
                    dismiss()
                }
            } label: {
                Text("Save & Edit Like This").bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("Analyze another creator") {
                result = nil
                message = nil
            }
        }
    }

    private func analyze() async {
        editing = false
        message = nil
        var files = [URL]()
        defer {
            for url in files { try? FileManager.default.removeItem(at: url) }
            picked = []
            analyzing = false
        }
        do {
            for item in picked {
                try Task.checkCancellation()
                guard let movie = try await item.loadTransferable(type: V2PickedMovie.self) else {
                    throw CutError.message("Couldn’t read the video. Choose an MP4 or MOV from Photos.")
                }
                files.append(movie.url)
            }
            try Task.checkCancellation()
            if files.isEmpty {
                result = try await client.cloneCreator(tiktokInput: trimmed)
            } else {
                result = try await client.cloneCreator(files: files)
            }
        } catch CutRollV2Client.ClientError.http(_, let detail?) {
            message = detail
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
