import AVFoundation
import CoreImage
import Photos
import UIKit

enum V2MultiTrackCompositor {
    private typealias Window = V2TimelineMath.Window
    private typealias Item = V2OverlayLayerBuilder.Item

    private static func memeFrame(size: CGSize, in rect: CGRect) -> CGRect? {
        guard size.height > 0, size.width / size.height > 0.75 else { return nil }
        var safe = rect
        safe.size.height = min(rect.maxY, V2OverlayLayerBuilder.captionTop - 40) - rect.minY
        var fit = AVMakeRect(aspectRatio: size, insideRect: safe)
        if rect == V2TimelineMath.canvas {
            // Stay near the canvas center, lifting taller memes clear of captions.
            fit.origin.y = min(rect.height * 0.45 - fit.height / 2, safe.maxY - fit.height)
        }
        return fit
    }

    static func visualRamp(size: CGSize, preferred: CGAffineTransform, rect: CGRect,
                           motion: CameraMotion, source: BeatSource?,
                           eyeAnchor: EyeAnchor? = nil, zoomScale: Double = 1.12) -> V2TimelineMath.Ramp {
        let oriented = CGRect(origin: .zero, size: size).applying(preferred)
        if source == .talkingHead, motion == .punchIn {
            // Anchor coordinates are already upright. Limit displacement to
            // the overscan available so off-axis faces never expose an edge.
            let zoom = CGFloat(min(1.15, max(1.10, zoomScale)))
            let scale = max(rect.width / oriented.width, rect.height / oriented.height) * zoom
            let width = oriented.width * scale, height = oriented.height * scale
            let desiredX = rect.midX - CGFloat(eyeAnchor?.x ?? 0.5) * width
            let desiredY = eyeAnchor.map { rect.minY + rect.height / 3 - CGFloat($0.y) * height }
                ?? (rect.midY - height / 2)
            let x = min(rect.minX, max(rect.maxX - width, desiredX))
            let y = min(rect.minY, max(rect.maxY - height, desiredY))
            let locked = preferred
                .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: x, y: y))
            let base = V2TimelineMath.ramp(size: size, preferred: preferred, rect: rect, motion: .none)
            return V2TimelineMath.Ramp(from: base.from, to: locked, rect: rect)
        }
        guard source == .memeClip, let fit = memeFrame(size: oriented.size, in: rect) else {
            return V2TimelineMath.ramp(size: size, preferred: preferred, rect: rect, motion: motion)
        }
        // A zoom or pan would crop the baked-in copy again during the shot.
        let scale = fit.width / oriented.width
        let transform = preferred
            .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: fit.minX, y: fit.minY))
        return V2TimelineMath.Ramp(from: transform, to: transform, rect: fit)
    }

    private struct Clip {
        // Keep the asset alive while its track is used for insertion.
        let asset: AVAsset
        let track: AVAssetTrack
        let size: CGSize
        let orientation: CGAffineTransform
        let range: CMTimeRange

        static func load(_ asset: AVAsset) async -> Clip? {
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (size, orientation, range) = try? await track.load(.naturalSize, .preferredTransform, .timeRange),
                  size.width > 0, size.height > 0, VideoExporter.ms(range.duration) > 0 else { return nil }
            return Clip(asset: asset, track: track, size: size, orientation: orientation, range: range)
        }

        func insert(into destination: AVMutableCompositionTrack, window: Window, offset: Int,
                    rect: CGRect, motion: CameraMotion, visualSource: BeatSource? = nil,
                    eyeAnchor: EyeAnchor? = nil, zoomScale: Double = 1.12,
                    availableMs: Int? = nil) throws -> Placement {
            let duration = VideoExporter.ms(range.duration)
            let source = ExportTimeline.brollSourceRange(
                requestedStartMs: availableMs == nil ? offset : 0, windowMs: window.duration,
                assetDurationMs: availableMs ?? duration
            )
            let start = source.startMs + (availableMs == nil ? 0 : offset)
            let selection = CMTimeRange(start: range.start + VideoExporter.time(start),
                                        duration: VideoExporter.time(source.durationMs))
            let at = VideoExporter.time(window.start)
            try destination.insertTimeRange(selection, of: track, at: at)
            if source.needsStretch {
                destination.scaleTimeRange(CMTimeRange(start: at, duration: selection.duration),
                                           toDuration: VideoExporter.time(window.duration))
            }
            let ramp = V2MultiTrackCompositor.visualRamp(size: size, preferred: orientation, rect: rect,
                                                         motion: motion, source: visualSource,
                                                         eyeAnchor: eyeAnchor, zoomScale: zoomScale)
            return Placement(id: destination.trackID, ramp: ramp,
                             punch: visualSource == .talkingHead && motion == .punchIn)
        }
    }

    private struct Placement: Sendable {
        let id: CMPersistentTrackID
        let ramp: V2TimelineMath.Ramp
        let punch: Bool

        func animationRange(_ range: CMTimeRange) -> CMTimeRange {
            guard punch else { return range }
            return CMTimeRange(start: range.start, duration: CMTimeMinimum(range.duration, VideoExporter.time(100)))
        }

        func instruction(_ range: CMTimeRange) -> AVVideoCompositionLayerInstruction {
            let layer = AVMutableVideoCompositionLayerInstruction()
            layer.trackID = id
            let animation = animationRange(range)
            layer.setTransformRamp(fromStart: ramp.from, toEnd: ramp.to, timeRange: animation)
            // Crop is specified in the source buffer's clean aperture, before
            // orientation, scaling and translation into the output window.
            layer.setCropRectangleRamp(fromStartCropRectangle: ramp.rect.applying(ramp.from.inverted()),
                                       toEndCropRectangle: ramp.rect.applying(ramp.to.inverted()), timeRange: animation)
            if animation.end < range.end {
                layer.setTransform(ramp.to, at: animation.end)
                layer.setCropRectangle(ramp.rect.applying(ramp.to.inverted()), at: animation.end)
            }
            return layer
        }
    }

    private struct Scene {
        let range: CMTimeRange
        let placements: [Placement] // back to front
    }

    private enum Visual {
        case clip(Clip, Int)
        case image(UIImage)
        case unavailable
    }

    private static func resolve(_ window: Window, head: Clip?, files: [String: URL]) async -> Visual {
        guard let beat = window.beat else { return .unavailable }
        switch beat.source {
        case .talkingHead:
            if let head { return .clip(head, max(0, window.sourceStart - VideoExporter.ms(head.range.start))) }
        case .cameraRoll:
            guard let asset = V2MediaFrames.photoAsset(beat.assetLocalIdentifier) else { return .unavailable }
            if asset.mediaType == .video {
                let options = PHVideoRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .highQualityFormat
                let video: AVAsset? = await withCheckedContinuation { continuation in
                    PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { asset, _, _ in
                        continuation.resume(returning: asset)
                    }
                }
                if let video, let clip = await Clip.load(video) { return .clip(clip, beat.clipStartMs) }
            } else if let image = await V2MediaFrames.photo(asset) { return .image(image) }
        case .stockVideo, .aiVideo, .memeClip:
            guard let key = beat.remoteAssetURL, let url = files[key] else { return .unavailable }
            if let image = V2MediaFrames.still(url) { return .image(image) }
            if let clip = await Clip.load(AVURLAsset(url: url)) { return .clip(clip, beat.clipStartMs) }
        case .textCard, .backdrop: break
        }
        return .unavailable
    }

    private static func track(_ media: AVMediaType, in composition: AVMutableComposition) throws -> AVMutableCompositionTrack {
        guard let track = composition.addMutableTrack(withMediaType: media, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoExporterError.compositionFailed("Could not allocate \(media.rawValue) track") }
        return track
    }

    private static func audio(_ source: AVAssetTrack, segments: [TimelineSegment], windows: [Window],
                              in composition: AVMutableComposition, total: Int,
                              loopCrossfadeMs: Int) async throws -> AVMutableAudioMix {
        let voice = try track(.audio, in: composition)
        let level = AVMutableAudioMixInputParameters(track: voice)
        var parameters = [level]
        // Move the opening samples to a second lane under the last word.
        // Stretch the rest of the opening slightly to recover lip sync by
        // the next cut, without replaying the first consonant at the seam.
        let firstDuration = segments.first?.durationMs ?? 0
        let overlap = max(0, min(loopCrossfadeMs, 40, firstDuration / 10, (segments.last?.durationMs ?? 0) / 2))
        if overlap > 0, let first = segments.first {
            let wrap = try track(.audio, in: composition)
            let gain = AVMutableAudioMixInputParameters(track: wrap)
            let opening = VideoExporter.range(first.sourceStartMs, first.sourceStartMs + overlap)
            try wrap.insertTimeRange(opening, of: source, at: VideoExporter.time(total - overlap))
            gain.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1,
                               timeRange: VideoExporter.range(total - overlap, total))
            parameters.append(gain)
        }
        for segment in segments {
            let start = segment.compStartMs, end = segment.compEndMs
            let skip = start == 0 ? overlap : 0
            let selection = VideoExporter.range(segment.sourceStartMs + skip, segment.sourceEndMs)
            try voice.insertTimeRange(selection, of: source, at: VideoExporter.time(start))
            if skip > 0 {
                voice.scaleTimeRange(CMTimeRange(start: .zero, duration: selection.duration),
                                     toDuration: VideoExporter.time(segment.durationMs))
                level.audioTimePitchAlgorithm = .timeDomain
            }
            let fade = min(4, segment.durationMs / 2)
            if fade > 0 && skip == 0 {
                level.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: VideoExporter.range(start, start + fade))
            }
            let release = end == total && overlap > 0 ? overlap : fade
            if release > 0 {
                level.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: VideoExporter.range(end - release, end))
            }
        }
        // Reuse lanes only once their previous cue has finished ringing.
        var lanes: [(track: AVMutableCompositionTrack, end: CMTime)] = []
        for window in windows {
            try Task.checkCancellation()
            guard let cue = window.beat?.sfx, let url = await V2SfxEngine.shared.url(for: cue) else { continue }
            let asset = AVURLAsset(url: url)
            guard let sound = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let range = try await sound.load(.timeRange)
            let duration = CMTimeMinimum(range.duration, VideoExporter.time(total - window.start))
            let at = VideoExporter.time(window.start)
            let lane: Int
            if let free = lanes.firstIndex(where: { $0.end <= at }) {
                lane = free
            } else {
                let fx = try track(.audio, in: composition)
                lane = lanes.count
                lanes.append((fx, .zero))
                let gain = AVMutableAudioMixInputParameters(track: fx)
                gain.setVolume(V2SfxEngine.mixGain, at: .zero)
                parameters.append(gain)
            }
            try lanes[lane].track.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: sound, at: at)
            lanes[lane].end = at + duration
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        return mix
    }

    private static func introSources(_ windows: [Window], head: Clip?, files: [String: URL]) async throws
        -> [Int: Visual] {
        var sources = [Int: Visual]()
        for (index, window) in windows.enumerated() where window.beat?.source == .cameraRoll {
            try Task.checkCancellation()
            guard V2MediaFrames.photoAsset(window.beat?.assetLocalIdentifier)?.mediaType == .video else { continue }
            sources[index] = await resolve(window, head: head, files: files)
        }
        return sources
    }

    struct PinnedShot {
        let index: Int
        let window: V2TimelineMath.Window
    }

    /// Partition the edited clock independently of clause boundaries, omitted beats
    /// and the director's stock suggestions. Resume each clip on its next turn.
    static func pinnedShots(durations: [Int], bodyMs: Int, introMs: Int, dna: CreatorDNA?) -> [PinnedShot] {
        guard !durations.isEmpty else { return [] }
        var shots: [PinnedShot] = []
        var offsets = Array(repeating: 0, count: durations.count)
        var cursor = 0
        while cursor < bodyMs {
            let seconds = cursor < 3_000 ? (dna?.hookCutCadenceSec ?? 2) : (dna?.targetCutCadenceSec ?? 2.4)
            let duration = min(bodyMs - cursor, Int((min(30, max(0.5, seconds)) * 1000).rounded()))
            let index = shots.count % durations.count
            if offsets[index] + duration > durations[index] { offsets[index] = 0 }
            let window = Window(start: introMs + cursor, end: introMs + cursor + duration,
                                sourceStart: offsets[index], beat: nil, text: "")
            shots.append(PinnedShot(index: index, window: window))
            offsets[index] += duration
            cursor += duration
        }
        return shots
    }

    static func export(plan: DirectResponse, voiceoverURL: URL, talkingHeadURL: URL?,
                       pinnedURLs: [URL] = [],
                       dna: CreatorDNA?, words: [WordToken], files: [String: URL],
                       progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let voice = AVURLAsset(url: voiceoverURL)
        guard let source = try await voice.loadTracks(withMediaType: .audio).first else {
            throw VideoExporterError.noMediaTracks
        }
        let audioRange = try await source.load(.timeRange)
        var limit = VideoExporter.ms(audioRange.end)
        if plan.loopCrossfadeMs > 0, let last = plan.beats.last {
            limit = min(limit, last.endMs)
            if let wordEnd = words.filter({ $0.startMs < limit && $0.endMs > last.startMs }).map(\.endMs).max() {
                limit = min(limit, wordEnd)
            }
        }
        let kept = V2TimelineMath.segments(plan.clauses, durationMs: limit)
        guard let bodyMs = kept.last?.compEndMs else { throw VideoExporterError.emptyPlan }
        var pinned: [Clip] = []
        for url in pinnedURLs {
            try Task.checkCancellation()
            guard let clip = await Clip.load(AVURLAsset(url: url)) else {
                throw VideoExporterError.compositionFailed("An imported clip is unavailable. Please select it again.")
            }
            pinned.append(clip)
        }
        let durations = pinned.map { VideoExporter.ms($0.range.duration) }
        let head = pinned.isEmpty ? await Clip.load(AVURLAsset(url: talkingHeadURL ?? voiceoverURL)) : nil
        let composition = AVMutableComposition()
        let base = try track(.video, in: composition)
        let foreground = try track(.video, in: composition)
        let art = V2Artwork(dna)
        var blank: Clip?
        var scenes: [Scene] = []
        var backgrounds: [Item] = []
        var overlays: [Item] = []
        var resolved = [Int: Visual]()
        var introMs = 0
        if let dna, dna.signatureIntro.enabled, dna.signatureIntro.type == .rapidMontage {
            let original = V2TimelineMath.windows(plan.beats, segments: kept)
            if pinned.isEmpty {
                resolved = try await introSources(original, head: head, files: files)
            }
            var roll = pinned
            var matches = durations.map { 0..<$0 }
            for index in resolved.keys.sorted() {
                guard case let .clip(clip, offset)? = resolved[index] else { continue }
                let length = VideoExporter.ms(clip.range.duration)
                let selection = ExportTimeline.brollSourceRange(requestedStartMs: offset,
                                                               windowMs: original[index].duration,
                                                               assetDurationMs: length)
                roll.append(clip)
                matches.append(selection.startMs..<(selection.startMs + selection.durationMs))
            }
            // Use kept source ranges only. Short takes stretch within their own
            // boundaries so a discarded retake cannot leak into the intro.
            let speech = kept.compactMap { segment -> Range<Int>? in
                guard let head else { return nil }
                let origin = VideoExporter.ms(head.range.start)
                let start = max(0, segment.sourceStartMs - origin)
                let end = min(VideoExporter.ms(head.range.duration), segment.sourceEndMs - origin)
                return start < end ? start..<end : nil
            }
            let shots = V2TimelineMath.montage(dna.signatureIntro, head: speech, roll: matches)
            for shot in shots {
                let window = shot.window
                guard let clip = shot.rollIndex.map({ roll[$0] }) ?? head else { continue }
                let placed = try clip.insert(into: base, window: window, offset: window.sourceStart,
                                             rect: V2TimelineMath.canvas, motion: .none, availableMs: shot.availableMs)
                scenes.append(Scene(range: VideoExporter.range(window.start, window.end), placements: [placed]))
            }
            introMs = shots.last?.window.end ?? 0
            let title = dna.signatureIntro.titleText.trimmingCharacters(in: .whitespacesAndNewlines)
            overlays += V2OverlayLayerBuilder.typedTitle(title.isEmpty ? dna.selectedFormat?.title ?? "" : title,
                                                         durationMs: introMs)
        }
        // Shift the edited clock once. Source timestamps, clip offsets and word
        // timing remain unchanged. The opening consonant now belongs to beat 1.
        let segments = V2TimelineMath.delayed(kept, by: introMs)
        let total = bodyMs + introMs
        let windows = V2TimelineMath.windows(plan.beats, segments: segments)
        let mix = try await audio(source, segments: segments, windows: windows, in: composition, total: total,
                                  loopCrossfadeMs: introMs == 0 ? plan.loopCrossfadeMs : 0)
        let shots = pinnedShots(durations: durations, bodyMs: bodyMs, introMs: introMs, dna: dna)
        for (index, shot) in shots.enumerated() {
            try Task.checkCancellation()
            let window = shot.window
            // Insertion failures must surface, never silently substitute a black frame.
            let placed = try pinned[shot.index].insert(into: base, window: window, offset: window.sourceStart,
                                                       rect: V2TimelineMath.canvas, motion: .none)
            scenes.append(Scene(range: VideoExporter.range(window.start, window.end), placements: [placed]))
            progress?(0.1 + 0.25 * Double(index + 1) / Double(shots.count))
        }
        let unpinnedWindows = pinned.isEmpty ? windows : []
        for (index, window) in unpinnedWindows.enumerated() {
            try Task.checkCancellation()
            let beat = window.beat
            let layout = beat?.layout ?? .fullscreen
            let rects = V2TimelineMath.rects(layout)
            let visual: Visual
            if let cached = resolved[index] {
                visual = cached
            } else {
                visual = await resolve(window, head: head, files: files)
            }
            var layers: [Placement] = []
            var fallback = true
            if layout != .fullscreen, let head {
                let offset = max(0, window.sourceStart - VideoExporter.ms(head.range.start))
                if let placed = try? head.insert(into: base, window: window, offset: offset,
                                                 rect: rects.primary, motion: .none) { layers.append(placed) }
            }
            switch visual {
            case .clip(let clip, let offset):
                if layers.isEmpty && layout != .fullscreen,
                   let ambient = try? clip.insert(into: base, window: window, offset: offset,
                                                  rect: rects.primary, motion: .slowZoomIn) {
                    layers.append(ambient)
                }
                if let placed = try? clip.insert(into: foreground, window: window, offset: offset,
                                                 rect: rects.visual, motion: beat?.motion ?? .none,
                                                 visualSource: beat?.source, eyeAnchor: plan.eyeAnchor,
                                                 zoomScale: dna?.zoomScale ?? 1.12) {
                    layers.append(placed)
                    fallback = false
                }
            case .image(let image):
                let rect = beat?.source == .memeClip
                    ? memeFrame(size: image.size, in: rects.visual) ?? rects.visual
                    : rects.visual
                let bitmap = V2Artwork.renderer(rect.size).image { _ in
                    V2Artwork.fill(image, in: CGRect(origin: .zero, size: rect.size))
                }
                if let cg = bitmap.cgImage {
                    backgrounds.append(Item(name: "still", frame: rect, image: cg, start: window.start,
                                            end: window.end, pop: false))
                    fallback = false
                }
            case .unavailable: break
            }
            if fallback, layers.isEmpty, let head {
                let offset = max(0, window.sourceStart - VideoExporter.ms(head.range.start))
                layers.append(try head.insert(into: base, window: window, offset: offset,
                                              rect: V2TimelineMath.canvas, motion: beat?.motion ?? .none,
                                              visualSource: .talkingHead, eyeAnchor: plan.eyeAnchor,
                                              zoomScale: dna?.zoomScale ?? 1.12))
            }
            if layers.isEmpty {
                if blank == nil {
                    let asset = try await BlankVideoSource.blackClip(size: V2TimelineMath.canvas.size)
                    blank = await Clip.load(asset)
                }
                guard let blank else { throw VideoExporterError.compositionFailed("Missing backing video") }
                layers.append(try blank.insert(into: base, window: window, offset: 0,
                                               rect: V2TimelineMath.canvas, motion: .none))
            }
            if beat?.source == .textCard, dna?.allowTextCards == true {
                let prompt = beat?.cleanedText ?? beat?.visualPrompt ?? ""
                if let item = V2OverlayLayerBuilder.card(prompt.isEmpty ? window.text : prompt, window: window, art: art) {
                    backgrounds.append(item)
                }
            }
            if head == nil, let overlay = beat?.overlay, overlay.position == .top {
                var image: UIImage?
                if let key = overlay.assetURL, let url = files[key] { image = await V2MediaFrames.frame(url) }
                if (image != nil || (overlay.type != .memePopup && overlay.type != .sticker)),
                   let item = V2OverlayLayerBuilder.overlay(overlay, beatStart: window.start, image: image, art: art) {
                    overlays.append(item)
                }
            }
            scenes.append(Scene(range: VideoExporter.range(window.start, window.end), placements: layers))
            progress?(0.1 + 0.25 * Double(index + 1) / Double(windows.count))
        }
        let items = backgrounds + overlays + V2OverlayLayerBuilder.captions(segments, words: words, beats: plan.beats, art: art)
        let video = videoComposition(scenes, items: items)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw VideoExporterError.cannotCreateExportSession }
        session.timeRange = VideoExporter.range(0, total)
        session.audioMix = mix
        session.videoComposition = video
        session.shouldOptimizeForNetworkUse = true
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        let states = session.states(updateInterval: 0.15)
        let monitor = Task {
            for await state in states {
                if case .exporting(let value) = state {
                    progress?(0.35 + 0.64 * value.fractionCompleted)
                }
            }
        }
        do {
            try await session.export(to: url, as: .mp4)
        } catch {
            monitor.cancel()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        monitor.cancel()
        await monitor.value
        progress?(1)
        return url
    }

    private static func videoComposition(_ scenes: [Scene], items: [Item]) -> AVMutableVideoComposition {
        let result = AVMutableVideoComposition()
        result.renderSize = V2TimelineMath.canvas.size
        result.frameDuration = CMTime(value: 1, timescale: 30)
        #if targetEnvironment(simulator)
        result.customVideoCompositorClass = SimulatorCompositor.self
        result.instructions = scenes.map { SimulatorInstruction($0, items: items) }
        #else
        configureDevice(result, scenes: scenes, items: items)
        #endif
        return result
    }

    private static func configureDevice(_ result: AVMutableVideoComposition, scenes: [Scene], items: [Item]) {
        result.instructions = scenes.map { scene in
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = scene.range
            instruction.backgroundColor = UIColor.black.cgColor
            instruction.layerInstructions = scene.placements.reversed().map { $0.instruction(scene.range) }
            return instruction
        }
        let parent = CALayer()
        parent.frame = V2TimelineMath.canvas
        let video = CALayer()
        video.frame = parent.bounds
        parent.addSublayer(video)
        parent.addSublayer(V2OverlayLayerBuilder.layers(items))
        result.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
    }

    #if targetEnvironment(simulator)
    // Headless simulators can crash inside the CA renderer (see ExportVideoCompositor).
    // Render the same scene geometry and pre-rasterized artwork on the CPU.
    private final class SimulatorInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
        let timeRange: CMTimeRange
        let enablePostProcessing = false
        let containsTweening = true
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID = kCMPersistentTrackID_Invalid
        let placements: [Placement]
        let items: [Item]

        init(_ scene: Scene, items: [Item]) {
            timeRange = scene.range
            placements = scene.placements
            requiredSourceTrackIDs = scene.placements.map { NSNumber(value: $0.id) }
            self.items = items.filter { $0.start < VideoExporter.ms(scene.range.end) && $0.end > VideoExporter.ms(scene.range.start) }
        }
    }

    private final class SimulatorCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
        private static let formats: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let sourcePixelBufferAttributes: [String: any Sendable]? = SimulatorCompositor.formats
        let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = SimulatorCompositor.formats
        private let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

        func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            guard let scene = request.videoCompositionInstruction as? SimulatorInstruction,
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: VideoExporterError.compositionFailed("Simulator frame unavailable"))
                return
            }
            let canvas = V2TimelineMath.canvas
            let t = request.compositionTime
            func flip(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: 0, dy: canvas.height - 2 * rect.midY) }
            var frame = CIImage(color: .black).cropped(to: canvas)
            for placement in scene.placements {
                guard let buffer = request.sourceFrame(byTrackID: placement.id) else { continue }
                let animation = placement.animationRange(scene.timeRange)
                let fraction = CGFloat(min(1, (t - animation.start).seconds / animation.duration.seconds))
                func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
                let a = placement.ramp.from, b = placement.ramp.to
                let transform = CGAffineTransform(a: blend(a.a, b.a), b: blend(a.b, b.b), c: blend(a.c, b.c),
                                                  d: blend(a.d, b.d), tx: blend(a.tx, b.tx), ty: blend(a.ty, b.ty))
                let ci = CIImage(cvPixelBuffer: buffer)
                let matrix = ExportFrameComposer.placementTransform(transform, sourceHeight: ci.extent.height,
                                                                    renderHeight: canvas.height)
                frame = ci.transformed(by: matrix).cropped(to: flip(placement.ramp.rect)).composited(over: frame)
            }
            let ms = VideoExporter.ms(t)
            for item in scene.items where ms >= item.start && ms < item.end {
                var image = CIImage(cgImage: item.image)
                var rect = flip(item.frame)
                if item.pop {
                    let age = Double(ms - item.start) / 1000
                    let attack = min(1, age / item.attack)
                    let alpha = min(attack, (item.duration - age) / item.release)
                    let inset = CGFloat(0.06 * pow(1 - attack, 2))
                    rect = rect.insetBy(dx: rect.width * inset, dy: rect.height * inset)
                    image = image.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha))
                    ])
                }
                let transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
                    .scaledBy(x: rect.width / image.extent.width, y: rect.height / image.extent.height)
                frame = image.transformed(by: transform).composited(over: frame)
            }
            context.render(frame, to: output, bounds: canvas, colorSpace: CGColorSpaceCreateDeviceRGB())
            request.finish(withComposedVideoFrame: output)
        }
    }
    #endif
}
