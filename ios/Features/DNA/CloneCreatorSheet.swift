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
    @State private var formatId: String?
    @State private var introEnabled = false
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let result { saveBar(result.dna) }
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
        let dna = response.dna.configured(formatId: formatId, introEnabled: introEnabled)
        let initial = dna.name.drop(while: { $0 == "@" }).prefix(1).uppercased()
        return VStack(spacing: 16) {
            VStack(spacing: 6) {
                AsyncImage(url: dna.avatarUrl.flatMap { URL(string: $0) }) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Circle().fill(Color.accentColor.opacity(0.14))
                            .overlay(Text(initial).font(.title.bold()).foregroundStyle(.tint))
                    }
                }
                .frame(width: 76, height: 76)
                .clipShape(Circle())
                .accessibilityHidden(true)
                Text(dna.name).font(.title3.bold())
                Text(stats.styleSummary)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)

            if !dna.formats.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(dna.formats) { format in
                        formatCard(format, selected: format.id == dna.selectedFormatId)
                    }
                }
            }
            if dna.signatureIntro.type != .none {
                Toggle(isOn: $introEnabled) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles").foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Signature Intro").font(.subheadline.bold())
                            Text(dna.signatureIntro.label).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .tint(Color.accentColor)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.thinMaterial, in: Capsule())
            }
            DisclosureGroup("View pacing DNA") {
                VStack(spacing: 12) {
                    LabeledContent("Hook shot length", value: String(format: "%.2f s", dna.hookCutCadenceSec))
                    LabeledContent("Average shot", value: String(format: "%.2f s", stats.avgCutCadenceSec))
                    LabeledContent("Max pause", value: "\(stats.maxPauseMs) ms")
                    LabeledContent("Punch-ins", value: String(format: "%.0f%% at %.2f×", dna.zoomFrequency * 100, dna.zoomScale))
                    LabeledContent("Meme density", value: dna.memeDensity.formatted(.percent.precision(.fractionLength(0))))
                    if response.cacheHit == true {
                        Label("Instant match", systemImage: "bolt.fill").foregroundStyle(.secondary)
                    }
                }
                .monospacedDigit().padding(.top, 10)
            }
            .font(.subheadline)
        }
    }

    private func formatCard(_ format: CreatorFormat, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Button {
            formatId = format.id
        } label: {
            Rectangle().fill(Color.indigo.gradient)
                .frame(height: 138)
                .overlay {
                    AsyncImage(url: format.thumbnailUrl.flatMap { URL(string: $0) }) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Image(systemName: "film.stack").font(.title).opacity(0.45)
                        }
                    }
                }
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.82)],
                                        startPoint: .top, endPoint: .bottom))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(format.title).font(.headline).lineLimit(2)
                        Text(format.vibeTag).font(.caption.weight(.medium)).opacity(0.9)
                    }
                    .multilineTextAlignment(.leading).padding(12)
                }
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                            .font(.title3).padding(10)
                    }
                }
                .foregroundStyle(.white)
                .clipShape(shape)
                .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 3))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(format.title), \(format.vibeTag)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func saveBar(_ dna: CreatorDNA) -> some View {
        VStack(spacing: 10) {
            Button {
                store.saveClone(dna.configured(formatId: formatId, introEnabled: introEnabled))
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
                input = ""
            }
            .font(.subheadline)
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
        .background(.regularMaterial)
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
            let analysis: CloneCreatorResponse
            if files.isEmpty {
                analysis = try await client.cloneCreator(tiktokInput: trimmed)
            } else {
                analysis = try await client.cloneCreator(files: files)
            }
            formatId = analysis.dna.selectedFormatId
            introEnabled = analysis.dna.signatureIntro.enabled
            result = analysis
        } catch CutRollV2Client.ClientError.http(_, let detail?) {
            message = detail
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
