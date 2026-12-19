import AVFoundation
import UIKit

/// Shared by the animation tool, simulator and carousel. Work in output pixels
/// so neither display scale nor Dynamic Type changes a delivered file.
struct V2Artwork {
    let style: CaptionStyle
    let accent: UIColor
    let backdrop: [CGColor]
    let light: Bool

    init(_ dna: CreatorDNA?, style override: CaptionStyle? = nil, hex: String? = nil) {
        style = override ?? dna?.captionStyle ?? .cleanBold
        let vibe = dna?.visualVibe.lowercased() ?? ""
        let warm = vibe.contains("warm") || vibe.contains("sun") || vibe.contains("earth")
        light = vibe.contains("light") || vibe.contains("bright")
        let code = hex?.trimmingCharacters(in: CharacterSet(charactersIn: "#")) ?? ""
        if code.count == 6, let rgb = UInt32(code, radix: 16) {
            accent = UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                             blue: CGFloat(rgb & 255) / 255, alpha: 1)
        } else {
            accent = warm ? UIColor(red: 1, green: 0.74, blue: 0.42, alpha: 1)
                          : UIColor(red: 0.66, green: 0.96, blue: 0.78, alpha: 1)
        }
        let tint = warm ? UIColor(red: 0.48, green: 0.21, blue: 0.13, alpha: 1)
                        : UIColor(red: 0.12, green: 0.23, blue: 0.39, alpha: 1)
        backdrop = [tint.cgColor, UIColor(white: 0.055, alpha: 1).cgColor]
    }

    static func renderer(_ size: CGSize, opaque: Bool = false) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format)
    }

    static func gradient(_ colors: [CGColor], in context: CGContext, start: CGPoint, end: CGPoint) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors as CFArray, locations: nil) else { return }
        context.drawLinearGradient(gradient, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    static func fill(_ image: UIImage, in rect: CGRect) {
        let scale = max(rect.width / image.size.width, rect.height / image.size.height)
        let w = image.size.width * scale, h = image.size.height * scale
        image.draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
    }

    private func font(_ size: CGFloat) -> UIFont {
        switch style {
        case .editorialSerif:
            return UIFont(name: "Georgia-Bold", size: size) ?? .boldSystemFont(ofSize: size)
        case .kineticPop: return .systemFont(ofSize: size, weight: .black)
        case .minimalSub: return .systemFont(ofSize: size, weight: .medium)
        case .cleanBold: return .systemFont(ofSize: size, weight: .heavy)
        case .custom:
            let base = UIFont.boldSystemFont(ofSize: size)
            return UIFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size)
        }
    }

    @discardableResult
    func draw(_ text: String, in box: CGRect, size: CGFloat, color: UIColor = .white,
              body: Bool = false, alignment: NSTextAlignment = .center, bottom: Bool = false) -> CGRect {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        let copy = style == .kineticPop && !body ? text.uppercased() : text
        var points = size
        while true {
            let face = body ? UIFont.systemFont(ofSize: points, weight: .medium) : font(points)
            let string = NSAttributedString(string: copy, attributes: [
                .font: face, .foregroundColor: color, .paragraphStyle: paragraph
            ])
            let measure = string.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                                               options: options, context: nil)
            let height = ceil(measure.height)
            if height <= box.height || points <= 24 {
                var target = box
                target.size.height = min(box.height, height)
                target.origin.y = bottom ? box.maxY - target.height : box.midY - target.height / 2
                string.draw(with: target, options: options, context: nil)
                return target
            }
            points -= 2
        }
    }
}

enum V2OverlayLayerBuilder {
    static let captionTop: CGFloat = 1320

    struct Item: Sendable {
        let name: String
        let frame: CGRect
        let image: CGImage
        let start: Int
        let end: Int
        let pop: Bool

        var duration: Double { Double(end - start) / 1000 }
        var attack: Double { min(0.16, duration * 0.45) }
        var release: Double { min(0.12, duration * 0.35) }
    }

    static func layers(_ items: [Item]) -> CALayer {
        let root = CALayer()
        root.frame = V2TimelineMath.canvas
        // Only change the overlay coordinate system. The video sibling and
        // pre-rendered glyphs keep their native orientation.
        root.isGeometryFlipped = true
        for item in items where item.end > item.start {
            let layer = CALayer()
            layer.name = item.name
            layer.frame = item.frame
            layer.contents = item.image
            layer.opacity = 0
            let begin = AVCoreAnimationBeginTimeAtZero + Double(item.start) / 1000
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.beginTime = begin
            opacity.duration = item.duration
            opacity.isRemovedOnCompletion = false
            if item.pop {
                opacity.values = [0, 1, 1, 0]
                opacity.keyTimes = [0, NSNumber(value: item.attack / item.duration),
                                    NSNumber(value: 1 - item.release / item.duration), 1]
                let scale = CAKeyframeAnimation(keyPath: "transform.scale")
                scale.values = [0.88, 1.025, 1]
                scale.keyTimes = [0, 0.7, 1]
                scale.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                                         CAMediaTimingFunction(name: .easeInEaseOut)]
                scale.beginTime = begin
                scale.duration = item.attack
                scale.isRemovedOnCompletion = false
                layer.add(scale, forKey: "pop")
            } else {
                opacity.values = [1, 1]
            }
            layer.add(opacity, forKey: "visibility")
            root.addSublayer(layer)
        }
        return root
    }

    /// Keep the full title laid out while revealing grapheme clusters. The
    /// center and line breaks stay fixed as each new character appears.
    static func typedTitle(_ title: String, durationMs: Int) -> [Item] {
        let copy = String(title.prefix(48))
        guard !copy.isEmpty, durationMs > 0 else { return [] }
        let frame = CGRect(x: 60, y: 830, width: 960, height: 260)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSMutableAttributedString(string: copy, attributes: [
            .paragraphStyle: paragraph, .foregroundColor: UIColor.clear
        ])
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        var box = CGRect(x: 16, y: 0, width: frame.width - 32, height: 0)
        for size in stride(from: 86, through: 28, by: -2) {
            let font = UIFont.systemFont(ofSize: CGFloat(size), weight: .bold)
            text.addAttribute(.font, value: font, range: NSRange(location: 0, length: text.length))
            box.size.height = ceil(text.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                                                      options: options, context: nil).height)
            if box.height <= frame.height - 24 { break }
        }
        box.origin.y = (frame.height - box.height) / 2
        let interval = min(95, durationMs * 2 / (3 * copy.count))
        let renderer = V2Artwork.renderer(frame.size)
        return copy.indices.enumerated().compactMap { index, position in
            let range = NSRange(position..<copy.index(after: position), in: copy)
            text.addAttribute(.foregroundColor, value: UIColor.white, range: range)
            let image = renderer.image { ctx in
                ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 3), blur: 12, color: UIColor.black.cgColor)
                text.draw(with: box, options: options, context: nil)
            }
            guard let bitmap = image.cgImage else { return nil }
            let end = index == copy.count - 1 ? durationMs : (index + 1) * interval
            return Item(name: "intro_title", frame: frame, image: bitmap,
                        start: index * interval, end: end, pop: false)
        }
    }

    static func overlay(_ overlay: BeatOverlay, beatStart: Int, image: UIImage?, art: V2Artwork) -> Item? {
        guard overlay.type != .none, overlay.durationMs > 0 else { return nil }
        let media = overlay.type == .memePopup || overlay.type == .sticker
        let headline = overlay.type == .headlineCard
        let stat = overlay.type == .statBadge
        let size: CGSize
        switch overlay.type {
        case .sticker: size = CGSize(width: 340, height: 340)
        case .memePopup: size = CGSize(width: 580, height: 490)
        case .statBadge: size = CGSize(width: 600, height: 288)
        case .headlineCard: size = CGSize(width: 980, height: 254)
        default: size = CGSize(width: 860, height: 214)
        }
        var frame = CGRect(origin: .zero, size: size)
        frame.origin.x = (1080 - size.width) / 2
        switch overlay.position {
        case .top: frame.origin.y = 180
        case .center: frame.origin.y = 960 - size.height / 2
        case .bottom: frame.origin.y = 1680 - size.height
        case .floating: frame.origin = CGPoint(x: 1030 - size.width, y: 390)
        }
        let bounds = CGRect(origin: .zero, size: size)
        let rendered = V2Artwork.renderer(size).image { _ in
            let radius: CGFloat = headline ? 8 : (media ? 36 : 54)
            let light = headline || (art.light && !stat)
            let foreground: UIColor = light ? .black : .white
            let background = light ? UIColor.white : UIColor(white: 0.055, alpha: 0.9)
            background.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: radius).fill()
            if media, let image {
                let inset = bounds.insetBy(dx: 7, dy: 7)
                UIBezierPath(roundedRect: inset, cornerRadius: radius - 6).addClip()
                V2Artwork.fill(image, in: inset)
                return
            }
            if headline {
                art.accent.setFill()
                UIRectFill(CGRect(x: 0, y: 0, width: 18, height: size.height))
            }
            let subtitle = overlay.subtext ?? ""
            var title = bounds.insetBy(dx: 38, dy: 18)
            if !subtitle.isEmpty {
                title.size.height -= 57
                art.draw(subtitle, in: CGRect(x: 34, y: size.height - 80, width: size.width - 68, height: 62),
                         size: 38, color: foreground.withAlphaComponent(0.79), body: true)
            }
            art.draw(overlay.text ?? "", in: title, size: stat ? 132 : (headline ? 76 : 60),
                     color: stat ? art.accent : foreground)
        }
        guard let bitmap = rendered.cgImage else { return nil }
        let start = beatStart + overlay.startOffsetMs
        return Item(name: overlay.type.rawValue, frame: frame, image: bitmap,
                    start: start, end: start + overlay.durationMs, pop: true)
    }

    static func card(_ text: String, window: V2TimelineMath.Window, art: V2Artwork) -> Item? {
        let rect = V2TimelineMath.canvas
        let image = V2Artwork.renderer(rect.size, opaque: true).image { ctx in
            V2Artwork.gradient(art.backdrop, in: ctx.cgContext, start: .zero, end: CGPoint(x: 1080, y: 1670))
            art.accent.setFill()
            UIRectFill(CGRect(x: 474, y: 535, width: 132, height: 10))
            art.draw(text, in: CGRect(x: 80, y: 598, width: 920, height: 610), size: 112)
        }
        guard let bitmap = image.cgImage else { return nil }
        return Item(name: "text_card", frame: rect, image: bitmap, start: window.start, end: window.end, pop: false)
    }

    /// Assign each word once, even when a clause spans several shots. Estimate
    /// missing transcript timings at clause scope so gaps don't repeat the copy.
    static func captionGroups(_ segments: [TimelineSegment], words: [WordToken],
                              beats: [EDLBeat]) -> [(end: Int, words: [TimedCaptionWord])] {
        let transcript = ExportTimeline.captionWords(segments: segments, transcript: words)
        return V2TimelineMath.windows(beats, segments: segments).compactMap { window in
            guard window.beat?.source != .textCard else { return nil }
            var tokens = transcript.filter {
                let midpoint = ($0.startMs + $0.endMs) / 2
                return midpoint >= window.start && midpoint < window.end
            }
            let clean = window.beat?.cleanedText?.split(whereSeparator: { $0.isWhitespace }) ?? []
            if !clean.isEmpty && clean.count != tokens.count {
                let segment = TimelineSegment(clauseId: window.beat?.clauseId ?? 0, text: clean.joined(separator: " "),
                                              sourceStartMs: window.sourceStart,
                                              sourceEndMs: window.sourceStart + window.duration,
                                              compStartMs: window.start)
                tokens = ExportTimeline.estimatedWords(for: segment)
            }
            let timed = tokens.enumerated().compactMap { index, token -> TimedCaptionWord? in
                let text = (clean.isEmpty ? token.text : String(clean[index])).trimmingCharacters(in: .punctuationCharacters)
                let start = max(window.start, token.startMs), end = min(window.end, token.endMs)
                guard !text.isEmpty, start < end else { return nil }
                return TimedCaptionWord(text: text, startMs: start, endMs: end)
            }
            return (window.end, timed)
        }
    }

    static func captions(_ segments: [TimelineSegment], words: [WordToken], beats: [EDLBeat] = [],
                         art: V2Artwork) -> [Item] {
        let kinetic = art.style == .kineticPop
        let minimal = art.style == .minimalSub
        // Page holds and gap bridging must also stop at the cut.
        let pages = captionGroups(segments, words: words, beats: beats).flatMap { group -> [CaptionPage] in
            if kinetic {
                return group.words.map { CaptionPage(words: [$0], startMs: $0.startMs, endMs: $0.endMs) }
            }
            return ExportTimeline.pages(words: group.words, preset: minimal ? .minimalSub : .cleanBold,
                                        totalMs: group.end).compactMap { page in
                guard page.startMs < group.end else { return nil }
                return CaptionPage(words: page.words, startMs: page.startMs, endMs: min(page.endMs, group.end))
            }
        }
        let frame = CGRect(x: 68, y: minimal ? 1510 : captionTop, width: 944, height: minimal ? 142 : 224)
        return pages.compactMap { page in
            autoreleasepool {
                let image = V2Artwork.renderer(frame.size).image { ctx in
                    let rect = CGRect(origin: .zero, size: frame.size)
                    if minimal || art.style == .custom {
                        UIColor.black.withAlphaComponent(0.64).setFill()
                        UIBezierPath(roundedRect: rect, cornerRadius: 26).fill()
                    }
                    ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 4), blur: 9, color: UIColor.black.cgColor)
                    art.draw(page.text, in: rect.insetBy(dx: 16, dy: 10), size: minimal ? 46 : (kinetic ? 98 : 78),
                             color: kinetic || art.style == .custom ? art.accent : .white)
                }
                guard let bitmap = image.cgImage else { return nil }
                return Item(name: "caption", frame: frame, image: bitmap, start: page.startMs,
                            end: page.endMs, pop: kinetic)
            }
        }
    }
}
