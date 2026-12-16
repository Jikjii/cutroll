import SwiftUI

struct ConfigureView: View {
    let source: CaptureSource
    let library: CameraRollIndexer
    let encoder: MobileCLIPEncoder
    let index: VectorIndex
    let pipeline: any MediaPipelineBridge

    @State private var mode: VideoMode
    @State private var duration: TargetDuration = .s30
    @State private var preset: CaptionPreset = .cleanBold
    @State private var status: String?
    @State private var errorMessage: String?
    @State private var draft: CutDraft?
    @State private var generation: Task<Void, Never>?

    init(source: CaptureSource, library: CameraRollIndexer, encoder: MobileCLIPEncoder,
         index: VectorIndex, pipeline: any MediaPipelineBridge) {
        self.source = source
        self.library = library
        self.encoder = encoder
        self.index = index
        self.pipeline = pipeline
        _mode = State(initialValue: source.isVideo ? .talkingHeadBRoll : .voiceoverBRoll)
    }

    var body: some View {
        Form {
            Section("Mode") {
                modeButton(.talkingHeadBRoll, "Talking Head + B-Roll", "person.crop.rectangle")
                    .disabled(!source.isVideo)
                modeButton(.voiceoverBRoll, "Voiceover + B-Roll", "waveform")
            }
            Section("Target Duration") {
                HStack {
                    ForEach(TargetDuration.allCases, id: \.self) { value in
                        Button {
                            duration = value
                        } label: {
                            Text("\(value.rawValue)s").font(.headline)
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                                .foregroundStyle(value == duration ? Color.black : Color.primary)
                                .background(value == duration ? Color.accentColor : Color.secondary.opacity(0.12),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(value == duration ? .isSelected : [])
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                Picker("Caption Preset", selection: $preset) {
                    Text("Clean Bold").tag(CaptionPreset.cleanBold)
                    Text("Highlight Pop").tag(CaptionPreset.highlightPop)
                    Text("Minimal Sub").tag(CaptionPreset.minimalSub)
                }
            } footer: {
                if library.indexedCount == 0 {
                    Text(library.issue ?? "No B-roll is indexed yet. Voiceover requires at least one clip.")
                } else {
                    Text("Indexed \(library.indexedCount) / \(library.totalCount) clips")
                }
            }
        }
        .navigationTitle("Configure")
        .disabled(status != nil)
        .safeAreaInset(edge: .bottom) {
            Button {
                generation = Task { await generate() }
            } label: {
                HStack {
                    if let status {
                        ProgressView().tint(.black)
                        Text(status)
                    } else {
                        Label("Generate", systemImage: "wand.and.stars")
                    }
                }
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .foregroundStyle(.black)
            .disabled(status != nil || (mode == .voiceoverBRoll && library.indexedCount == 0))
            .padding()
        }
        .navigationDestination(item: $draft) { cut in
            ReviewExportView(draft: cut, pipeline: pipeline)
        }
        .onDisappear { generation?.cancel() }
        .cutAlert($errorMessage)
    }

    private func modeButton(_ value: VideoMode, _ title: String, _ icon: String) -> some View {
        Button {
            mode = value
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if mode == value { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(mode == value ? .isSelected : [])
    }

    private func generate() async {
        defer { status = nil }
        do {
            status = "Checking audio…"
            let ranges = try await pipeline.detectSpeechRanges(
                url: source.url, minSilenceMs: 250, preRollMs: 45, postRollMs: 55
            )
            guard !ranges.isEmpty else { throw CutError.message("No speech detected in this recording.") }
            status = "Transcribing…"
            let words = try await pipeline.transcribe(url: source.url)
            guard !words.isEmpty else { throw CutError.message("Couldn’t find any spoken words.") }
            try Task.checkCancellation()
            status = "Building your cut…"
            let request = EDLRequest(words: words, targetSec: duration.rawValue, mode: mode)
            let edit = try await EDLClient().generate(request)
            let clauses = pipeline.solve(clauses: edit.clauses, targetSec: duration.rawValue, toleranceMs: 1500)
            guard !clauses.isEmpty else { throw CutError.message("No usable takes found. Try another recording.") }
            status = "Matching B-roll…"
            let matcher = BRollMatcher(encoder: encoder, index: index)
            if library.indexedCount > 0 {
                try await matcher.match(keptClauses: clauses)
            }
            try Task.checkCancellation()
            if mode == .voiceoverBRoll, matcher.slots.isEmpty {
                throw CutError.message("No videos long enough for this voiceover. Add longer clips or try again as indexing continues.")
            }
            draft = CutDraft(source: source.url, mode: mode, targetSec: duration.rawValue,
                             preset: preset, clauses: clauses, words: words, matcher: matcher)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}
