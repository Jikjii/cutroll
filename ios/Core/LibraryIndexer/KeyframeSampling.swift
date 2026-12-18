import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// The v2 indexer and contact strips look at the same three moments of a clip.
public enum KeyframeSampling {
    public static let fractions: [Double] = [0.2, 0.5, 0.8]

    /// Keyframe times (ms) at 20%, 50% and 80% of `durationMs`.
    public static func times(durationMs: Int) -> [Int] {
        let duration = max(0, durationMs)
        return fractions.map { Int((Double(duration) * $0).rounded()) }
    }

    /// Averages per-frame MobileCLIP embeddings into one L2-normalized clip
    /// vector. Vectors of the wrong dimension or with non-finite values are
    /// ignored; returns nil when nothing usable is left.
    public static func averagedEmbedding(_ embeddings: [[Float]], dimension: Int = 512) -> [Float]? {
        let usable = embeddings.filter { $0.count == dimension && $0.allSatisfy(\.isFinite) }
        guard !usable.isEmpty else { return nil }
        var sum = [Float](repeating: 0, count: dimension)
        for vector in usable {
            // Normalize first so one bright frame cannot dominate the mean.
            sum = vDSP.add(sum, VectorIndex.l2Normalize(vector))
        }
        return VectorIndex.l2Normalize(vDSP.divide(sum, Float(usable.count)))
    }

    static func localOptions(_ mode: PHVideoRequestOptionsDeliveryMode) -> PHVideoRequestOptions {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = mode
        options.isNetworkAccessAllowed = false
        return options
    }

    static func localVideo(_ asset: PHAsset, mode: PHVideoRequestOptionsDeliveryMode) async -> AVAsset? {
        await withCheckedContinuation { continuation in
            autoreleasepool {
                _ = PHImageManager.default().requestAVAsset(forVideo: asset, options: localOptions(mode)) {
                    video, _, _ in continuation.resume(returning: video)
                }
            }
        }
    }

    /// Decodes frames at `timesMs`. Missing frames are skipped; the actual
    /// decoded times are returned alongside each image.
    static func frames(
        of asset: AVAsset,
        atMs timesMs: [Int],
        maximumSize: CGSize,
        tolerance: CMTime = CMTime(value: 1, timescale: 4)
    ) async -> [(image: CGImage, timeMs: Int)] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var frames = [(image: CGImage, timeMs: Int)]()
        for ms in timesMs {
            if Task.isCancelled { break }
            let time = CMTime(value: CMTimeValue(ms), timescale: 1000)
            guard let (image, actual) = try? await generator.image(at: time) else { continue }
            let actualMs = actual.isNumeric ? Int((actual.seconds * 1000).rounded()) : ms
            frames.append((image, actualMs))
        }
        return frames
    }
}

/// Small CoreGraphics helpers shared by the indexer, contact strips and the
/// reference face. No UIKit, so everything is usable off the main actor.
public enum FrameImaging {
    /// Scales `image` to cover `size` (aspect fill) and center-crops it.
    public static func aspectFill(_ image: CGImage, to size: CGSize) -> CGImage? {
        aspectFill(image, crop: nil, to: size)
    }

    /// Like `aspectFill(_:to:)`, but first crops to `crop` (in pixel
    /// coordinates with a top-left origin) when given.
    public static func aspectFill(_ image: CGImage, crop: CGRect?, to size: CGSize) -> CGImage? {
        let source: CGImage
        if let crop {
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            guard let cropped = image.cropping(to: crop.integral.intersection(bounds)) else { return nil }
            source = cropped
        } else {
            source = image
        }
        return render(size: size) { context in
            draw(source, aspectFillIn: CGRect(origin: .zero, size: size), context: context)
        }
    }

    /// Lays `frames` side by side, each aspect-filled into a `panel`-sized
    /// cell. Missing panels (fewer frames than `panels`) stay black.
    public static func stitchHorizontally(_ frames: [CGImage], panel: CGSize, panels: Int) -> CGImage? {
        guard panels > 0 else { return nil }
        let size = CGSize(width: panel.width * CGFloat(panels), height: panel.height)
        return render(size: size) { context in
            for (i, frame) in frames.prefix(panels).enumerated() {
                let cell = CGRect(x: panel.width * CGFloat(i), y: 0, width: panel.width, height: panel.height)
                context.saveGState()
                context.clip(to: cell)
                draw(frame, aspectFillIn: cell, context: context)
                context.restoreGState()
            }
        }
    }

    public static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    public static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    /// Decodes and downsamples (respecting EXIF orientation) in one pass.
    public static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func render(size: CGSize, _ draw: (CGContext) -> Void) -> CGImage? {
        autoreleasepool {
            guard let context = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .medium
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            draw(context)
            return context.makeImage()
        }
    }

    private static func draw(_ image: CGImage, aspectFillIn rect: CGRect, context: CGContext) {
        guard image.width > 0, image.height > 0 else { return }
        let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        context.draw(image, in: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2,
                                       width: width, height: height))
    }
}
