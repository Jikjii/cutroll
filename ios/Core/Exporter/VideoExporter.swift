import AVFoundation
import CoreMedia
import Foundation
import Photos
import QuartzCore

public enum VideoExporterError: Error, LocalizedError, Sendable {
    case emptyPlan
    case noMediaTracks
    case compositionFailed(String)
    case cannotCreateExportSession
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPlan: return "The render plan has no playable clauses."
        case .noMediaTracks: return "The source media has no audio or video track."
        case .compositionFailed(let reason): return "Could not assemble the edit: \(reason)"
        case .cannotCreateExportSession: return "Could not create an export session."
        case .exportFailed(let reason): return "Export failed: \(reason)"
        }
    }
}

/// Renders a `FinalRenderPlan` to a 1080×1920 H.264 MP4:
/// * concatenates `plan.keptClauses` from the source media;
/// * 15 ms linear audio crossfades at every splice (A/B audio tracks + volume ramps);
/// * B-roll from Photos, center-cropped to 9:16, muted, over each slot's clause window;
/// * word-synced burned-in captions in the plan's `CaptionPreset`.
public struct VideoExporter: Sendable {
    public static let renderSize = CGSize(width: 1080, height: 1920)
    public static let spliceFadeMs = 15

    /// Word timings on the *source* timeline (from `LocalTranscriber`). When a
    /// clause has none, its caption timing is estimated from the clause text.
    public let words: [WordToken]
    public let frameRate: Int32

    public init(words: [WordToken] = [], frameRate: Int32 = 30) {
        self.words = words
        self.frameRate = max(1, frameRate)
    }

    public func export(
        plan: FinalRenderPlan,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        progress?(0)
        let renderSize = Self.renderSize

        // MARK: Source
        let source = AVURLAsset(url: plan.sourceMediaURL)
        let sourceDuration = try await source.load(.duration)
        let sourceDurationMs = Self.ms(sourceDuration)
        let sourceVideo = try await source.loadTracks(withMediaType: .video).first
        let sourceAudio = try await source.loadTracks(withMediaType: .audio).first
        guard sourceVideo != nil || sourceAudio != nil else { throw VideoExporterError.noMediaTracks }

        let segments = ExportTimeline.makeSegments(clauses: plan.keptClauses, sourceDurationMs: sourceDurationMs)
        guard let lastSegment = segments.last else { throw VideoExporterError.emptyPlan }
        let totalMs = lastSegment.compEndMs
        let composition = AVMutableComposition()

        // MARK: Base video (talking head, or black when the source is audio-only)
        guard let baseTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VideoExporterError.compositionFailed("could not add base video track")
        }
        let baseTransform: CGAffineTransform
        do {
            if let sourceVideo {
                let (naturalSize, preferredTransform, videoRange) = try await sourceVideo.load(.naturalSize, .preferredTransform, .timeRange)
                let videoEndMs = Self.ms(videoRange.end)
                for segment in segments {
                    let end = min(segment.sourceEndMs, videoEndMs)
                    guard end > segment.sourceStartMs else { continue }
                    try baseTrack.insertTimeRange(
                        Self.range(segment.sourceStartMs, end),
                        of: sourceVideo,
                        at: Self.time(segment.compStartMs)
                    )
                }
                baseTransform = ExportTimeline.aspectFillTransform(
                    naturalSize: naturalSize, preferredTransform: preferredTransform, renderSize: renderSize
                )
            } else {
                let black = try await BlankVideoSource.blackClip(size: renderSize)
                guard let blackTrack = try await black.loadTracks(withMediaType: .video).first else {
                    throw VideoExporterError.compositionFailed("black filler has no video track")
                }
                let blackRange = try await blackTrack.load(.timeRange)
                try baseTrack.insertTimeRange(blackRange, of: blackTrack, at: .zero)
                baseTrack.scaleTimeRange(
                    CMTimeRange(start: .zero, duration: blackRange.duration),
                    toDuration: Self.time(totalMs)
                )
                baseTransform = .identity
            }
        } catch let error as VideoExporterError {
            throw error
        } catch {
            throw VideoExporterError.compositionFailed(error.localizedDescription)
        }

        // MARK: Audio with 15 ms crossfades (alternating A/B tracks)
        var audioParameters: [AVMutableAudioMixInputParameters] = []
        if let sourceAudio {
            guard let trackA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let trackB = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw VideoExporterError.compositionFailed("could not add audio tracks")
            }
            let audioRange = try await sourceAudio.load(.timeRange)
            let audioEndMs = Self.ms(audioRange.end)
            let tracks = [trackA, trackB]
            let params = tracks.map { AVMutableAudioMixInputParameters(track: $0) }
            let splices = Self.audioSplicePlans(segments: segments, audioEndMs: audioEndMs, fadeMs: Self.spliceFadeMs)

            do {
                for splice in splices {
                    let track = tracks[splice.trackIndex]
                    try track.insertTimeRange(
                        Self.range(splice.sourceStartMs, splice.sourceEndMs),
                        of: sourceAudio,
                        at: Self.time(splice.compStartMs)
                    )
                    for ramp in splice.ramps {
                        params[splice.trackIndex].setVolumeRamp(
                            fromStartVolume: ramp.from,
                            toEndVolume: ramp.to,
                            timeRange: Self.range(ramp.startMs, ramp.endMs)
                        )
                    }
                }
            } catch {
                throw VideoExporterError.compositionFailed(error.localizedDescription)
            }
            audioParameters = params
        }
        progress?(0.03)

        // MARK: B-roll overlays (muted: only the video track is inserted)
        let windows = ExportTimeline.brollWindows(slots: plan.brollSlots, segments: segments)
        var brollTransforms: [Int: CGAffineTransform] = [:] // keyed by window.compStartMs
        var brollTrack: AVMutableCompositionTrack?
        for (index, window) in windows.enumerated() {
            try Task.checkCancellation()
            let slot = plan.brollSlots[window.slotIndex]
            defer { progress?(0.03 + 0.07 * Double(index + 1) / Double(windows.count)) }

            guard let asset = await Self.loadPhotoLibraryVideo(localIdentifier: slot.assetLocalIdentifier),
                  let clipTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  let clipInfo = try? await clipTrack.load(.naturalSize, .preferredTransform, .timeRange)
            else { continue }
            let (naturalSize, preferredTransform, clipRange) = clipInfo

            if brollTrack == nil {
                brollTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            }
            guard let brollTrack else { break }

            let clipStartOffsetMs = Self.ms(clipRange.start)
            let source = ExportTimeline.brollSourceRange(
                requestedStartMs: slot.clipStartMs,
                windowMs: window.durationMs,
                assetDurationMs: Self.ms(clipRange.duration)
            )
            guard source.durationMs > 0 else { continue }
            do {
                let sourceRange = Self.range(clipStartOffsetMs + source.startMs, clipStartOffsetMs + source.startMs + source.durationMs)
                try brollTrack.insertTimeRange(sourceRange, of: clipTrack, at: Self.time(window.compStartMs))
                if source.needsStretch {
                    brollTrack.scaleTimeRange(
                        CMTimeRange(start: Self.time(window.compStartMs), duration: sourceRange.duration),
                        toDuration: Self.time(window.durationMs)
                    )
                }
            } catch {
                continue
            }
            brollTransforms[window.compStartMs] = ExportTimeline.aspectFillTransform(
                naturalSize: naturalSize, preferredTransform: preferredTransform, renderSize: renderSize
            )
        }

        // MARK: Video composition instructions
        let placedWindows = windows.filter { brollTransforms[$0.compStartMs] != nil }
        let spans = Self.instructionSpans(totalMs: totalMs, brollWindows: placedWindows)
        let compositionEnd = CMTimeMaximum(composition.duration, Self.time(totalMs))
        var instructions: [AVMutableVideoCompositionInstruction] = []
        for (index, span) in spans.enumerated() {
            let instruction = AVMutableVideoCompositionInstruction()
            let start = Self.time(span.startMs)
            let end = index == spans.count - 1 ? compositionEnd : Self.time(span.endMs)
            instruction.timeRange = CMTimeRange(start: start, end: end)
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)

            var layers: [AVMutableVideoCompositionLayerInstruction] = []
            if span.isBRoll, let brollTrack, let transform = brollTransforms[span.startMs] {
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: brollTrack)
                layer.setTransform(transform, at: start)
                layers.append(layer)
            }
            let base = AVMutableVideoCompositionLayerInstruction(assetTrack: baseTrack)
            base.setTransform(baseTransform, at: start)
            layers.append(base)
            instruction.layerInstructions = layers
            instructions.append(instruction)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: frameRate)
        videoComposition.instructions = instructions

        // MARK: Captions
        let captionWords = ExportTimeline.captionWords(segments: segments, transcript: words)
        let pages = ExportTimeline.pages(words: captionWords, preset: plan.captionPreset, totalMs: totalMs)
        let frame = CGRect(origin: .zero, size: renderSize)
        let parentLayer = CALayer()
        parentLayer.frame = frame
        let videoLayer = CALayer()
        videoLayer.frame = frame
        parentLayer.addSublayer(videoLayer)
        parentLayer.addSublayer(CaptionLayerBuilder.makeOverlay(pages: pages, preset: plan.captionPreset, renderSize: renderSize))
        videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: parentLayer
        )

        // MARK: Export (hardware H.264 via the HighestQuality preset)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw VideoExporterError.cannotCreateExportSession
        }
        session.videoComposition = videoComposition
        if !audioParameters.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioParameters
            session.audioMix = mix
        }
        session.shouldOptimizeForNetworkUse = true

        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: outputURL.path) {
            try fileManager.removeItem(at: outputURL)
        }

        progress?(0.1)
        let monitor = Task { [session] in
            for await state in session.states(updateInterval: 0.1) {
                if case .exporting(let exportProgress) = state {
                    progress?(0.1 + 0.9 * exportProgress.fractionCompleted)
                }
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await session.export(to: outputURL, as: .mp4)
            } onCancel: {
                session.cancelExport()
            }
        } catch is CancellationError {
            monitor.cancel()
            throw CancellationError()
        } catch {
            monitor.cancel()
            throw VideoExporterError.exportFailed(error.localizedDescription)
        }

        monitor.cancel()
        progress?(1)
        return outputURL
    }

    // MARK: - Audio splice planning (pure)

    struct VolumeRamp: Equatable {
        let from: Float
        let to: Float
        let startMs: Int
        let endMs: Int
    }

    struct AudioSplicePlan: Equatable {
        let trackIndex: Int
        let sourceStartMs: Int
        /// Includes the crossfade handle borrowed past the clause end.
        let sourceEndMs: Int
        let compStartMs: Int
        let ramps: [VolumeRamp]
    }

    /// Alternates segments across two audio tracks. At every splice the
    /// outgoing clause keeps playing for `fadeMs` of handle audio while ramping
    /// 1 → 0, and the incoming clause ramps 0 → 1 over the same window: a true
    /// linear crossfade with no change to the edit's length. The very first and
    /// last edges get the same short fade to avoid clicks.
    static func audioSplicePlans(segments: [TimelineSegment], audioEndMs: Int, fadeMs: Int) -> [AudioSplicePlan] {
        var plans: [AudioSplicePlan] = []
        for (index, segment) in segments.enumerated() {
            let start = segment.sourceStartMs
            let end = min(segment.sourceEndMs, audioEndMs)
            guard end > start else { continue }
            let duration = end - start
            let edgeFade = max(0, min(fadeMs, duration / 2))

            let isLast = index == segments.count - 1
            let nextDuration = isLast ? 0 : segments[index + 1].durationMs
            let handle = isLast ? 0 : max(0, min(fadeMs, nextDuration, audioEndMs - end))

            let compStart = segment.compStartMs
            let compEnd = compStart + duration
            var ramps: [VolumeRamp] = []
            if edgeFade > 0 {
                ramps.append(VolumeRamp(from: 0, to: 1, startMs: compStart, endMs: compStart + edgeFade))
            }
            if handle > 0 {
                ramps.append(VolumeRamp(from: 1, to: 0, startMs: compEnd, endMs: compEnd + handle))
            } else if edgeFade > 0 {
                ramps.append(VolumeRamp(from: 1, to: 0, startMs: compEnd - edgeFade, endMs: compEnd))
            }

            plans.append(AudioSplicePlan(
                trackIndex: index % 2,
                sourceStartMs: start,
                sourceEndMs: end + handle,
                compStartMs: compStart,
                ramps: ramps
            ))
        }
        return plans
    }

    // MARK: - Instruction spans (pure)

    struct InstructionSpan: Equatable {
        let startMs: Int
        let endMs: Int
        let isBRoll: Bool
    }

    /// Splits [0, totalMs) into contiguous spans, flagging B-roll windows.
    static func instructionSpans(totalMs: Int, brollWindows: [BRollWindow]) -> [InstructionSpan] {
        var spans: [InstructionSpan] = []
        var cursor = 0
        for window in brollWindows.sorted(by: { $0.compStartMs < $1.compStartMs }) {
            let start = max(window.compStartMs, cursor)
            let end = min(window.compEndMs, totalMs)
            guard end > start else { continue }
            if start > cursor { spans.append(InstructionSpan(startMs: cursor, endMs: start, isBRoll: false)) }
            spans.append(InstructionSpan(startMs: start, endMs: end, isBRoll: true))
            cursor = end
        }
        if cursor < totalMs || spans.isEmpty {
            spans.append(InstructionSpan(startMs: cursor, endMs: max(totalMs, cursor + 1), isBRoll: false))
        }
        return spans
    }

    // MARK: - Photos

    private static func loadPhotoLibraryVideo(localIdentifier: String) async -> AVAsset? {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetch.firstObject, phAsset.mediaType == .video else { return nil }

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current

        let box = await withCheckedContinuation { (continuation: CheckedContinuation<AssetBox, Never>) in
            PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, _ in
                continuation.resume(returning: AssetBox(asset: avAsset))
            }
        }
        return box.asset
    }

    // MARK: - Time helpers

    static func time(_ ms: Int) -> CMTime { CMTime(value: CMTimeValue(ms), timescale: 1000) }

    static func range(_ startMs: Int, _ endMs: Int) -> CMTimeRange {
        CMTimeRange(start: time(startMs), end: time(max(startMs, endMs)))
    }

    static func ms(_ time: CMTime) -> Int {
        guard time.isValid, time.isNumeric else { return 0 }
        return Int((time.seconds * 1000).rounded(.down))
    }
}

private struct AssetBox: @unchecked Sendable {
    let asset: AVAsset?
}

// MARK: - Black filler for audio-only (voiceover) sources

enum BlankVideoSource {
    /// A 1-second black H.264 clip, cached in the temp directory and
    /// time-stretched by the caller to any length.
    static func blackClip(size: CGSize) async throws -> AVURLAsset {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cutroll-black-\(Int(size.width))x\(Int(size.height))-v1.mov")
        if FileManager.default.fileExists(atPath: url.path) {
            let cached = AVURLAsset(url: url)
            if let tracks = try? await cached.loadTracks(withMediaType: .video), !tracks.isEmpty {
                return cached
            }
            try? FileManager.default.removeItem(at: url)
        }

        let width = Int(size.width)
        let height = Int(size.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw VideoExporterError.compositionFailed("black filler writer rejected input") }
        writer.add(input)

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        guard let pixelBuffer else { throw VideoExporterError.compositionFailed("could not allocate black frame") }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        guard writer.startWriting() else {
            throw VideoExporterError.compositionFailed(writer.error?.localizedDescription ?? "black filler startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)
        for seconds in [0.0, 0.5] {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: 1, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VideoExporterError.compositionFailed(writer.error?.localizedDescription ?? "black filler failed")
        }
        return AVURLAsset(url: url)
    }
}
