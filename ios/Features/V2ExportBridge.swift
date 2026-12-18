import CoreGraphics
import Foundation
import UIKit

/// Seam between the 1-tap Preview screen and the v2 renderer.
///
/// Thread 4's `V2ExportPipeline` conforms to this and is injected where the
/// HUD is created, e.g. `OneTapCaptureView(..., exportBridge: V2ExportPipeline())`.
/// Until then `PlaceholderV2ExportBridge` keeps the flow safe: carousels get
/// simple rendered cards and video export reports that the renderer is not
/// installed instead of crashing.
public protocol V2ExportBridge: Sendable {
    /// Renders the directed multi-track video and returns the movie file URL.
    /// - Parameters:
    ///   - voiceoverURL: The voice recording (Voiceover mode).
    ///   - talkingHeadURL: The camera recording (Talking Head mode).
    func exportVideo(
        plan: DirectResponse,
        voiceoverURL: URL?,
        talkingHeadURL: URL?,
        creatorDNA: CreatorDNA?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL

    /// Renders every carousel slide and returns the image file URLs, in order.
    func exportCarousel(
        plan: DirectResponse,
        creatorDNA: CreatorDNA?,
        targetAspect: TargetAspect,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [URL]
}

public enum V2ExportBridgeError: LocalizedError, Equatable {
    case rendererNotInstalled
    case nothingToExport

    public var errorDescription: String? {
        switch self {
        case .rendererNotInstalled: "The v2 video renderer isn’t installed in this build yet."
        case .nothingToExport: "This edit has nothing to export."
        }
    }
}

/// Safe default until the real v2 renderer is injected.
public struct PlaceholderV2ExportBridge: V2ExportBridge {
    public init() {}

    public func exportVideo(
        plan: DirectResponse,
        voiceoverURL: URL?,
        talkingHeadURL: URL?,
        creatorDNA: CreatorDNA?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        throw V2ExportBridgeError.rendererNotInstalled
    }

    /// Draws each slide as a plain text card (accent color, headline, body).
    public func exportCarousel(
        plan: DirectResponse,
        creatorDNA: CreatorDNA?,
        targetAspect: TargetAspect,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [URL] {
        let slides = plan.carouselSlides.sorted { $0.index < $1.index }
        guard !slides.isEmpty else { throw V2ExportBridgeError.nothingToExport }
        let size = targetAspect == .portrait ? CGSize(width: 1080, height: 1920) : CGSize(width: 1080, height: 1350)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("carousel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls = [URL]()
        for (offset, slide) in slides.enumerated() {
            try Task.checkCancellation()
            let data = Self.renderCard(slide, size: size)
            let url = folder.appendingPathComponent(String(format: "slide-%02d.jpg", offset + 1))
            try data.write(to: url, options: .atomic)
            urls.append(url)
            progress?(Double(offset + 1) / Double(slides.count))
        }
        return urls
    }

    static func renderCard(_ slide: CarouselSlide, size: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.jpegData(withCompressionQuality: 0.9) { context in
            let accent = UIColor(hex: slide.accentColorHex) ?? UIColor(red: 0.77, green: 0.96, blue: 0.35, alpha: 1)
            UIColor(white: 0.06, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            accent.setFill()
            context.fill(CGRect(x: 96, y: 160, width: 140, height: 14))
            let width = size.width - 192
            let headline = NSAttributedString(string: slide.headline, attributes: [
                .font: UIFont.systemFont(ofSize: 88, weight: .heavy),
                .foregroundColor: UIColor.white
            ])
            let headlineRect = headline.boundingRect(
                with: CGSize(width: width, height: size.height * 0.5),
                options: [.usesLineFragmentOrigin], context: nil
            )
            headline.draw(with: CGRect(x: 96, y: 230, width: width, height: ceil(headlineRect.height)),
                          options: [.usesLineFragmentOrigin], context: nil)
            let body = NSAttributedString(string: slide.body, attributes: [
                .font: UIFont.systemFont(ofSize: 48, weight: .medium),
                .foregroundColor: UIColor(white: 0.85, alpha: 1)
            ])
            let bodyTop = 230 + ceil(headlineRect.height) + 60
            body.draw(with: CGRect(x: 96, y: bodyTop, width: width, height: size.height - bodyTop - 120),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
    }
}

extension UIColor {
    /// `#RRGGBB` (or `RRGGBB`) to a color; nil for anything else.
    convenience init?(hex: String?) {
        guard var text = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(red: CGFloat((value >> 16) & 0xFF) / 255,
                  green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
