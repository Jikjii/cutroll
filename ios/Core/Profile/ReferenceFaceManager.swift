import AVFoundation
import CoreGraphics
import Foundation
import Vision

/// Keeps one small reference frame of the creator's face (256×256 JPEG in
/// Application Support) so AI-generated shots can stay on-identity. Talking
/// Head recordings refresh it automatically; nothing to set up.
public struct ReferenceFaceManager: Sendable {
    public static let side = 256
    public static let jpegQuality = 0.7
    public static let fileName = "reference_face.jpg"

    public let fileURL: URL

    public init(directory: URL = .applicationSupportDirectory) {
        fileURL = directory.appendingPathComponent(Self.fileName)
    }

    public var hasReference: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// The stored JPEG as base64, ready for `DirectRequest.referenceFaceJPEGBase64`.
    public func loadBase64() -> String? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return data.base64EncodedString()
    }

    /// Center-crops `image` to a square, scales it to 256×256 and stores it.
    /// - Parameter faceRect: Optional crop (pixels, top-left origin) to center on.
    @discardableResult
    public func save(image: CGImage, faceRect: CGRect? = nil) throws -> Data {
        let size = CGSize(width: Self.side, height: Self.side)
        guard let square = FrameImaging.aspectFill(image, crop: faceRect, to: size),
              let data = FrameImaging.jpegData(square, quality: Self.jpegQuality) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
        return data
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Samples frames across a recording, finds the most prominent face with
    /// Vision, and returns a square crop around it (with headroom). Returns nil
    /// when no frame contains a face.
    public func extractBestFrame(from videoURL: URL, samples: Int = 6) async -> CGImage? {
        let asset = AVURLAsset(url: videoURL)
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 else {
            return nil
        }
        let count = max(1, samples)
        let totalMs = Int(duration.seconds * 1000)
        // Skip the first and last 10%: people look at the button there.
        let span = Double(totalMs)
        let slots = Double(count)
        let times: [Int] = (0..<count).map { (i: Int) -> Int in
            let position: Double = (Double(i) + 0.5) / slots
            let fraction: Double = 0.1 + 0.8 * position
            return Int(span * fraction)
        }
        let frames = await KeyframeSampling.frames(
            of: asset, atMs: times, maximumSize: CGSize(width: 720, height: 720)
        )
        var best: (image: CGImage, rect: CGRect, score: Double)?
        for frame in frames {
            guard let face = Self.mostProminentFace(in: frame.image) else { continue }
            if best == nil || face.score > best!.score {
                best = (frame.image, face.rect, face.score)
            }
        }
        guard let best else { return nil }
        let crop = Self.squareCrop(around: best.rect, in: CGSize(width: best.image.width, height: best.image.height))
        return FrameImaging.aspectFill(best.image, crop: crop, to: CGSize(width: Self.side, height: Self.side))
    }

    /// Extracts the best face frame from a Talking Head recording and stores it.
    /// Returns false when no face was found (the previous reference is kept).
    @discardableResult
    public func learn(fromRecording videoURL: URL) async -> Bool {
        guard let frame = await extractBestFrame(from: videoURL) else { return false }
        return (try? save(image: frame)) != nil
    }

    // MARK: - Helpers

    /// Largest confident face, in pixel coordinates with a top-left origin.
    static func mostProminentFace(in image: CGImage) -> (rect: CGRect, score: Double)? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let faces = request.results, !faces.isEmpty else { return nil }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        return faces.map { face -> (rect: CGRect, score: Double) in
            let box = face.boundingBox  // normalized, bottom-left origin
            let rect = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                              width: box.width * width, height: box.height * height)
            // Prefer big, centered, confident faces.
            let area = Double(box.width * box.height)
            let offCenter = Double(hypot(box.midX - 0.5, box.midY - 0.5))
            return (rect, area * Double(face.confidence) * (1 - min(0.7, offCenter)))
        }
        .max { $0.score < $1.score }
    }

    /// A square around the face with room for hair and chin, clamped to the frame.
    static func squareCrop(around face: CGRect, in size: CGSize) -> CGRect {
        let side = min(max(face.width, face.height) * 1.8, min(size.width, size.height))
        var x = face.midX - side / 2
        var y = face.midY - side / 2 - face.height * 0.1
        x = min(max(0, x), size.width - side)
        y = min(max(0, y), size.height - side)
        return CGRect(x: x, y: y, width: side, height: side)
    }
}
