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
    @State private var pickedVideo: PhotosPickerItem?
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

    private var mode: VideoMode { store.defaults.mode }
    private var isRecording: Bool { voice.isRecording || cameraRecording }

    var body: some View {
        NavigationStack {
            ZStack {
                background
                VStack(spacing: 18) {
                    indexChip
                    HStack(spacing: 8) {
                        styleMenu
                        Button("Clone a Creator", systemImage: "plus") { showClone = true }
                            .font(.subheadline.bold())
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .layoutPriority(1)
                    }
                    .disabled(busy || isRecording || director.isWorking)
                    pills
                    Spacer()
                    if director.isWorking {
                        OneTapProgressHUD(stage: director.stage, detail: director.detail)
                            .transition(.scale.combined(with: .opacity))
                    } else {
                        Text(isRecording ? "Recording… tap to finish" : "Tap to record")
                            .font(.title3.bold())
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
            .task(id: mode) { await updateCamera() }
            .onChange(of: take) { previous, current in
                if let previous, current == nil { try? FileManager.default.removeItem(at: previous.recordingURL) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, isRecording { stopAndDirect() }
            }
            .onChange(of: pickedVideo) { _, item in
                guard let item else { return }
                importVideo(item)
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
        .disabled(isRecording || director.isWorking)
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
            if mode == .talkingHeadBRoll {
                PhotosPicker(selection: $pickedVideo, matching: .videos) {
                    Label("Import Talking Head from Photos", systemImage: "photo.on.rectangle")
                        .font(.footnote.weight(.semibold))
                }
                .disabled(isRecording || director.isWorking)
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
        guard mode == .talkingHeadBRoll else {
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

    private func importVideo(_ item: PhotosPickerItem) {
        busy = true
        Task {
            defer { busy = false; pickedVideo = nil }
            do {
                guard let movie = try await item.loadTransferable(type: V2PickedMovie.self) else {
                    throw CutError.message("Choose a video that’s available in Photos.")
                }
                run(movie.url, mode: .talkingHeadBRoll)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func run(_ url: URL, mode: VideoMode) {
        pipeline?.cancel()
        pipeline = Task {
            do {
                take = try await director.direct(recording: url, mode: mode)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: url)
            } catch {
                try? FileManager.default.removeItem(at: url)
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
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

    private static let steps: [OneTapStage] = [.listening, .auditing, .directing]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.steps, id: \.step) { step in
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
