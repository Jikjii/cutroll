import AVFoundation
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
                try await scanner.scan(0..<boundary) { self.indexedCount = $0 }
                isReadyForFirstCut = indexedCount > 0
                guard totalCount > boundary else { finish(); return }
                let tail = boundary..<totalCount
                scanTask = Task(priority: .background) {
                    do {
                        try await scanner.scan(tail) { count in
                            self.indexedCount = count
                            self.isReadyForFirstCut = count > 0
                        }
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
        if indexedCount < totalCount && error == nil {
            issue = "Some videos were unavailable. Tap to retry."
        }
    }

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
            try await index.load()
            indexed = 0
            unsaved = 0
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .video, options: options)
            videos = result
            return result.count
        }

        func scan(_ range: Range<Int>, progress: @MainActor @Sendable (Int) -> Void) async throws {
            guard let videos else { return }
            for start in stride(from: range.lowerBound, to: range.upperBound, by: 20) {
                try Task.checkCancellation()
                // Autorelease pools cannot span suspension points. Drain PhotoKit's batch
                // here and use separate per-frame pools for scaling and ML prediction.
                let assets = autoreleasepool {
                    videos.objects(at: IndexSet(integersIn: start..<min(start + 20, range.upperBound)))
                }
                for asset in assets {
                    try Task.checkCancellation()
                    if await index.contains(asset.localIdentifier) {
                        indexed += 1
                        continue
                    }
                    guard asset.duration.isFinite, asset.duration > 0 else { continue }
                    try await encoder.prepare()
                    guard let frame = await Self.centerFrame(asset) else { continue }
                    let vector = try await encoder.encode(image: frame)
                    let duration = Int(asset.duration * 1000)
                    let meta = IndexedClipMeta(
                        localIdentifier: asset.localIdentifier,
                        durationMs: duration,
                        createdAt: asset.creationDate?.timeIntervalSince1970 ?? 0,
                        aspectRatio: Float(asset.pixelWidth) / Float(max(1, asset.pixelHeight)),
                        keyframeTimeMs: duration / 2
                    )
                    await index.append(meta: meta, embedding: vector)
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
        }

        private static func centerFrame(_ video: PHAsset) async -> CGImage? {
            let source: AVAsset? = await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.deliveryMode = .fastFormat
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestAVAsset(forVideo: video, options: options) { asset, _, _ in
                    continuation.resume(returning: asset)
                }
            }
            guard let source else { return nil }
            let generator = AVAssetImageGenerator(asset: source)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 256, height: 256)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let time = CMTime(seconds: video.duration / 2, preferredTimescale: 600)
            guard let (image, _) = try? await generator.image(at: time) else { return nil }
            return autoreleasepool {
                guard let context = CGContext(
                    data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return nil }
                let scale = 256 / CGFloat(min(image.width, image.height))
                let width = CGFloat(image.width) * scale
                let height = CGFloat(image.height) * scale
                context.draw(image, in: CGRect(x: (256 - width) / 2, y: (256 - height) / 2,
                                               width: width, height: height))
                return context.makeImage()
            }
        }
    }
}
