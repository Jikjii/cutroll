import AVFoundation
import CoreGraphics
import Foundation
import Photos

/// Turns shortlisted clips into compact contact strips the v2 director can
/// "see": three keyframes (20% / 50% / 80%) side by side in one 540×320 JPEG
/// (3 × 180×320 panels, quality 0.55, roughly 15–25 KB), base64-encoded into
/// `CandidateClipInput`s.
public struct ContactStripPacker: Sendable {
    /// Decodes the keyframes of one candidate at the given times (ms). Return
    /// the frames that could be decoded, in order; an empty array drops the clip.
    public typealias FrameSource = @Sendable (ShortlistCandidate, [Int]) async -> [CGImage]

    public static let panelSize = CGSize(width: 180, height: 320)
    public static let panelCount = 3
    public static let stripSize = CGSize(width: panelSize.width * CGFloat(panelCount), height: panelSize.height)
    public static let jpegQuality = 0.55

    public let maxCandidates: Int
    public let maxConcurrent: Int
    private let frameSource: FrameSource

    /// - Parameters:
    ///   - maxConcurrent: Clips decoded at once, capped at two to limit PhotoKit handles.
    ///   - frameSource: Defaults to decoding from the Photos library.
    public init(maxCandidates: Int = 20, maxConcurrent: Int = 2, frameSource: FrameSource? = nil) {
        self.maxCandidates = max(0, maxCandidates)
        self.maxConcurrent = min(2, max(1, maxConcurrent))
        self.frameSource = frameSource ?? { candidate, times in
            await Self.photoLibraryFrames(candidate.localIdentifier, timesMs: times)
        }
    }

    /// Packs up to `maxCandidates` clips, keeping their input order. Clips
    /// whose frames cannot be decoded (deleted, iCloud failure) are dropped.
    public func pack(_ candidates: [ShortlistCandidate]) async -> [CandidateClipInput] {
        let items = Array(candidates.prefix(maxCandidates))
        let source = frameSource
        var results = [CandidateClipInput?](repeating: nil, count: items.count)
        await withTaskGroup(of: (Int, CandidateClipInput?).self) { group in
            // Never more than `maxConcurrent` clips in flight: wait for one to
            // finish before starting the next.
            for (position, candidate) in items.enumerated() {
                if position >= maxConcurrent, let (done, input) = await group.next() {
                    results[done] = input
                }
                if Task.isCancelled { break }
                group.addTask {
                    let times = Self.keyframeTimes(for: candidate)
                    let frames = await source(candidate, times)
                    return autoreleasepool {
                        (position, Self.makeInput(candidate, times: times, frames: frames))
                    }
                }
            }
            for await (done, input) in group {
                results[done] = input
            }
        }
        let packed = results.compactMap { $0 }
        print("[V2] Shortlist: \(candidates.count) candidates -> \(packed.count) contact strips packed")
        return packed
    }

    /// Builds one candidate from already-decoded frames. Exposed for tests.
    static func makeInput(_ candidate: ShortlistCandidate, times: [Int], frames: [CGImage]) -> CandidateClipInput? {
        guard !frames.isEmpty,
              let strip = stitch(frames),
              let jpeg = FrameImaging.jpegData(strip, quality: jpegQuality) else { return nil }
        return CandidateClipInput(
            localIdentifier: candidate.localIdentifier,
            durationMs: candidate.durationMs,
            aspectRatio: candidate.aspectRatio,
            clipScore: candidate.score,
            stripJPEGBase64: jpeg.base64EncodedString(),
            keyframeTimesMs: times,
            hasLocation: candidate.hasLocation,
            createdAt: candidate.createdAt
        )
    }

    /// Stitches up to three frames into one 540×320 strip. Each frame is
    /// aspect-filled into its 180×320 panel; missing panels stay black.
    public static func stitch(_ frames: [CGImage]) -> CGImage? {
        FrameImaging.stitchHorizontally(frames, panel: panelSize, panels: panelCount)
    }

    static func keyframeTimes(for candidate: ShortlistCandidate) -> [Int] {
        candidate.keyframeTimesMs.count == panelCount
            ? candidate.keyframeTimesMs
            : KeyframeSampling.times(durationMs: candidate.durationMs)
    }

    /// Skip unavailable clips instead of waiting for an iCloud download.
    public static func photoLibraryFrames(_ localIdentifier: String, timesMs: [Int]) async -> [CGImage] {
        let asset = autoreleasepool {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
        }
        guard let asset, let video = await KeyframeSampling.localVideo(asset, mode: .mediumQualityFormat)
        else { return [] }
        // Twice the panel height covers aspect-fill crops of landscape clips.
        let frames = await KeyframeSampling.frames(
            of: video, atMs: timesMs, maximumSize: CGSize(width: 640, height: 640)
        )
        return frames.map(\.image)
    }
}
