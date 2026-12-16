import AVFoundation
import Speech

protocol MediaPipelineBridge: Sendable {
    func detectSpeechRanges(url: URL, minSilenceMs: Int, preRollMs: Int, postRollMs: Int) async throws -> [PipelineSpeechRange]
    func transcribe(url: URL) async throws -> [WordToken]
    func solve(clauses: [EDLClause], targetSec: Int, toleranceMs: Int) -> [EDLClause]
    func export(plan: FinalRenderPlan, outputURL: URL, progress: (@Sendable (Double) -> Void)?) async throws -> URL
    func withWords(_ words: [WordToken]) -> any MediaPipelineBridge
    var isPreview: Bool { get }
}

// Enable CUTROLL_MEDIA_PIPELINE in Swift Active Compilation Conditions once
// feat/audio-exporter is included in the app target.
#if CUTROLL_MEDIA_PIPELINE
typealias PipelineSpeechRange = SpeechRange
typealias AppMediaPipeline = LiveMediaPipelineBridge

struct LiveMediaPipelineBridge: MediaPipelineBridge {
    let isPreview = false
    private let exporter: VideoExporter

    init(words: [WordToken] = []) {
        exporter = VideoExporter(words: words)
    }

    func withWords(_ words: [WordToken]) -> any MediaPipelineBridge {
        Self(words: words)
    }

    func detectSpeechRanges(url: URL, minSilenceMs: Int, preRollMs: Int, postRollMs: Int) async throws -> [SpeechRange] {
        try await AudioAnalyzer().detectSpeechRanges(
            url: url, minSilenceMs: minSilenceMs, preRollMs: preRollMs, postRollMs: postRollMs
        )
    }

    func transcribe(url: URL) async throws -> [WordToken] {
        try await LocalTranscriber().transcribe(url: url)
    }

    func solve(clauses: [EDLClause], targetSec: Int, toleranceMs: Int) -> [EDLClause] {
        DurationSolver.solve(clauses: clauses, targetSec: targetSec, toleranceMs: toleranceMs)
    }

    func export(plan: FinalRenderPlan, outputURL: URL, progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        try await exporter.export(plan: plan, outputURL: outputURL, progress: progress)
    }
}
#else
struct PipelineSpeechRange: Sendable {
    let startMs: Int
    let endMs: Int
}
typealias AppMediaPipeline = PreviewMediaPipelineBridge
#endif

/// Standalone UI builds can review real transcripts and matches, but never
/// pass an unedited source file off as a finished export.
struct PreviewMediaPipelineBridge: MediaPipelineBridge {
    let isPreview = true

    func withWords(_ words: [WordToken]) -> any MediaPipelineBridge { self }

    func detectSpeechRanges(url: URL, minSilenceMs: Int, preRollMs: Int, postRollMs: Int) async throws -> [PipelineSpeechRange] {
        let duration = try await AVURLAsset(url: url).load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0 else { return [] }
        return [PipelineSpeechRange(startMs: 0, endMs: Int(duration.seconds * 1000))]
    }

    func transcribe(url: URL) async throws -> [WordToken] {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized, let recognizer = SFSpeechRecognizer(),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw CutError.message("On-device speech recognition is unavailable. Check Speech Recognition in Settings.")
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let results = AsyncThrowingStream<[WordToken], Error> { stream in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error { stream.finish(throwing: error); return }
                guard let result, result.isFinal else { return }
                let words = result.bestTranscription.segments.enumerated().map { index, segment in
                    WordToken(id: index, text: segment.substring,
                              startMs: Int(segment.timestamp * 1000),
                              endMs: Int((segment.timestamp + segment.duration) * 1000))
                }
                stream.yield(words)
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
        for try await words in results { return words }
        return []
    }

    func solve(clauses: [EDLClause], targetSec: Int, toleranceMs: Int) -> [EDLClause] {
        var remaining = targetSec * 1000 + toleranceMs
        return clauses.filter { !$0.isRetake }.sorted { $0.startMs < $1.startMs }.filter {
            guard remaining > 0 else { return false }
            remaining -= $0.durationMs
            return true
        }
    }

    func export(plan: FinalRenderPlan, outputURL: URL, progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        throw CutError.message("This preview build doesn’t include the video exporter.")
    }
}
