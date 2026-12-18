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
            defer {
                isScanning = false
                scanTask = nil
            }
            indexedCount = 0
            isReadyForFirstCut = false
            do {
                totalCount = try await scanner.open()
                try await scanner.scan { count in
                    self.indexedCount = count
                    self.isReadyForFirstCut = count > 0
                }
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    nonisolated static let scanLimit = 150
    private nonisolated static let excludedNames = [
        "rpreplay", "screenrecording", "screen_recording", "tiktok", "snaptik",
        "ssstik", "saveinsta", "reelsdownloader", "twitter", "youtube"
    ]

    nonisolated static func isUndeniableJunk(durationSeconds: Double, originalFilename: String?) -> Bool {
        guard durationSeconds.isFinite, durationSeconds >= minimumDurationSeconds else { return true }
        guard let name = originalFilename?.lowercased() else { return false }
        return excludedNames.contains { name.contains($0) }
    }

    nonisolated static let minimumDurationSeconds: Double = 1.0

    // All PhotoKit enumeration, frame decoding, and disk I/O run off the main actor.
    private actor Scanner {
        let index: VectorIndex
        let encoder: MobileCLIPEncoder
        private var videos: PHFetchResult<PHAsset>?

        init(index: VectorIndex, encoder: MobileCLIPEncoder) {
            self.index = index
            self.encoder = encoder
        }

        func open() async throws -> Int {
            try await index.beginScan()
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .video, options: options)
            videos = result
            return min(result.count, CameraRollIndexer.scanLimit)
        }

        func scan(progress: @MainActor @Sendable (Int) -> Void) async throws {
            guard let videos else { return }
            defer { self.videos = nil }
            var scanned = 0
            var indexed = 0
            // A fetchLimit would let short clips and downloads crowd out real
            // footage. Walk newest first, holding only one decoder at a time.
            while scanned < videos.count && indexed < CameraRollIndexer.scanLimit {
                try Task.checkCancellation()
                let asset = autoreleasepool { videos.object(at: scanned) }
                scanned += 1
                // Apply the current filename rules even to old cache hits.
                guard Self.eligible(asset) else { continue }
                if await index.checkCache(asset.localIdentifier) != .admitted {
                    guard let (meta, vector) = try await embed(asset) else { continue }
                    try await index.appendScanned(meta: meta, embedding: vector)
                }
                indexed += 1
                await progress(indexed)
            }
            try await index.flushScan()
            print("[INDEXER] Complete: \(indexed) indexed, \(scanned - indexed) skipped (short/screenrec/icloud/error) of \(scanned) scanned")
        }

        private static func eligible(_ video: PHAsset) -> Bool {
            guard video.duration.isFinite, video.duration >= CameraRollIndexer.minimumDurationSeconds else {
                return false
            }
            return autoreleasepool {
                !PHAssetResource.assetResources(for: video).contains {
                    CameraRollIndexer.isUndeniableJunk(durationSeconds: video.duration,
                                                       originalFilename: $0.originalFilename)
                }
            }
        }

        private func embed(_ asset: PHAsset) async throws -> (IndexedClipMeta, [Float])? {
            let frames = await Self.keyframes(asset)
            guard !frames.isEmpty else { return nil }
            var embeddings = [[Float]]()
            for frame in frames {
                try Task.checkCancellation()
                do {
                    embeddings.append(try await encoder.encode(image: frame.image))
                } catch {
                    try Task.checkCancellation()
                    if case .failed = await encoder.readiness { throw error }
                    return nil
                }
            }
            guard let vector = KeyframeSampling.averagedEmbedding(embeddings) else { return nil }
            let meta = IndexedClipMeta(
                localIdentifier: asset.localIdentifier,
                durationMs: Int(asset.duration * 1000),
                createdAt: asset.creationDate?.timeIntervalSince1970 ?? 0,
                aspectRatio: Float(asset.pixelWidth) / Float(max(1, asset.pixelHeight)),
                keyframeTimesMs: frames.map(\.timeMs),
                hasLocation: asset.location != nil
            )
            return (meta, vector)
        }

        private struct Keyframe: @unchecked Sendable {
            let image: CGImage
            let timeMs: Int
        }

        private static func keyframes(_ video: PHAsset) async -> [Keyframe] {
            guard let source = await KeyframeSampling.localVideo(video, mode: .fastFormat) else { return [] }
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
            return frames
        }
    }
}
