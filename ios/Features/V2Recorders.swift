import AVFoundation
import CoreTransferable
import Foundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A video picked from Photos, copied to a temporary file we own.
struct V2PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            // The picker's URL expires when this closure returns.
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(file.file.pathExtension.isEmpty ? "mov" : file.file.pathExtension)
            try FileManager.default.copyItem(at: file.file, to: destination)
            return V2PickedMovie(url: destination)
        }
    }
}

/// Voiceover capture: AAC audio straight to a temporary file.
@MainActor @Observable
final class V2VoiceRecorder {
    private var recorder: AVAudioRecorder?
    var isRecording: Bool { recorder != nil }

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw CutError.message("Allow microphone access in Settings to record a voiceover.")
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

/// Talking Head capture: front camera + microphone into a .mov file.
/// All AVCaptureSession work runs on a private serial queue.
final class TalkingHeadCamera: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "com.cutroll.talking-head-camera")
    private let lock = NSLock()
    private var configured = false
    private var pendingStop: CheckedContinuation<URL, Error>?

    /// Asks for camera + microphone access and starts the preview.
    func startPreview() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw CutError.message("Allow camera access in Settings to record a talking-head video.")
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw CutError.message("Allow microphone access in Settings to record your voice.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.configureIfNeeded()
                    if !self.session.isRunning { self.session.startRunning() }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopPreview() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func startRecording() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.configured, self.session.isRunning, !self.output.isRecording else {
                    continuation.resume(throwing: CutError.message("The camera isn’t ready yet."))
                    return
                }
                if let connection = self.output.connection(with: .video) {
                    if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
                    if connection.isVideoMirroringSupported {
                        connection.automaticallyAdjustsVideoMirroring = false
                        connection.isVideoMirrored = true
                    }
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
                self.output.startRecording(to: url, recordingDelegate: self)
                continuation.resume()
            }
        }
    }

    /// Stops recording and returns the finished movie file.
    func stopRecording() async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            lock.lock()
            let busy = pendingStop != nil
            if !busy { pendingStop = continuation }
            lock.unlock()
            guard !busy else {
                continuation.resume(throwing: CutError.message("Already stopping."))
                return
            }
            queue.async {
                if self.output.isRecording {
                    self.output.stopRecording()
                } else {
                    self.takePendingStop()?.resume(throwing: CutError.message("Nothing was recorded."))
                }
            }
        }
    }

    var isRecording: Bool { output.isRecording }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let continuation = takePendingStop()
        if let error {
            let finished = (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false
            guard finished else {
                try? FileManager.default.removeItem(at: outputFileURL)
                continuation?.resume(throwing: error)
                return
            }
        }
        if let continuation {
            continuation.resume(returning: outputFileURL)
        } else {
            // Stopped by the system (interruption) with nobody waiting.
            try? FileManager.default.removeItem(at: outputFileURL)
        }
    }

    private func takePendingStop() -> CheckedContinuation<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let continuation = pendingStop
        pendingStop = nil
        return continuation
    }

    private func configureIfNeeded() throws {
        guard !configured else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video) else {
            throw CutError.message("No camera is available on this device.")
        }
        let video = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(video) else { throw CutError.message("Couldn’t use the camera.") }
        session.addInput(video)
        if let microphone = AVCaptureDevice.default(for: .audio),
           let audio = try? AVCaptureDeviceInput(device: microphone),
           session.canAddInput(audio) {
            session.addInput(audio)
        }
        guard session.canAddOutput(output) else { throw CutError.message("Couldn’t record video.") }
        session.addOutput(output)
        configured = true
    }
}

/// Live camera preview for the Record HUD.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            // swiftlint:disable:next force_cast
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}
