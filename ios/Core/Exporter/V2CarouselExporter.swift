import AVFoundation
import ImageIO
import Photos
import UIKit

enum V2MediaFrames {
    static func photoAsset(_ identifier: String?) -> PHAsset? {
        guard let identifier else { return nil }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }

    /// Photos supplies a poster frame for videos and honors the user's edits.
    static func photo(_ asset: PHAsset) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: V2TimelineMath.canvas.size,
                contentMode: .aspectFill, options: options
            ) { image, info in
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                continuation.resume(returning: image)
            }
        }
    }

    /// ImageIO also handles the first frame of animated stickers, including
    /// extensionless CDN URLs. Limit the decoded size before allocating pixels.
    static func still(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2160
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    static func frame(_ url: URL) async -> UIImage? {
        if let image = still(url) { return image }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2160, height: 2160)
        guard let frame = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: frame.image)
    }
}

enum V2CarouselExporter {
    static func render(_ slides: [CarouselSlide], dna: CreatorDNA?, aspect: TargetAspect,
                       files: [String: URL], progress: (@Sendable (Double) -> Void)? = nil) async throws -> [URL] {
        guard !slides.isEmpty else { throw VideoExporterError.emptyPlan }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = CGSize(width: 1080, height: aspect == .feed ? 1350 : 1920)
        let renderer = V2Artwork.renderer(size, opaque: true)
        var urls: [URL] = []
        do {
            for (index, slide) in slides.sorted(by: { $0.index < $1.index }).enumerated() {
                try Task.checkCancellation()
                let image = await background(slide, files: files)
                let url = folder.appending(path: String(format: "slide-%02d.png", index + 1))
                try autoreleasepool {
                    let data = renderer.pngData { ctx in
                        draw(slide, dna: dna, background: image, index: index + 1, count: slides.count,
                             size: size, context: ctx.cgContext)
                    }
                    try data.write(to: url, options: .atomic)
                }
                urls.append(url)
                progress?(Double(index + 1) / Double(slides.count))
            }
            return urls
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func background(_ slide: CarouselSlide, files: [String: URL]) async -> UIImage? {
        guard slide.source != .textCard else { return nil }
        if let asset = V2MediaFrames.photoAsset(slide.assetLocalIdentifier),
           let photo = await V2MediaFrames.photo(asset) { return photo }
        if let key = slide.remoteAssetURL, let url = files[key] {
            return await V2MediaFrames.frame(url)
        }
        return nil
    }

    private static func draw(_ slide: CarouselSlide, dna: CreatorDNA?, background: UIImage?,
                             index: Int, count: Int, size: CGSize, context: CGContext) {
        let art = V2Artwork(dna, style: CaptionStyle(rawValue: slide.overlayStyle), hex: slide.accentColorHex)
        let rect = CGRect(origin: .zero, size: size)
        if let background {
            V2Artwork.fill(background, in: rect)
        } else {
            V2Artwork.gradient(art.backdrop, in: context, start: .zero, end: CGPoint(x: 1080, y: size.height))
            context.setStrokeColor(art.accent.withAlphaComponent(0.32).cgColor)
            context.setLineWidth(3)
            for radius in stride(from: 318, through: 760, by: 64) {
                let r = CGFloat(radius)
                context.strokeEllipse(in: CGRect(x: 940 - r, y: 70 - r, width: r * 2, height: r * 2))
            }
        }
        let scrim = [0.25, 0.08, 0.65, 0.9].map { UIColor.black.withAlphaComponent($0).cgColor }
        V2Artwork.gradient(scrim, in: context, start: .zero, end: CGPoint(x: 0, y: size.height))
        let counter = CGRect(x: 834, y: 84, width: 168, height: 76)
        UIColor.black.withAlphaComponent(0.64).setFill()
        UIBezierPath(roundedRect: counter, cornerRadius: 38).fill()
        art.draw("\(index)/\(count)", in: counter, size: 36, body: true)
        let margin: CGFloat = 82
        let width = rect.width - margin * 2
        let bottom = size.height - (size.height > 1400 ? 225 : 132)
        let body = art.draw(slide.body, in: CGRect(x: margin, y: bottom - 350, width: width, height: 350),
                            size: 51, color: UIColor(white: 0.94, alpha: 1), body: true, alignment: .left, bottom: true)
        let titleEnd = body.minY - (slide.body.isEmpty ? 0 : 40)
        let title = art.draw(slide.headline, in: CGRect(x: margin, y: 275, width: width, height: titleEnd - 275),
                             size: art.style == .minimalSub ? 90 : 116, alignment: .left, bottom: true)
        art.accent.setFill()
        UIRectFill(CGRect(x: margin, y: title.minY - 46, width: 156, height: 12))
        UIColor.white.withAlphaComponent(0.25).setFill()
        UIRectFill(CGRect(x: margin, y: bottom + 56, width: width, height: 6))
        art.accent.setFill()
        UIRectFill(CGRect(x: margin, y: bottom + 56, width: width * CGFloat(index) / CGFloat(count), height: 6))
    }

    static func saveSlidesToPhotos(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw VideoExporterError.exportFailed("Photos access was denied")
        }
        try await PHPhotoLibrary.shared().performChanges {
            for url in urls {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }
        }
    }
}
