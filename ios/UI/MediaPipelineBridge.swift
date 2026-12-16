import Foundation

/// Seam between the SwiftUI flow (Capture → Configure → Review/Export) and the
/// media engine, so views can be exercised with a test double.
protocol MediaPipelineBridge: Sendable {
    func detectSpeechRanges(url: URL, minSilenceMs: Int, preRollMs: Int, postRollMs: Int) async throws -> [SpeechRange]
    func transcribe(url: URL) async throws -> [WordToken]
    func solve(clauses: [EDLClause], targetSec: Int, toleranceMs: Int) -> [EDLClause]
    func export(plan: FinalRenderPlan, outputURL: URL, progress: (@Sendable (Double) -> Void)?) async throws -> URL
    func withWords(_ words: [WordToken]) -> any MediaPipelineBridge
}

/// Production pipeline: on-device VAD (`AudioAnalyzer`), on-device speech to
/// text (`LocalTranscriber`), deterministic trimming (`DurationSolver`) and the
/// real 1080×1920 renderer (`VideoExporter`).
struct LiveMediaPipelineBridge: MediaPipelineBridge {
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
