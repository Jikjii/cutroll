import CoreGraphics
import CoreText
import Foundation
import UIKit

/// Burns word-synced captions into export frames with Core Graphics + Core Text.
///
/// This replaces `AVVideoCompositionCoreAnimationTool`, which renders through
/// a GPU-backed Core Animation renderer that is unavailable in headless iOS
/// Simulator VMs (CI) and crashed the export there. Core Text drawing is pure
/// CPU, thread-safe on distinct contexts, and identical on device and simulator.
///
/// Layout comes from `CaptionLayerBuilder` so the burned-in captions match the
/// layer-based preview overlay pixel for pixel. Drawing happens in a
/// bottom-left-origin context (a `CGBitmapContext` over a BGRA frame).
///
/// Immutable after `init`, so one instance is shared by every composition
/// instruction and drawn from the compositor's render queue.
final class CaptionRenderer: @unchecked Sendable {
    private struct Block {
        let startMs: Int
        let endMs: Int
        let box: CGRect
        let background: CGColor?
        let cornerRadius: CGFloat
        let hasShadow: Bool
        let text: CTFrame
    }

    private struct Word {
        let pageStartMs: Int
        let pageEndMs: Int
        let activeStartMs: Int
        let activeEndMs: Int
        let popDurationMs: Int
        let frame: CGRect
        let base: CTFrame
        let highlighted: CTFrame
    }

    private let blocks: [Block]
    private let words: [Word]
    private let shadowColor = UIColor.black.withAlphaComponent(0.55).cgColor

    init(pages: [CaptionPage], preset: CaptionPreset, renderSize: CGSize) {
        let style = CaptionLayerBuilder.style(for: preset)
        var blocks: [Block] = []
        var words: [Word] = []
        for page in pages where page.endMs > page.startMs {
            switch preset {
            case .cleanBold, .minimalSub:
                let layout = CaptionLayerBuilder.blockLayout(for: page, style: style, renderSize: renderSize)
                let textRect = layout.textFrame.offsetBy(dx: layout.boxFrame.minX, dy: layout.boxFrame.minY)
                blocks.append(Block(
                    startMs: page.startMs,
                    endMs: page.endMs,
                    box: layout.boxFrame,
                    background: style.backgroundColor?.cgColor,
                    cornerRadius: style.cornerRadius,
                    hasShadow: style.backgroundColor == nil,
                    text: Self.makeFrame(layout.text, in: textRect)
                ))
            case .highlightPop:
                for layout in CaptionLayerBuilder.wordLayouts(for: page, style: style, renderSize: renderSize) {
                    words.append(Word(
                        pageStartMs: page.startMs,
                        pageEndMs: page.endMs,
                        activeStartMs: layout.activeStartMs,
                        activeEndMs: layout.activeEndMs,
                        popDurationMs: layout.popDurationMs,
                        frame: layout.frame,
                        base: Self.makeFrame(layout.base, in: layout.frame),
                        highlighted: Self.makeFrame(layout.highlighted, in: layout.frame)
                    ))
                }
            }
        }
        self.blocks = blocks
        self.words = words
    }

    var isEmpty: Bool { blocks.isEmpty && words.isEmpty }

    /// Draws every caption visible at `ms` (output timeline) into `context`.
    func draw(atMs ms: Int, in context: CGContext) {
        guard !isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity

        for block in blocks where block.startMs <= ms && ms < block.endMs {
            if let background = block.background {
                let radius = max(0, min(block.cornerRadius, block.box.width / 2, block.box.height / 2))
                context.addPath(CGPath(roundedRect: block.box, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.setFillColor(background)
                context.fillPath()
            }
            drawText(block.text, shadow: block.hasShadow, in: context)
        }

        for word in words where word.pageStartMs <= ms && ms < word.pageEndMs {
            let isActive = word.activeStartMs <= ms && ms < word.activeEndMs
            let scale = isActive ? Self.popScale(elapsedMs: ms - word.activeStartMs, durationMs: word.popDurationMs) : 1
            context.saveGState()
            if scale != 1 {
                context.translateBy(x: word.frame.midX, y: word.frame.midY)
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -word.frame.midX, y: -word.frame.midY)
            }
            drawText(isActive ? word.highlighted : word.base, shadow: true, in: context)
            context.restoreGState()
        }
    }

    /// Scale of the highlightPop entry "pop": 1 → 1.18 (ease-out, first 40%)
    /// → 1 (ease-in), matching the layer overlay's keyframe animation.
    static func popScale(elapsedMs: Int, durationMs: Int) -> CGFloat {
        guard durationMs > 0, elapsedMs >= 0, elapsedMs < durationMs else { return 1 }
        let t = CGFloat(elapsedMs) / CGFloat(durationMs)
        if t < 0.4 {
            let x = t / 0.4
            return 1 + 0.18 * (1 - (1 - x) * (1 - x))
        }
        let x = (t - 0.4) / 0.6
        return 1 + 0.18 * (1 - x * x)
    }

    private func drawText(_ frame: CTFrame, shadow: Bool, in context: CGContext) {
        context.saveGState()
        if shadow {
            context.setShadow(offset: CGSize(width: 0, height: -2), blur: 6, color: shadowColor)
        }
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func makeFrame(_ text: NSAttributedString, in rect: CGRect) -> CTFrame {
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        return CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
    }
}
