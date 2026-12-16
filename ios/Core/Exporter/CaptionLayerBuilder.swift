import AVFoundation
import CoreText
import QuartzCore
import UIKit

/// Builds the Core Animation caption overlay that
/// `AVVideoCompositionCoreAnimationTool` burns into the export.
///
/// Coordinates: the animation tool renders layers with a bottom-left origin,
/// so every vertical position is expressed as "fraction from the top" and
/// converted with `bottomLeftY`.
enum CaptionLayerBuilder {
    struct Style {
        let fontSize: CGFloat
        let weight: UIFont.Weight
        let textColor: UIColor
        let highlightColor: UIColor?
        let strokeColor: UIColor?
        /// Negative = fill + stroke, as a percentage of the font size.
        let strokeWidth: CGFloat
        let backgroundColor: UIColor?
        let padding: CGSize
        let cornerRadius: CGFloat
        let centerFromTop: CGFloat
        let maxWidthFraction: CGFloat
    }

    static func style(for preset: CaptionPreset) -> Style {
        switch preset {
        case .cleanBold:
            return Style(
                fontSize: 76, weight: .heavy,
                textColor: .white, highlightColor: nil,
                strokeColor: .black, strokeWidth: -4,
                backgroundColor: nil, padding: .zero, cornerRadius: 0,
                centerFromTop: 0.62, maxWidthFraction: 0.84
            )
        case .highlightPop:
            return Style(
                fontSize: 84, weight: .black,
                textColor: .white,
                highlightColor: UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1),
                strokeColor: .black, strokeWidth: -5,
                backgroundColor: nil, padding: .zero, cornerRadius: 0,
                centerFromTop: 0.64, maxWidthFraction: 0.88
            )
        case .minimalSub:
            return Style(
                fontSize: 44, weight: .semibold,
                textColor: .white, highlightColor: nil,
                strokeColor: nil, strokeWidth: 0,
                backgroundColor: UIColor.black.withAlphaComponent(0.55),
                padding: CGSize(width: 22, height: 12), cornerRadius: 14,
                centerFromTop: 0.86, maxWidthFraction: 0.86
            )
        }
    }

    static func makeOverlay(pages: [CaptionPage], preset: CaptionPreset, renderSize: CGSize) -> CALayer {
        let overlay = CALayer()
        overlay.frame = CGRect(origin: .zero, size: renderSize)
        let presetStyle = Self.style(for: preset)

        for page in pages {
            switch preset {
            case .cleanBold, .minimalSub:
                overlay.addSublayer(blockLayer(for: page, style: presetStyle, renderSize: renderSize))
            case .highlightPop:
                for layer in highlightLayers(for: page, style: presetStyle, renderSize: renderSize) {
                    overlay.addSublayer(layer)
                }
            }
        }
        return overlay
    }

    // MARK: cleanBold / minimalSub: one wrapped text block per page

    private static func blockLayer(for page: CaptionPage, style: Style, renderSize: CGSize) -> CALayer {
        let maxTextWidth = renderSize.width * style.maxWidthFraction - style.padding.width * 2
        let attributed = attributedText(page.text, style: style, fontSize: style.fontSize, color: style.textColor)
        let textSize = measure(attributed, maxWidth: maxTextWidth)

        let boxSize = CGSize(
            width: textSize.width + style.padding.width * 2,
            height: textSize.height + style.padding.height * 2
        )
        let container = CALayer()
        container.frame = CGRect(
            x: (renderSize.width - boxSize.width) / 2,
            y: bottomLeftY(centerFromTop: style.centerFromTop, height: boxSize.height, renderHeight: renderSize.height),
            width: boxSize.width,
            height: boxSize.height
        )
        if let background = style.backgroundColor {
            container.backgroundColor = background.cgColor
            container.cornerRadius = style.cornerRadius
        }

        let text = makeTextLayer(attributed)
        text.isWrapped = true
        text.frame = CGRect(x: style.padding.width, y: style.padding.height, width: textSize.width, height: textSize.height)
        if style.backgroundColor == nil { applyShadow(to: text) }
        container.addSublayer(text)

        container.opacity = 0
        addVisibilityWindow(to: container, startMs: page.startMs, endMs: page.endMs, key: "page")
        return container
    }

    // MARK: highlightPop: per-word layers, active word recolored + popped

    private static func highlightLayers(for page: CaptionPage, style: Style, renderSize: CGSize) -> [CALayer] {
        let maxWidth = renderSize.width * style.maxWidthFraction
        var fontSize = style.fontSize
        var widths = page.words.map { measure(attributedText($0.text, style: style, fontSize: fontSize, color: style.textColor), maxWidth: .greatestFiniteMagnitude).width }
        var spacing = measure(attributedText(" ", style: style, fontSize: fontSize, color: style.textColor), maxWidth: .greatestFiniteMagnitude).width
        let lineWidth = widths.reduce(0, +) + spacing * CGFloat(max(0, page.words.count - 1))
        if lineWidth > maxWidth, lineWidth > 0 {
            fontSize = floor(fontSize * maxWidth / lineWidth)
            widths = page.words.map { measure(attributedText($0.text, style: style, fontSize: fontSize, color: style.textColor), maxWidth: .greatestFiniteMagnitude).width }
            spacing = measure(attributedText(" ", style: style, fontSize: fontSize, color: style.textColor), maxWidth: .greatestFiniteMagnitude).width
        }
        let lineHeight = measure(attributedText("Ag", style: style, fontSize: fontSize, color: style.textColor), maxWidth: .greatestFiniteMagnitude).height
        let totalWidth = widths.reduce(0, +) + spacing * CGFloat(max(0, page.words.count - 1))
        let y = bottomLeftY(centerFromTop: style.centerFromTop, height: lineHeight, renderHeight: renderSize.height)

        var layers: [CALayer] = []
        var x = (renderSize.width - totalWidth) / 2
        let highlight = style.highlightColor ?? style.textColor

        for (word, width) in zip(page.words, widths) {
            let frame = CGRect(x: x, y: y, width: width, height: lineHeight)
            x += width + spacing

            let activeStart = min(max(word.startMs, page.startMs), page.endMs)
            let activeEnd = min(max(word.endMs, activeStart), page.endMs)

            // Base (white) word: visible for the page, hidden while it is the active word.
            let base = makeTextLayer(attributedText(word.text, style: style, fontSize: fontSize, color: style.textColor))
            base.frame = frame
            applyShadow(to: base)
            base.opacity = 0
            addVisibilityWindow(to: base, startMs: page.startMs, endMs: activeStart, key: "before")
            addVisibilityWindow(to: base, startMs: activeEnd, endMs: page.endMs, key: "after")
            layers.append(base)

            // Highlighted copy: visible only while spoken, with a scale pop on entry.
            let active = makeTextLayer(attributedText(word.text, style: style, fontSize: fontSize, color: highlight))
            active.frame = frame
            applyShadow(to: active)
            active.opacity = 0
            addVisibilityWindow(to: active, startMs: activeStart, endMs: activeEnd, key: "active")
            if activeEnd > activeStart {
                let pop = CAKeyframeAnimation(keyPath: "transform.scale")
                pop.values = [1.0, 1.18, 1.0]
                pop.keyTimes = [0, 0.4, 1]
                pop.timingFunctions = [
                    CAMediaTimingFunction(name: .easeOut),
                    CAMediaTimingFunction(name: .easeIn),
                ]
                pop.beginTime = beginTime(ms: activeStart)
                pop.duration = min(0.2, Double(activeEnd - activeStart) / 1000)
                pop.isRemovedOnCompletion = false
                active.add(pop, forKey: "pop")
            }
            layers.append(active)
        }
        return layers
    }

    // MARK: Helpers

    static func bottomLeftY(centerFromTop: CGFloat, height: CGFloat, renderHeight: CGFloat) -> CGFloat {
        let topY = renderHeight * centerFromTop - height / 2
        return renderHeight - topY - height
    }

    /// Animation begin time on the composition clock. 0 must be expressed as
    /// `AVCoreAnimationBeginTimeAtZero` or Core Animation treats it as "now".
    static func beginTime(ms: Int) -> CFTimeInterval {
        ms <= 0 ? AVCoreAnimationBeginTimeAtZero : Double(ms) / 1000
    }

    /// Makes a layer whose model opacity is 0 fully visible during [start, end).
    static func addVisibilityWindow(to layer: CALayer, startMs: Int, endMs: Int, key: String) {
        guard endMs > startMs else { return }
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 1.0
        show.toValue = 1.0
        show.beginTime = beginTime(ms: startMs)
        show.duration = Double(endMs - startMs) / 1000
        show.fillMode = .removed
        show.isRemovedOnCompletion = false
        layer.add(show, forKey: key)
    }

    private static func makeTextLayer(_ string: NSAttributedString) -> CATextLayer {
        let layer = CATextLayer()
        layer.string = string
        layer.alignmentMode = .center
        layer.truncationMode = .none
        layer.contentsScale = 1
        layer.allowsFontSubpixelQuantization = true
        return layer
    }

    private static func applyShadow(to layer: CALayer) {
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: -2)
    }

    /// Attributes are set with Core Text keys + CGColors because CATextLayer
    /// renders through Core Text (UIKit's UIColor foreground key is ignored).
    static func attributedText(_ text: String, style: Style, fontSize: CGFloat, color: UIColor) -> NSAttributedString {
        let font = UIFont.systemFont(ofSize: fontSize, weight: style.weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
        ]
        if let stroke = style.strokeColor, style.strokeWidth != 0 {
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = stroke.cgColor
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = style.strokeWidth
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    static func measure(_ text: NSAttributedString, maxWidth: CGFloat) -> CGSize {
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            nil
        )
        return CGSize(width: ceil(size.width) + 2, height: ceil(size.height) + 2)
    }
}
