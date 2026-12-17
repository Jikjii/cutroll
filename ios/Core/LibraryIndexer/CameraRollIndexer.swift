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

    // All PhotoKit enumeration, frame decoding, and disk I/O run off the main actor.
    private actor Scanner {
        let index: VectorIndex
        let encoder: MobileCLIPEncoder
        private var videos: PHFetchResult<PHAsset>?
        private var usingDedicatedAlbum = false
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
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            for i in 0..<albums.count {
                let album = albums.object(at: i)
                guard album.localizedTitle?.caseInsensitiveCompare("CutRoll") == .orderedSame else { continue }
                options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
                let result = PHAsset.fetchAssets(in: album, options: options)
                guard result.count > 0 else { continue }
                usingDedicatedAlbum = true
                videos = result
                print("[INDEXER] Using dedicated 'CutRoll' album (\(result.count) videos)")
                return result.count
            }
            usingDedicatedAlbum = false
            options.predicate = nil
            let result = PHAsset.fetchAssets(with: .video, options: options)
            videos = result
            print("[INDEXER] Scanning full library with camera-original filter (\(result.count) raw videos)")
            return result.count
        }

        func scan(_ range: Range<Int>, progress: @MainActor @Sendable (Int) -> Void) async throws -> Int {
            guard let videos else { return 0 }
            var skipped = 0
            let requireCameraMetadata = !usingDedicatedAlbum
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
                    let cache = await index.checkCache(id, requireCameraMetadata: requireCameraMetadata)
                    if cache == .admitted {
                        indexed += 1
                        continue
                    }
                    switch await Self.centerFrame(
                        asset, requireCameraMetadata: requireCameraMetadata, cached: cache == .needsCameraCheck
                    ) {
                    case .filtered:
                        skipped += 1
                        continue
                    case .unavailable:
                        continue
                    case .verifiedCache:
                        await index.admitVerifiedClip(id)
                    case .frame(let frame):
                        let vector = try await encoder.encode(image: frame)
                        let duration = Int(asset.duration * 1000)
                        let meta = IndexedClipMeta(
                            localIdentifier: id,
                            durationMs: duration,
                            createdAt: asset.creationDate?.timeIntervalSince1970 ?? 0,
                            aspectRatio: Float(asset.pixelWidth) / Float(max(1, asset.pixelHeight)),
                            keyframeTimeMs: duration / 2,
                            cameraVerified: requireCameraMetadata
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

        private enum FrameResult: Sendable {
            case frame(CGImage), verifiedCache, filtered, unavailable
        }

        private static func centerFrame(_ video: PHAsset, requireCameraMetadata: Bool, cached: Bool) async -> FrameResult {
            if requireCameraMetadata,
               PHAssetResource.assetResources(for: video).first?.originalFilename.hasPrefix("RPReplay") == true {
                return .filtered
            }
            guard video.duration.isFinite, video.duration > 0 else { return .unavailable }
            let source: AVAsset? = await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.deliveryMode = requireCameraMetadata ? .highQualityFormat : .fastFormat
                if requireCameraMetadata { options.version = .original }
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestAVAsset(forVideo: video, options: options) { asset, _, _ in
                    continuation.resume(returning: asset)
                }
            }
            guard let source else { return .unavailable }
            if requireCameraMetadata {
                do {
                    let metadata = try await source.load(.commonMetadata)
                    let makes = AVMetadataItem.metadata(from: metadata, filteredByIdentifier: .commonIdentifierMake)
                    var hasMake = false
                    for item in makes {
                        if let make = try await item.load(.stringValue),
                           !make.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            hasMake = true
                            break
                        }
                    }
                    guard hasMake else { return .filtered }
                    if cached { return .verifiedCache }
                } catch {
                    return .unavailable
                }
            }
            let generator = AVAssetImageGenerator(asset: source)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 256, height: 256)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let time = CMTime(seconds: video.duration / 2, preferredTimescale: 600)
            guard let (image, _) = try? await generator.image(at: time) else { return .unavailable }
            return autoreleasepool {
                guard let context = CGContext(
                    data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return .unavailable }
                let scale = 256 / CGFloat(min(image.width, image.height))
                let width = CGFloat(image.width) * scale
                let height = CGFloat(image.height) * scale
                context.draw(image, in: CGRect(x: (256 - width) / 2, y: (256 - height) / 2,
                                               width: width, height: height))
                guard let frame = context.makeImage() else { return .unavailable }
                return .frame(frame)
            }
        }
    }
}
