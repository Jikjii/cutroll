import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct CaptureSource: Hashable {
    let url: URL
    let isVideo: Bool
}

private struct ImportedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            // The picker's URL expires when this closure returns.
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(file.file.pathExtension)
            try FileManager.default.copyItem(at: file.file, to: destination)
            return ImportedMovie(url: destination)
        }
    }
}

@MainActor @Observable
private final class VoiceRecorder {
    private var recorder: AVAudioRecorder?
    var isRecording: Bool { recorder != nil }

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw CutError.message("Allow microphone access in Settings to record a voice note.")
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ])
            guard recorder.record() else { throw CutError.message("Couldn’t start recording.") }
            self.recorder = recorder
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
    }

    func stop() -> URL? {
        guard let recorder else { return nil }
        recorder.stop()
        self.recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return recorder.url
    }
}

struct CaptureView: View {
    let library: CameraRollIndexer
    let encoder: MobileCLIPEncoder
    let index: VectorIndex
    let pipeline: any MediaPipelineBridge

    @State private var recorder = VoiceRecorder()
    @State private var pickedItem: PhotosPickerItem?
    @State private var source: CaptureSource?
    @State private var busy = false
    @State private var showPlans = false
    @State private var errorMessage: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    Button {
                        library.start()
                    } label: {
                        Label("Indexed \(library.indexedCount) / \(library.totalCount) clips",
                              systemImage: library.isReadyForFirstCut ? "checkmark.circle.fill" : "photo.stack")
                            .font(.subheadline.monospacedDigit())
                            .padding(.vertical, 9).padding(.horizontal, 14)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(library.isScanning || recorder.isRecording)
                    if let issue = library.issue {
                        Text(issue).font(.footnote).foregroundStyle(.secondary)
                    }
                    Text(recorder.isRecording ? "Listening…" : "Start with your story")
                        .font(.largeTitle.bold()).padding(.top, 16)
                    Button {
                        if let url = recorder.stop() {
                            source = CaptureSource(url: url, isVideo: false)
                        } else {
                            busy = true
                            Task {
                                defer { busy = false }
                                do { try await recorder.start() }
                                catch { errorMessage = error.localizedDescription }
                            }
                        }
                    } label: {
                        VStack(spacing: 26) {
                            Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                                .font(.system(size: 62, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 156, height: 156)
                                .background(.red.gradient, in: Circle())
                                .padding(10)
                                .overlay(Circle().stroke(.red.opacity(0.3), lineWidth: 4))
                            Text(recorder.isRecording ? "Stop Recording" : "Record Voice Note")
                                .font(.title2.bold())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    if busy { ProgressView() }
                    PhotosPicker(selection: $pickedItem, matching: .videos) {
                        Label("Import Talking-Head Video", systemImage: "video.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(busy || recorder.isRecording)
                    Text("Your videos stay on this device. Only the transcript and edit settings go to the editing service.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(24)
            }
            .navigationTitle("CutRoll")
            .toolbar {
                Button("Plans", systemImage: "crown") { showPlans = true }
                    .disabled(recorder.isRecording)
            }
            .sheet(isPresented: $showPlans) { PaywallView() }
            .navigationDestination(item: $source) { media in
                ConfigureView(source: media, library: library, encoder: encoder, index: index, pipeline: pipeline)
            }
            .task { library.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, let url = recorder.stop() {
                    source = CaptureSource(url: url, isVideo: false)
                }
            }
            .onChange(of: source) { previous, current in
                if let previous, current == nil { try? FileManager.default.removeItem(at: previous.url) }
            }
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                busy = true
                Task {
                    defer { busy = false; pickedItem = nil }
                    do {
                        guard let movie = try await item.loadTransferable(type: ImportedMovie.self) else {
                            throw CutError.message("Choose a video that’s available in Photos.")
                        }
                        source = CaptureSource(url: movie.url, isVideo: true)
                    } catch { errorMessage = error.localizedDescription }
                }
            }
            .cutAlert($errorMessage)
        }
    }
}

enum CutError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

extension View {
    func cutAlert(_ message: Binding<String?>) -> some View {
        alert("CutRoll", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
