import AVFoundation
import PhotosUI
import SwiftUI

/// The 1-tap Record HUD: opens ready to record, with inline pills for format,
/// mode, template and style. Stop runs the whole pipeline and lands straight
/// on Preview & Export, with no Configure screen in between.
///
/// Mount it from the app with:
/// `OneTapCaptureView(library: library, encoder: encoder, index: index, exportBridge: V2ExportPipeline())`
struct OneTapCaptureView: View {
    let library: CameraRollIndexer
    let exportBridge: any V2ExportBridge

    @State private var store: CreatorDNAStore
    @State private var director: OneTapDirector
    @State private var voice = V2VoiceRecorder()
    @State private var camera = TalkingHeadCamera()
    @State private var cameraRecording = false
    @State private var cameraReady = false
    @State private var take: DirectedTake?
    @State private var showStyle = false
    @State private var showClone = false
    @State private var pickedVideos: [PhotosPickerItem] = []
    @State private var pinned: PinnedMovies?
    @State private var selectionCount = 0
    @State private var busy = false
    @State private var pipeline: Task<Void, Never>?
    @State private var errorMessage: String?
    @Environment(\.scenePhase) private var scenePhase

    init(
        library: CameraRollIndexer,
        encoder: MobileCLIPEncoder,
        index: VectorIndex,
        exportBridge: any V2ExportBridge = V2ExportPipeline(),
        store: CreatorDNAStore? = nil,
        client: CutRollV2Client = CutRollV2Client()
    ) {
        self.library = library
        self.exportBridge = exportBridge
        let store = store ?? CreatorDNAStore()
        _store = State(initialValue: store)
        _director = State(initialValue: OneTapDirector(index: index, encoder: encoder, store: store, client: client))
    }

    private var mode: VideoMode { pinned == nil ? store.defaults.mode : .voiceoverBRoll }
    private var isRecording: Bool { voice.isRecording || cameraRecording }
    private var clipCount: String { selectionCount == 1 ? "1 clip" : "\(selectionCount) clips" }

    var body: some View {
        NavigationStack {
            ZStack {
                background
                VStack(spacing: 18) {
                    if selectionCount > 0 {
                        Label("\(clipCount) selected", systemImage: "film.stack")
                            .font(.caption.bold())
                            .padding(.vertical, 5).padding(.horizontal, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    } else {
                        indexChip
                    }
                    HStack(spacing: 8) {
                        styleMenu
                        Button("Clone a Creator", systemImage: "plus") { showClone = true }
                            .font(.subheadline.bold())
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .layoutPriority(1)
                    }
                    .disabled(busy || isRecording || director.isWorking)
                    if let pinned {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(pinned.urls, id: \.self) { url in
                                    ImportThumbnail(url: url)
                                }
                            }
                        }
                    } else {
                        pills
                    }
                    Spacer()
                    if director.isWorking {
                        OneTapProgressHUD(stage: director.stage, detail: director.detail, pinned: pinned != nil)
                            .transition(.scale.combined(with: .opacity))
                    } else {
                        Text(recordPrompt)
                            .font(.title3.bold())
                            .multilineTextAlignment(.center)
                            .shadow(radius: 6)
                    }
                    recordButton
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .animation(.snappy, value: director.stage)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $take) { take in
                V2PreviewView(take: take, director: director, exportBridge: exportBridge)
            }
            .sheet(isPresented: $showStyle) {
                CreatorDNASheet(director: director)
            }
            .sheet(isPresented: $showClone) {
                CloneCreatorSheet(store: store, client: director.client)
            }
            .task {
                library.start()
                director.refreshCatalog()
            }
            .task(id: mode == .talkingHeadBRoll && take == nil) { await updateCamera() }
            .onChange(of: take) { previous, current in
                if let previous, current == nil { try? FileManager.default.removeItem(at: previous.recordingURL) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, isRecording { stopAndDirect() }
            }
            .onChange(of: pickedVideos) { _, items in
                if !items.isEmpty { importVideos(items) }
            }
            .onDisappear {
                pipeline?.cancel()
                camera.stopPreview()
            }
            .cutAlert($errorMessage)
        }
    }

    // MARK: - Pieces

    @ViewBuilder private var background: some View {
        if mode == .talkingHeadBRoll, cameraReady {
            CameraPreview(session: camera.session).ignoresSafeArea()
                .overlay(LinearGradient(colors: [.black.opacity(0.55), .clear, .black.opacity(0.65)],
                                        startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        } else {
            LinearGradient(colors: [Color(white: 0.09), .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
    }

    private var indexChip: some View {
        HStack(spacing: 6) {
            Image(systemName: library.isScanning ? "photo.stack" : "checkmark.circle.fill")
            Text(library.totalCount == 0 && !library.isScanning
                 ? "Camera roll not indexed"
                 : library.isScanning ? "Camera roll \(library.indexedCount)/\(library.totalCount)"
                 : "Camera roll \(library.indexedCount) clips")
                .monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 5).padding(.horizontal, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .onTapGesture { if !library.isScanning { library.start() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(library.issue ?? "Re-scan your camera roll")
    }

    private var styleMenu: some View {
        Menu {
            ForEach(store.capturePresets) { preset in
                Button {
                    store.selectPreset(preset)
                } label: {
                    if store.activeDNA?.id == preset.id {
                        Label(preset.name, systemImage: "checkmark")
                    } else {
                        Text(preset.name)
                    }
                }
            }
            Divider()
            if !store.clones.isEmpty {
                Menu("Delete a clone", systemImage: "trash") {
                    ForEach(store.clones) { clone in
                        Button(clone.name, role: .destructive) { store.deleteClone(clone) }
                    }
                }
            }
            Button("More styles", systemImage: "paintpalette") { showStyle = true }
        } label: {
            HUDPill(icon: "slider.horizontal.3", text: CreatorDNASheet.title(for: store.activeDNA ?? .shopUGC))
        }
    }

    private var pills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Format", selection: binding(\.outputFormat)) {
                        Label("Video", systemImage: "play.rectangle").tag(OutputFormat.video)
                        Label("Carousel", systemImage: "square.stack").tag(OutputFormat.carousel)
                    }
                } label: {
                    HUDPill(icon: store.defaults.outputFormat == .video ? "play.rectangle" : "square.stack",
                            text: store.defaults.outputFormat == .video ? "Video" : "Carousel")
                }
                Menu {
                    Picker("Mode", selection: binding(\.mode)) {
                        Label("Voiceover", systemImage: "waveform").tag(VideoMode.voiceoverBRoll)
                        Label("Talking Head", systemImage: "person.crop.rectangle").tag(VideoMode.talkingHeadBRoll)
                    }
                } label: {
                    HUDPill(icon: mode == .voiceoverBRoll ? "waveform" : "person.crop.rectangle",
                            text: mode == .voiceoverBRoll ? "Voiceover" : "Talking Head")
                }
                Menu {
                    Picker("Template", selection: binding(\.templateId)) {
                        Label("Auto", systemImage: "sparkles").tag(String?.none)
                        ForEach(store.templates(for: store.defaults.outputFormat)) { template in
                            Text(template.name).tag(String?.some(template.templateId))
                        }
                    }
                    Button("Refresh templates", systemImage: "arrow.clockwise") {
                        director.refreshCatalog(force: true)
                    }
                } label: {
                    HUDPill(icon: "rectangle.3.group", text: store.selectedTemplate?.name ?? "Auto")
                }
            }
            .padding(.horizontal, 2)
        }
        .disabled(busy || isRecording || director.isWorking)
    }

    private var recordPrompt: String {
        if isRecording { return "Recording… tap to finish" }
        if !pickedVideos.isEmpty { return "Preparing videos…" }
        if pinned != nil { return "Record Voiceover over your \(clipCount)" }
        return "Tap to record"
    }

    private var recordButton: some View {
        Button {
            if isRecording { stopAndDirect() } else { startRecording() }
        } label: {
            ZStack {
                Circle().stroke(.white.opacity(0.85), lineWidth: 5).frame(width: 92, height: 92)
                RoundedRectangle(cornerRadius: isRecording ? 8 : 38)
                    .fill(.red.gradient)
                    .frame(width: isRecording ? 40 : 76, height: isRecording ? 40 : 76)
                if busy { ProgressView().tint(.white) }
            }
            .animation(.snappy, value: isRecording)
        }
        .buttonStyle(.plain)
        .disabled(busy || director.isWorking)
        .accessibilityLabel(isRecording ? "Stop and edit" : "Record")
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if pinned != nil {
                Button("Clear imported clips", systemImage: "xmark.circle") {
                    pinned = nil
                    selectionCount = 0
                }
                .font(.footnote.weight(.semibold))
                .disabled(busy || isRecording || director.isWorking)
            } else if mode == .talkingHeadBRoll {
                PhotosPicker(selection: $pickedVideos, maxSelectionCount: 10,
                             selectionBehavior: .ordered, matching: .videos) {
                    Label("Import videos from Photos", systemImage: "photo.on.rectangle")
                        .font(.footnote.weight(.semibold))
                }
                .disabled(busy || isRecording || director.isWorking)
            }
            Text("Your recording stays on this device. The director receives the transcript, timing and framing signals, and reference thumbnails.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.top, 6)
    }

    private func binding<Value: Equatable>(_ keyPath: WritableKeyPath<OneTapDefaults, Value>) -> Binding<Value> {
        Binding(
            get: { store.defaults[keyPath: keyPath] },
            set: { value in
                let previousTemplate = store.defaults.templateId
                store.updateDefaults { $0[keyPath: keyPath] = value }
                if (keyPath as AnyKeyPath) == (\OneTapDefaults.outputFormat as AnyKeyPath) {
                    // A template only applies to its own format.
                    store.updateDefaults { $0.templateId = nil }
                }
                if (keyPath as AnyKeyPath) == (\OneTapDefaults.templateId as AnyKeyPath),
                   store.defaults.templateId != previousTemplate {
                    director.sendFeedback(.changedTemplate, templateId: store.defaults.templateId)
                }
            }
        )
    }

    // MARK: - Actions

    private func updateCamera() async {
        guard mode == .talkingHeadBRoll, take == nil else {
            camera.stopPreview()
            cameraReady = false
            return
        }
        do {
            try await camera.startPreview()
            cameraReady = true
        } catch {
            cameraReady = false
            errorMessage = error.localizedDescription
        }
    }

    private func startRecording() {
        busy = true
        Task {
            defer { busy = false }
            do {
                if mode == .talkingHeadBRoll {
                    if !cameraReady { await updateCamera() }
                    try await camera.startRecording()
                    cameraRecording = true
                } else {
                    try await voice.start()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stopAndDirect() {
        let recordingMode = mode
        if recordingMode == .voiceoverBRoll || !cameraRecording {
            guard let url = voice.stop() else { return }
            run(url, mode: .voiceoverBRoll)
            return
        }
        cameraRecording = false
        busy = true
        Task {
            defer { busy = false }
            do {
                let url = try await camera.stopRecording()
                run(url, mode: .talkingHeadBRoll)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func importVideos(_ items: [PhotosPickerItem]) {
        busy = true
        selectionCount = items.count
        pipeline = Task {
            var copies: [URL] = []
            defer {
                for url in copies { try? FileManager.default.removeItem(at: url) }
                pickedVideos = []
                busy = false
            }
            do {
                // Transfer sequentially so iCloud download speed cannot change the edit order.
                for item in items {
                    try Task.checkCancellation()
                    guard let movie = try await item.loadTransferable(type: V2PickedMovie.self) else {
                        throw CutError.message("Choose videos that are available in Photos.")
                    }
                    copies.append(movie.url)
                }
                switch try await OneTapDirector.prepareImport(copies) {
                case .voiceover(let movies):
                    copies.removeAll()
                    pinned = movies
                case .talkingHead(let url):
                    copies.removeAll { $0 == url }
                    run(url, mode: .talkingHeadBRoll)
                }
            } catch {
                selectionCount = 0
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func run(_ url: URL, mode: VideoMode) {
        pipeline = Task {
            defer { if pinned == nil { selectionCount = 0 } }
            do {
                take = try await director.direct(recording: url, mode: mode, pinned: pinned)
                pinned = nil
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: url)
            } catch {
                try? FileManager.default.removeItem(at: url)
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }
}

private struct ImportThumbnail: View {
    let url: URL
    @State private var frame: CGImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.2)
            if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "film")
            }
        }
        .frame(width: 60, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.maximumSize = CGSize(width: 320, height: 320)
            generator.appliesPreferredTrackTransform = true
            frame = try? await generator.image(at: .zero).image
        }
    }
}

/// Small capsule control on the HUD.
struct HUDPill: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(text).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).opacity(0.6)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.15)))
    }
}

/// Live pipeline progress: three steps with the current one spinning.
struct OneTapProgressHUD: View {
    let stage: OneTapStage
    let detail: String?
    var pinned = false

    private var steps: [OneTapStage] {
        pinned ? [.listening, .directing] : [.listening, .auditing, .directing]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(steps, id: \.step) { step in
                HStack(spacing: 10) {
                    ZStack {
                        if step.step < stage.step {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                        } else if step == stage {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "circle").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 22)
                    Text(step.title)
                        .font(.headline)
                        .foregroundStyle(step.step <= stage.step ? Color.primary : Color.secondary)
                }
            }
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(.secondary).padding(.leading, 32)
            }
        }
        .padding(18)
        .frame(maxWidth: 340, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}
