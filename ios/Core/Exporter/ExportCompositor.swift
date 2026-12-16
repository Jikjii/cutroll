import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal

// MARK: - Instruction

/// One video track drawn into the frame, bottom-most first.
struct ExportLayer {
    let trackID: CMPersistentTrackID
    /// Track-natural-space → render-space transform (top-left origin), the
    /// same convention as `AVMutableVideoCompositionLayerInstruction`.
    let transform: CGAffineTransform
}

/// Composition instruction for `ExportVideoCompositor`: the layers to stack
/// over black and the captions to burn in on top.
final class ExportCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    /// Captions animate every frame, so every frame must be composed.
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let layers: [ExportLayer]
    let captions: CaptionRenderer?

    init(timeRange: CMTimeRange, layers: [ExportLayer], captions: CaptionRenderer?) {
        self.timeRange = timeRange
        self.layers = layers
        self.captions = captions
        self.requiredSourceTrackIDs = layers.map { NSNumber(value: $0.trackID) }
        super.init()
    }
}

// MARK: - Compositor

/// Custom compositor used for every export instead of the built-in compositor
/// + `AVVideoCompositionCoreAnimationTool`.
///
/// The Core Animation tool needs a GPU-backed CA renderer: on headless iOS
/// Simulator VMs (GitHub Actions) it signals VideoToolbox errors and takes the
/// host process down. This compositor stacks the layers with Core Image on a
/// Metal device when one exists (every physical iPhone) and with Core Graphics
/// on the CPU otherwise (simulator), then draws captions with Core Text. Both
/// backends share the same geometry, so CI exercises the real export path.
final class ExportVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private static let bgraAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ]

    let sourcePixelBufferAttributes: [String: any Sendable]? = ExportVideoCompositor.bgraAttributes
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = ExportVideoCompositor.bgraAttributes

    private let renderQueue = DispatchQueue(label: "com.cutroll.export.compositor", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelling = false

    private var isCancelling: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelling
    }

    private func setCancelling(_ value: Bool) {
        lock.lock(); cancelling = value; lock.unlock()
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        renderQueue.async { [self] in
            if isCancelling {
                request.finishCancelledRequest()
                return
            }
            autoreleasepool {
                do {
                    let frame = try render(request)
                    request.finish(withComposedVideoFrame: frame)
                } catch {
                    request.finish(with: error)
                }
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        // Requests already queued see the flag and finish as cancelled; the
        // reset runs after them on the same serial queue.
        setCancelling(true)
        renderQueue.async { [self] in setCancelling(false) }
    }

    private func render(_ request: AVAsynchronousVideoCompositionRequest) throws -> CVPixelBuffer {
        guard let instruction = request.videoCompositionInstruction as? ExportCompositionInstruction else {
            throw VideoExporterError.compositionFailed("unexpected video composition instruction")
        }
        guard let output = request.renderContext.newPixelBuffer() else {
            throw VideoExporterError.compositionFailed("could not allocate an output frame")
        }
        var sources: [ExportFrameComposer.Source] = []
        for layer in instruction.layers {
            guard let buffer = request.sourceFrame(byTrackID: layer.trackID) else { continue }
            sources.append(ExportFrameComposer.Source(buffer: buffer, transform: layer.transform))
        }
        try ExportFrameComposer.compose(
            sources: sources,
            captions: instruction.captions,
            timeMs: VideoExporter.ms(request.compositionTime),
            into: output
        )
        return output
    }
}

// MARK: - Frame composition (testable without AVFoundation requests)

enum ExportFrameComposer {
    struct Source {
        let buffer: CVPixelBuffer
        /// Natural-space → render-space transform, top-left origin.
        let transform: CGAffineTransform
    }

    enum Backend {
        /// CPU only. Used on the simulator and on devices without Metal.
        case coreGraphics
        /// GPU via Metal. Used on physical devices.
        case coreImage(CIContext)
    }

    static let bgraBitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private static let opaqueSourceBitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static let preferredBackend: Backend = {
        #if targetEnvironment(simulator)
        return .coreGraphics
        #else
        guard let device = MTLCreateSystemDefaultDevice() else { return .coreGraphics }
        // No color management: frames pass through in the source's encoding,
        // exactly like the built-in compositor.
        let context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .cacheIntermediates: false,
        ])
        return .coreImage(context)
        #endif
    }()

    /// Stacks `sources` (bottom-most first) over opaque black, then burns in
    /// the captions visible at `timeMs`. `output` must be 32BGRA.
    static func compose(
        sources: [Source],
        captions: CaptionRenderer?,
        timeMs: Int,
        into output: CVPixelBuffer,
        backend: Backend = preferredBackend
    ) throws {
        let width = CVPixelBufferGetWidth(output)
        let height = CVPixelBufferGetHeight(output)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        switch backend {
        case .coreImage(let context):
            var image = CIImage(color: CIColor.black).cropped(to: bounds)
            for source in sources {
                let frame = CIImage(cvPixelBuffer: source.buffer)
                let placement = placementTransform(
                    source.transform,
                    sourceHeight: CGFloat(CVPixelBufferGetHeight(source.buffer)),
                    renderHeight: CGFloat(height)
                )
                image = frame.transformed(by: placement).composited(over: image)
            }
            context.render(image.cropped(to: bounds), to: output, bounds: bounds, colorSpace: nil)
            if let captions, !captions.isEmpty {
                try withBitmapContext(on: output) { captions.draw(atMs: timeMs, in: $0) }
            }

        case .coreGraphics:
            try withBitmapContext(on: output) { context in
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(bounds)
                context.interpolationQuality = .medium
                for source in sources {
                    draw(source, in: context, renderHeight: CGFloat(height))
                }
                captions?.draw(atMs: timeMs, in: context)
            }
        }
    }

    /// Converts a top-left-origin layer transform into the bottom-left-origin
    /// space that Core Image and Core Graphics draw images in:
    /// flip(source) → transform → flip(render).
    static func placementTransform(_ transform: CGAffineTransform, sourceHeight: CGFloat, renderHeight: CGFloat) -> CGAffineTransform {
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sourceHeight)
            .concatenating(transform)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: renderHeight))
    }

    private static func draw(_ source: Source, in context: CGContext, renderHeight: CGFloat) {
        let buffer = source.buffer
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(buffer),
              // No-copy view of the locked frame; only drawn while the lock is held.
              let provider = CGDataProvider(dataInfo: nil, data: base, size: bytesPerRow * height, releaseData: { _, _, _ in }),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: opaqueSourceBitmapInfo),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else { return }

        context.saveGState()
        context.concatenate(placementTransform(source.transform, sourceHeight: CGFloat(height), renderHeight: renderHeight))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
    }

    private static func withBitmapContext(on buffer: CVPixelBuffer, _ body: (CGContext) -> Void) throws {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            throw VideoExporterError.compositionFailed("output frame is not 32BGRA")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bgraBitmapInfo
        ) else {
            throw VideoExporterError.compositionFailed("could not draw into the output frame")
        }
        body(context)
    }
}
