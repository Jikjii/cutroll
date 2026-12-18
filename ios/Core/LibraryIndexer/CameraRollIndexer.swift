import AVFoundation
import CoreLocation
import Foundation
import Observation
import Photos

@MainActor @Observable
final class CameraRollIndexer {
    private(set) var indexedCount = 0
    private(set) var totalCount = 0
    private(set) var isReadyForFirstCut = false
    private(set) var isScanning = false
    private(set) var issue: String?

    private let scanner: Scanner
    private var scanTask: Task<Void, Never>?
    private var skippedCount = 0

    init(index: VectorIndex, encoder: MobileCLIPEncoder) {
        scanner = Scanner(index: index, encoder: encoder)
    }

    func start() {
        guard !isScanning else { return }
        isScanning = true
        issue = nil
        scanTask = Task {
            let permission = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard permission == .authorized || permission == .limited else {
                issue = "Allow photo access in Settings to find B-roll."
                indexedCount = 0
                totalCount = 0
                isReadyForFirstCut = false
                isScanning = false
                scanTask = nil
                return
            }
            do {
                totalCount = try await scanner.open()
                indexedCount = 0
                isReadyForFirstCut = false
                let boundary = min(totalCount, 250)
                skippedCount = try await scanner.scan(0..<boundary) { self.indexedCount = $0 }
                isReadyForFirstCut = indexedCount > 0
                guard totalCount > boundary else { finish(); return }
                let tail = boundary..<totalCount
                scanTask = Task(priority: .background) {
                    do {
                        let skipped = try await scanner.scan(tail) { count in
                            self.indexedCount = count
                            self.isReadyForFirstCut = count > 0
                        }
                        skippedCount += skipped
                        finish()
                    } catch {
                        finish(error)
                    }
                }
            } catch {
                finish(error)
            }
        }
    }

    private func finish(_ error: Error? = nil) {
        isScanning = false
        scanTask = nil
        issue = error?.localizedDescription
        if indexedCount + skippedCount < totalCount && error == nil {
            issue = "Some videos were unavailable. Tap to retry."
        }
    }

    /// The only clips v2 never indexes: too short to cut to, or iOS screen
    /// recordings. Everything else is admitted; the director decides what fits.
    nonisolated static func isUndeniableJunk(durationSeconds: Double, originalFilename: String?) -> Bool {
        guard durationSeconds.isFinite, durationSeconds >= minimumDurationSeconds else { return true }
        return originalFilename?.hasPrefix("RPReplay") == true
    }

    nonisolated static let minimumDurationSeconds: Double = 1.0

    // All PhotoKit enumeration, frame decoding, and disk I/O run off the main actor.
    private actor Scanner {
        let index: VectorIndex
        let encoder: MobileCLIPEncoder
        private var videos: PHFetchResult<PHAsset>?
        private var indexed = 0
        private var unsaved = 0

        init(index: VectorIndex, encoder: MobileCLIPEncoder) {
            self.index = index
            self.encoder = encoder
        }

        func open() async throws -> Int {
            try await index.beginScan()
            indexed = 0
            unsaved = 0
            // Whole library, newest first. No album gate and no camera-metadata
            // gate: PhotoKit's fast formats strip QuickTime metadata, which
            // used to filter out every real iPhone clip.
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .video, options: options)
            videos = result
            print("[INDEXER] Scanning \(result.count) library videos (3 keyframes each)")
            return result.count
        }

        func scan(_ range: Range<Int>, progress: @MainActor @Sendable (Int) -> Void) async throws -> Int {
            guard let videos else { return 0 }
            var skipped = 0
            for start in stride(from: range.lowerBound, to: range.upperBound, by: 20) {
                try Task.checkCancellation()
                // Autorelease pools cannot span suspension points. Drain PhotoKit's batch
                // here and use separate per-frame pools for scaling and ML prediction.
                let assets = autoreleasepool {
                    videos.objects(at: IndexSet(integersIn: start..<min(start + 20, range.upperBound)))
                }
                for asset in assets {
                    try Task.checkCancellation()
                    let id = asset.localIdentifier
                    if await index.checkCache(id) == .admitted {
                        indexed += 1
                        continue
                    }
                    switch await Self.keyframes(asset) {
                    case .filtered:
                        skipped += 1
                        continue
                    case .unavailable:
                        continue
                    case .frames(let frames):
                        var embeddings = [[Float]]()
                        for frame in frames {
                            embeddings.append(try await encoder.encode(image: frame.image))
                        }
                        guard let vector = KeyframeSampling.averagedEmbedding(embeddings) else { continue }
                        let meta = IndexedClipMeta(
                            localIdentifier: id,
                            durationMs: Int(asset.duration * 1000),
                            createdAt: asset.creationDate?.timeIntervalSince1970 ?? 0,
                            aspectRatio: Float(asset.pixelWidth) / Float(max(1, asset.pixelHeight)),
                            keyframeTimesMs: frames.map(\.timeMs),
                            hasLocation: asset.location != nil
                        )
                        await index.append(meta: meta, embedding: vector)
                    }
                    indexed += 1
                    unsaved += 1
                    if unsaved == 50 {
                        try await index.save()
                        unsaved = 0
                    }
                    await progress(indexed)
                }
                await progress(indexed)
            }
            if unsaved > 0 {
                try await index.save()
                unsaved = 0
            }
            return skipped
        }

        private struct Keyframe: @unchecked Sendable {
            let image: CGImage
            let timeMs: Int
        }

        private enum FrameResult: @unchecked Sendable {
            case frames([Keyframe]), filtered, unavailable
        }

        /// Decodes the 20% / 50% / 80% frames, center-cropped to MobileCLIP's 256×256 input.
        private static func keyframes(_ video: PHAsset) async -> FrameResult {
            // Cheap duration check before touching resources or the network.
            guard video.duration.isFinite, video.duration >= CameraRollIndexer.minimumDurationSeconds else {
                return .filtered
            }
            let filename = PHAssetResource.assetResources(for: video).first?.originalFilename
            if CameraRollIndexer.isUndeniableJunk(durationSeconds: video.duration, originalFilename: filename) {
                return .filtered
            }
            let source: AVAsset? = await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.deliveryMode = .fastFormat
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestAVAsset(forVideo: video, options: options) { asset, _, _ in
                    continuation.resume(returning: asset)
                }
            }
            guard let source else { return .unavailable }
            let durationMs = Int(video.duration * 1000)
            let decoded = await KeyframeSampling.frames(
                of: source,
                atMs: KeyframeSampling.times(durationMs: durationMs),
                maximumSize: CGSize(width: 512, height: 512)
            )
            let frames = decoded.compactMap { frame -> Keyframe? in
                guard let image = FrameImaging.aspectFill(frame.image, to: CGSize(width: 256, height: 256))
                else { return nil }
                return Keyframe(image: image, timeMs: frame.timeMs)
            }
            return frames.isEmpty ? .unavailable : .frames(frames)
        }
    }
}
