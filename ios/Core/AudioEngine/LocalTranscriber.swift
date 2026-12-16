import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Fully on-device speech-to-text that returns millisecond-timed words.
///
/// * iOS 26+: `SpeechAnalyzer` + `SpeechTranscriber` (time-indexed results).
/// * iOS 18–25 (or when the iOS 26 model is unavailable for the locale):
///   `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`.
///
/// Audio never leaves the device in either path.
public struct LocalTranscriber: Sendable {
    public let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public func transcribe(url: URL) async throws -> [WordToken] {
        if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
            throw AudioEngineError.fileNotFound(url)
        }

        let prepared = try await Self.prepareAudioFile(for: url)
        defer {
            if prepared.isTemporary { try? FileManager.default.removeItem(at: prepared.url) }
        }

        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if let tokens = try await transcribeWithSpeechAnalyzer(audioURL: prepared.url) {
                return tokens
            }
        }
        #endif

        return try await transcribeWithSFSpeechRecognizer(audioURL: prepared.url)
    }

    // MARK: - iOS 26 SpeechAnalyzer path

    #if compiler(>=6.2)
    /// Returns `nil` when SpeechTranscriber cannot serve this device/locale so the
    /// caller can fall back to `SFSpeechRecognizer`.
    @available(iOS 26.0, *)
    private func transcribeWithSpeechAnalyzer(audioURL: URL) async throws -> [WordToken]? {
        guard SpeechTranscriber.isAvailable,
              let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return nil
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            // Model could not be installed (offline, reservation limit, ...): fall back.
            return nil
        }

        let audioFile = try AVAudioFile(forReading: audioURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        // Start consuming results before feeding audio so nothing is dropped.
        let collector = Task { () throws -> [TimedFragment] in
            var fragments: [TimedFragment] = []
            for try await result in transcriber.results where result.isFinal {
                let text = result.text
                for run in text.runs {
                    guard let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self] else { continue }
                    let piece = String(text[run.range].characters)
                    guard !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    let start = range.start.seconds
                    let duration = range.duration.seconds
                    guard start.isFinite, duration.isFinite else { continue }
                    fragments.append(TimedFragment(text: piece, startSec: start, durationSec: max(0, duration)))
                }
            }
            return fragments
        }

        do {
            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw AudioEngineError.transcriptionFailed(error.localizedDescription)
        }

        let fragments = try await collector.value
        return Self.makeTokens(from: fragments)
    }
    #endif

    // MARK: - iOS 18–25 SFSpeechRecognizer path

    private func transcribeWithSFSpeechRecognizer(audioURL: URL) async throws -> [WordToken] {
        try await Self.ensureSpeechAuthorization()

        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
            throw AudioEngineError.recognizerUnavailable
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw AudioEngineError.onDeviceRecognitionUnsupported
        }
        guard recognizer.isAvailable else {
            throw AudioEngineError.recognizerUnavailable
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation

        let box = RecognitionTaskBox()
        let fragments: [TimedFragment] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce(continuation)
                box.task = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        let segments = result.bestTranscription.segments.map {
                            TimedFragment(text: $0.substring, startSec: $0.timestamp, durationSec: $0.duration)
                        }
                        once.resume(returning: segments)
                    } else if let error {
                        let nsError = error as NSError
                        // 1110 = "No speech detected": an empty transcript, not a failure.
                        if nsError.domain == "kAFAssistantErrorDomain", nsError.code == 1110 {
                            once.resume(returning: [])
                        } else {
                            once.resume(throwing: AudioEngineError.transcriptionFailed(error.localizedDescription))
                        }
                    }
                }
            }
        } onCancel: {
            box.task?.cancel()
        }

        withExtendedLifetime(recognizer) {}
        try Task.checkCancellation()
        return Self.makeTokens(from: fragments)
    }

    private static func ensureSpeechAuthorization() async throws {
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        guard status == .authorized else { throw AudioEngineError.speechNotAuthorized }
    }

    // MARK: - Input preparation

    /// Speech APIs want a plain audio file. Video containers (mov/mp4) are
    /// decoded to a temporary 16 kHz mono WAV first.
    private static func prepareAudioFile(for url: URL) async throws -> (url: URL, isTemporary: Bool) {
        let asset = AVURLAsset(url: url)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        if videoTracks.isEmpty, (try? AVAudioFile(forReading: url)) != nil {
            return (url, false)
        }
        let pcm = try await AudioPCMReader.readMono(url: url, sampleRate: 16_000)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cutroll-transcribe-\(UUID().uuidString).wav")
        try AudioPCMReader.writeWAV(samples: pcm.samples, sampleRate: pcm.sampleRate, to: tempURL)
        return (tempURL, true)
    }

    // MARK: - Token building (pure, unit-testable)

    struct TimedFragment: Sendable, Equatable {
        let text: String
        let startSec: Double
        let durationSec: Double
    }

    /// Converts recognizer fragments into word tokens:
    /// * fragments holding several words are split, with time shared by character count;
    /// * punctuation-only fragments are glued onto the previous word;
    /// * times are rounded to ms, made monotonic and non-overlapping;
    /// * ids are sequential from 0.
    static func makeTokens(from fragments: [TimedFragment]) -> [WordToken] {
        struct Draft { var text: String; var startMs: Int; var endMs: Int }
        var drafts: [Draft] = []

        let ordered = fragments.enumerated().sorted {
            ($0.element.startSec, $0.offset) < ($1.element.startSec, $1.offset)
        }.map(\.element)

        for fragment in ordered {
            let words = fragment.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !words.isEmpty else { continue }
            let startMs = Int((fragment.startSec * 1000).rounded())
            let endMs = Int(((fragment.startSec + fragment.durationSec) * 1000).rounded())
            let span = max(0, endMs - startMs)
            let totalChars = max(1, words.reduce(0) { $0 + $1.count })

            var cursor = startMs
            var consumedChars = 0
            for (index, word) in words.enumerated() {
                consumedChars += word.count
                let wordEnd = index == words.count - 1
                    ? endMs
                    : startMs + Int((Double(span) * Double(consumedChars) / Double(totalChars)).rounded())

                if isPunctuationOnly(word), !drafts.isEmpty {
                    drafts[drafts.count - 1].text += word
                    drafts[drafts.count - 1].endMs = max(drafts[drafts.count - 1].endMs, wordEnd)
                } else {
                    drafts.append(Draft(text: word, startMs: cursor, endMs: wordEnd))
                }
                cursor = wordEnd
            }
        }

        var tokens: [WordToken] = []
        tokens.reserveCapacity(drafts.count)
        var previousEnd = 0
        for draft in drafts {
            let start = max(draft.startMs, previousEnd)
            let end = max(draft.endMs, start)
            tokens.append(WordToken(id: tokens.count, text: draft.text, startMs: start, endMs: end))
            previousEnd = end
        }
        return tokens
    }

    static func isPunctuationOnly(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0)
        }
    }
}

// MARK: - Continuation helpers

private final class RecognitionTaskBox: @unchecked Sendable {
    var task: SFSpeechRecognitionTask?
}

/// `SFSpeechRecognitionTask` may call its handler several times; resume exactly once.
private final class ResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }
}
